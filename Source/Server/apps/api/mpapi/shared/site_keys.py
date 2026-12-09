"""
Server (site) key rotation, API side.

mp_site_keys.active: 1 = the key in use, 2 = the previous key (kept after a rotation).

An agent holds the server public key it got at registration. After the Console rotates
the key, the agent learns about it at check-in (checkSiteKeys) and fetches the new public
key. The new public key is signed with the PREVIOUS private key, so an agent that holds
the old key can prove the new one came from the same server (a chain, not just TLS).
"""
import hashlib
from base64 import b64encode

from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import padding

from mpapi.model import MpSiteKeys
from mpapi.mplogger import log_Error, log_Info

ACTIVE = 1
PREVIOUS = 2


def activeKey():
	return MpSiteKeys.query.filter(MpSiteKeys.active == ACTIVE).first()


def previousKey():
	"""The most recently retired key, the one agents may still hold."""
	return MpSiteKeys.query.filter(MpSiteKeys.active == PREVIOUS).order_by(MpSiteKeys.rid.desc()).first()


def keyHashesKnownToServer():
	"""Hashes of every key an agent could legitimately hold (active and retired)."""
	return {k.pubKeyHash.lower() for k in MpSiteKeys.query.filter(MpSiteKeys.active.in_([ACTIVE, PREVIOUS])).all()
			if k.pubKeyHash}


def agentNeedsNewKey(agent_key_hash):
	"""
	True when the agent should fetch the active public key.

	An agent that sends no hash (an older agent) is not told to update, it would not understand
	the answer. An agent whose hash is unknown to the server (never one of our keys) is not told
	either, there is nothing to chain from, it has to be re-registered.
	"""
	if not agent_key_hash:
		return False

	active = activeKey()
	if active is None or not active.pubKeyHash:
		return False

	agent_key_hash = agent_key_hash.strip().lower()
	if agent_key_hash == active.pubKeyHash.lower():
		return False

	return agent_key_hash in keyHashesKnownToServer()


def signWithKey(key_row, data):
	"""Base64 RSA PKCS1v15 / SHA1 signature of data (same scheme as mputil.signData)."""
	private_key = serialization.load_pem_private_key(key_row.priKey.encode('utf-8'), password=None)
	signature = private_key.sign(data.encode('utf-8'), padding.PKCS1v15(), hashes.SHA1())
	return b64encode(signature).decode('utf-8')


def newKeyForAgent(agent_key_hash):
	"""
	The active public key and its signature, for an agent that holds agent_key_hash.

	The signature is made by the key the agent holds (found by its hash), over
	"<new key hash>:<new public key PEM>". Returns None if there is nothing to hand out.
	"""
	active = activeKey()
	if active is None:
		return None

	agent_key_hash = (agent_key_hash or '').strip().lower()
	holder = None
	for row in MpSiteKeys.query.filter(MpSiteKeys.active.in_([ACTIVE, PREVIOUS])).all():
		if row.pubKeyHash and row.pubKeyHash.lower() == agent_key_hash:
			holder = row
			break

	if holder is None:
		log_Error('[SiteKeys] Agent key hash (%s) is not a known server key.' % agent_key_hash)
		return None

	payload = '%s:%s' % (active.pubKeyHash, active.pubKey)
	try:
		signature = signWithKey(holder, payload)
	except Exception as e:
		log_Error('[SiteKeys] Unable to sign the new public key: %s' % e)
		return None

	log_Info('[SiteKeys] Handing the active public key to an agent that holds %s.' % agent_key_hash)
	return {'pubKey': active.pubKey, 'pubKeyHash': active.pubKeyHash,
			'signedBy': holder.pubKeyHash, 'signature': signature}
