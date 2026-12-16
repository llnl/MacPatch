"""
Signed responses for /api/v6.

Every response under /api/v6/ carries a signature the agent verifies with the server public key
it holds, so a response changed on its way to the agent (a proxy, a rogue TLS terminator) is
refused. /api/v5 and older are not signed this way.

Request headers (sent by the agent):
	X-MP-Nonce     a fresh random value for every request, 16-128 chars of A-Za-z0-9+/=_-
	X-MP-Key-Hash  hash of the server public key the agent holds (mp_site_keys.pubKeyHash)

Response headers:
	X-MP-Signature    base64 RSA PKCS1v15 / SHA-256 signature of the string below
	X-MP-Key-Hash     hash of the key that signed
	X-MP-Verify-Mode  enforce | log, what the agent does when verification fails

The key that signs is the one the agent says it holds (active or retired), so an agent that was
offline through a rotation can still verify and then fetch the new key. A hash the server does not
know gets the active key.

Signed string, every field length-prefixed so one field can never run into the next:

	"MPv6\\n" + for each field: "<byte length>:<field>\\n"

Fields in order: status, method, path, query, nonce, key hash, verify mode, sha256 hex of the body.
path is the URL-decoded path, query the raw query string without the "?". An agent that sends no
nonce gets a signature over an empty nonce: it still protects the body, but a response can be
replayed, the agent always sends a nonce.

Verify mode is inside the signed string, so it cannot be flipped in transit. An agent only honours
"log" from a response that verified, a response that fails verification never relaxes anything.
"""
import hashlib
import json
import re
import time
from base64 import b64encode

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding
from flask import request, current_app

from mpapi.model import MpSiteKeys
from mpapi.mplogger import log_Error, log_Info

PREFIX = '/api/v6/'

# Reachability checks that must work without the database (key lookup needs it), they carry nothing to protect
UNSIGNED_PATHS = ('/api/v6/server/status/nodb',)

H_NONCE = 'X-MP-Nonce'
H_KEY_HASH = 'X-MP-Key-Hash'
H_SIGNATURE = 'X-MP-Signature'
H_MODE = 'X-MP-Verify-Mode'

_NONCE_RE = re.compile(r'^[A-Za-z0-9+/=_-]{16,128}$')
_HASH_RE = re.compile(r'^[0-9a-fA-F]{32,64}$')

ACTIVE = 1
RETIRED = 2

# (expires at monotonic time, hash of the active key, {key hash: private key object}). A tuple is
# swapped in whole, a request never sees a half built cache.
_keys = (0.0, None, {})


def verifyMode():
	"""'log' only when the server is set to it (RESPONSE_SIGNATURE_MODE in .mpapi), anything else is enforce."""
	value = str(current_app.config.get('RESPONSE_SIGNATURE_MODE') or 'enforce').strip().lower()
	return 'log' if value == 'log' else 'enforce'


def canonicalString(status, method, path, query, nonce, key_hash, mode, body):
	"""The exact bytes that are signed. The agent builds the same bytes from what it sent and received."""
	fields = [str(int(status)), method.upper(), path, query, nonce, key_hash, mode, hashlib.sha256(body).hexdigest()]
	out = b'MPv6\n'
	for field in fields:
		raw = field.encode('utf-8')
		out += b'%d:' % len(raw) + raw + b'\n'
	return out


def _loadKeys():
	"""Read the active and retired private keys from mp_site_keys. Returns (active hash, {hash: key})."""
	rows = MpSiteKeys.query.filter(MpSiteKeys.active.in_([ACTIVE, RETIRED])).order_by(MpSiteKeys.rid.desc()).all()
	keys = {}
	active_hash = None
	for row in rows:
		if not row.pubKeyHash or not row.priKey:
			continue
		try:
			keys[row.pubKeyHash.lower()] = serialization.load_pem_private_key(row.priKey.encode('utf-8'), password=None)
		except Exception as e:
			log_Error('[ResponseSigning] Unable to load site key %s: %s' % (row.pubKeyHash, e))
			continue
		if row.active == ACTIVE and active_hash is None:
			active_hash = row.pubKeyHash.lower()
	return active_hash, keys


def signingKey(held_hash=None):
	"""
	(key hash, private key) to sign with: the key the agent holds if the server knows it, else the
	active key. (None, None) when there is no usable key. A database error while the cache is empty
	propagates, one while it still holds keys keeps serving them and retries in 5 seconds.
	"""
	global _keys
	expires, active_hash, keys = _keys
	now = time.monotonic()
	if now >= expires:
		try:
			active_hash, keys = _loadKeys()
			_keys = (now + current_app.config.get('SITE_KEY_CACHE_TTL', 60), active_hash, keys)
		except Exception as e:
			if not keys:
				raise
			log_Error('[ResponseSigning] Unable to refresh the site keys, using the cached keys: %s' % e)
			_keys = (now + 5, active_hash, keys)

	if held_hash and held_hash in keys:
		return held_hash, keys[held_hash]
	if active_hash and active_hash in keys:
		return active_hash, keys[active_hash]
	return None, None


def clearKeyCache():
	global _keys
	_keys = (0.0, None, {})


def _unavailable(response):
	"""Replace a response that cannot be signed. Sending it unsigned would only be refused by the agent."""
	response.set_data(json.dumps({'errorno': 503, 'errormsg': 'Unable to sign the response.', 'result': {}}))
	response.status_code = 503
	response.mimetype = 'application/json'
	for header in (H_SIGNATURE, H_KEY_HASH, H_MODE, 'ETag', 'Content-Encoding'):
		response.headers.pop(header, None)
	return response


def signResponse(response):
	"""after_request hook: sign every /api/v6 response."""
	if not request.path.startswith(PREFIX) or request.path in UNSIGNED_PATHS:
		return response

	if response.direct_passthrough:
		log_Error('[ResponseSigning] Streamed response for %s cannot be signed.' % request.path)
		return response

	nonce = request.headers.get(H_NONCE, '')
	if not _NONCE_RE.match(nonce):
		nonce = ''

	held = request.headers.get(H_KEY_HASH, '')
	held = held.lower() if _HASH_RE.match(held) else ''

	try:
		key_hash, private_key = signingKey(held)
		if private_key is None:
			log_Error('[ResponseSigning] No active site key, cannot sign %s.' % request.path)
			return _unavailable(response)

		mode = verifyMode()
		body = response.get_data()
		# HTTP carries no body for these, the server strips it after this hook, the agent hashes an empty one
		if response.status_code in (204, 304) or response.status_code < 200 or request.method == 'HEAD':
			body = b''
		query = request.query_string.decode('utf-8', 'replace')
		message = canonicalString(response.status_code, request.method, request.path, query, nonce, key_hash, mode, body)
		signature = private_key.sign(message, padding.PKCS1v15(), hashes.SHA256())
		log_Info('[ResponseSigning] status=%s path=%s query=%s body_len=%d body_sha256=%s.. key=%s' % (
			response.status_code, request.path, query, len(body), hashlib.sha256(body).hexdigest()[:16], key_hash))
	except Exception as e:
		log_Error('[ResponseSigning] Failed to sign %s: %s' % (request.path, e))
		return _unavailable(response)

	response.headers[H_SIGNATURE] = b64encode(signature).decode('ascii')
	response.headers[H_KEY_HASH] = key_hash
	response.headers[H_MODE] = mode
	return response


def init_app(app):
	app.after_request(signResponse)
