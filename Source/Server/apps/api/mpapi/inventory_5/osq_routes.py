"""
osquery inventory endpoints for the agent, under /api/v5/inventory (see osquery-inventory-plan.md).

    GET  /inventory/pack/<client_id>          query pack, If-None-Match -> 304
    POST /inventory/capabilities/<client_id>  osquery library version and table list
    POST /inventory/results/<client_id>       one query result, gzip JSON (or plain JSON), 202

Results are validated and staged here, then a Celery task (celery_app.apply_client) applies them;
celery beat's sweep applies anything a lost task left behind.

Signature: GET and capabilities follow the other v5 endpoints. For /results the body is
compressed binary, so the HMAC covers the lower case hex SHA-256 of the body bytes as sent.
"""
import hashlib
import json
import zlib

from flask import current_app, request, make_response

from mpapi.mputil import MPResource, isValidClientID, isValidSignature
from mpapi.mplogger import log_Error, log_Info
from mpapi.shared import osq_core as core
from mpapi.shared import osq_service as svc
from mpapi.shared.rest import client_endpoint, ok, fail

from mpapi.celery_app import enqueue_client

from . import inventory_5_api

MAX_BODY = 5 * 1024 * 1024         # bytes as sent
MAX_JSON = 64 * 1024 * 1024        # bytes after gunzip


def _limit(name, default):
	return int(current_app.config.get(name, default))


def _body():
	"""The request body as parsed JSON. Raises ValueError with a message for the client."""
	raw = request.get_data(cache=True)
	if len(raw) > _limit('INVENTORY_OSQ_MAX_BODY', MAX_BODY):
		raise OverflowError('Body too large.')
	if raw[:2] == b'\x1f\x8b':
		d = zlib.decompressobj(16 + zlib.MAX_WBITS)
		try:
			cap = _limit('INVENTORY_OSQ_MAX_JSON', MAX_JSON)
			raw = d.decompress(raw, cap + 1)
		except zlib.error:
			raise ValueError('Body is not valid gzip.')
		if len(raw) > cap or d.unconsumed_tail:
			raise OverflowError('Decompressed body too large.')
	try:
		return json.loads(raw)
	except (ValueError, UnicodeDecodeError):
		raise ValueError('Body is not valid JSON.')


class OsqPack(MPResource):

	@client_endpoint()
	def get(self, client_id):
		body = svc.build_pack(client_id)
		etag = '"%s"' % body['pack_hash']
		if etag in [t.strip() for t in request.headers.get('If-None-Match', '').split(',')]:
			resp = make_response('', 304)
			resp.headers['ETag'] = etag
			return resp
		result, code = ok(body)
		resp = make_response(json.dumps(result), code)
		resp.headers['Content-Type'] = 'application/json'
		resp.headers['ETag'] = etag
		return resp


class OsqCapabilities(MPResource):

	@client_endpoint()
	def post(self, client_id):
		try:
			caps = core.validate_capabilities(request.get_json(force=True, silent=True), client_id)
		except core.PayloadError as e:
			return fail(400, str(e))
		svc.save_capabilities(client_id, caps)
		return ok({'tables': len(caps['tables'])}, errormsg='')


class OsqResults(MPResource):

	@client_endpoint(verify_signature=False)
	def post(self, client_id):
		raw = request.get_data(cache=True)
		if not isValidSignature(self.req_signature, client_id, hashlib.sha256(raw).hexdigest(), self.req_ts) \
				and not current_app.config.get('ALLOW_MIXED_SIGNATURES'):
			log_Error('[OsqResults] Failed to verify Signature for client (%s)' % client_id)
			return fail(424, 'Failed to verify Signature')
		try:
			payload = core.validate_result(_body(), client_id, _limit('INVENTORY_OSQ_MAX_ROWS', 200000))
		except OverflowError as e:
			return fail(413, str(e))
		except (ValueError, core.PayloadError) as e:
			return fail(400, str(e))
		svc.stage_result(client_id, payload)
		enqueue_client(client_id)
		return ok({'queued': True}, code=202, errormsg='')


inventory_5_api.add_resource(OsqPack,         '/inventory/pack/<string:client_id>')
inventory_5_api.add_resource(OsqCapabilities, '/inventory/capabilities/<string:client_id>')
inventory_5_api.add_resource(OsqResults,      '/inventory/results/<string:client_id>')
