"""
osquery inventory, server side: build a client's query pack, store its capabilities, and the
worker that turns staged results into inv_current / inv_history / inv_state.

The routes (inventory_5/osq_routes.py) only validate and stage. All state changes happen in
process_staging(), which has to run in ONE process at a time (conf/scripts/MPInvOsqWorker.py,
from a systemd timer or cron).
"""
from contextlib import contextmanager
from datetime import datetime, timedelta

from sqlalchemy import delete, func, select, update

from mpapi.extensions import db
from mpapi.model import (InvClientCaps, InvCurrent, InvGroupQuery, InvHistory, InvPackAssignment, InvPackQuery, InvQuery, InvQueryPack,
						 InvStaging, InvState, MpClientGroupMembers)
from mpapi.mplogger import log_Error, log_Info, log_Warn
from mpapi.shared import osq_core as core

DEFAULT_PACK = 'default'
BATCH = 500


def _now():
	return datetime.now()


# --------------------------------------------------------------------------- pack

def effective_queries(client_id):
	"""Enabled queries for a client: those in the default pack, those in the packs assigned to its client
	groups (disabled packs are skipped), and the queries assigned straight to its groups. Query names are
	unique, so a query reached twice is one query. Returns {name: InvQuery}."""
	group_ids = [g for (g,) in db.session.execute(
		select(MpClientGroupMembers.group_id).where(MpClientGroupMembers.cuuid == client_id))]
	assigned, direct = [], []
	if group_ids:
		assigned = [p for (p,) in db.session.execute(
			select(InvPackAssignment.pack_id).where(InvPackAssignment.group_id.in_(group_ids)))]
		direct = [q for (q,) in db.session.execute(
			select(InvGroupQuery.query_id).where(InvGroupQuery.group_id.in_(group_ids)))]

	packs = db.session.execute(select(InvQueryPack).where(InvQueryPack.enabled == 1)).scalars().all()
	live = {p.id for p in packs}
	chosen = {p.id for p in packs if p.name == DEFAULT_PACK} | (set(assigned) & live)
	out = {}
	if chosen:
		for q in db.session.execute(select(InvQuery).join(InvPackQuery, InvPackQuery.query_id == InvQuery.id)
									.where(InvPackQuery.pack_id.in_(chosen), InvQuery.enabled == 1)
									.order_by(InvQuery.name)).scalars():
			out[q.name] = q
	if direct:
		for q in db.session.execute(select(InvQuery).where(InvQuery.id.in_(set(direct)), InvQuery.enabled == 1)
									.order_by(InvQuery.name)).scalars():
			out[q.name] = q
	return out


def query_dict(q):
	return {'name': q.name, 'sql': q.sql, 'interval': q.interval, 'mode': q.mode, 'version': q.version,
			'ignore_columns': sorted(q.ignore_columns or []), 'max_rows': q.max_rows}


def build_pack(client_id):
	"""The /pack response body. Queries that read a table the client's osquery library does not have
	are left out. Until the client has reported its capabilities nothing is served, so it never
	runs a query it cannot run."""
	caps = db.session.get(InvClientCaps, client_id)
	have = set(caps.tables or []) if caps else None
	queries = []
	for name, q in sorted(effective_queries(client_id).items()):
		if have is None:
			continue
		try:
			needed = core.sql_tables(q.sql)
		except Exception:
			continue
		if any(t not in have for t in needed):
			continue
		queries.append(query_dict(q))

	names = {q['name'] for q in queries}
	resync = sorted(n for (n,) in db.session.execute(
		select(InvState.query_name).where(InvState.client_id == client_id, InvState.needs_resync == 1)) if n in names)
	body = {'resync': resync, 'queries': queries}
	body['pack_hash'] = core.pack_hash(body)
	return body


def save_capabilities(client_id, caps):
	row = db.session.get(InvClientCaps, client_id)
	if row is None:
		db.session.add(InvClientCaps(client_id=client_id, osquery_version=caps['osquery_version'],
									 tables=caps['tables'], updated_at=_now()))
	else:
		row.osquery_version, row.tables, row.updated_at = caps['osquery_version'], caps['tables'], _now()
	db.session.commit()


def stage_result(client_id, payload):
	db.session.add(InvStaging(client_id=client_id, payload=payload, received_at=_now(), processed=0))
	db.session.commit()


# --------------------------------------------------------------------------- worker

class Discard(Exception):
	"""The result cannot be applied. `resync` asks the agent for a full result next time."""

	def __init__(self, message, resync=False):
		super().__init__(message)
		self.resync = resync


def _set_state(client_id, name, version, rhash, resync, now):
	st = db.session.get(InvState, (client_id, name))
	if st is None:
		db.session.add(InvState(client_id=client_id, query_name=name, query_version=version, result_hash=rhash,
								needs_resync=1 if resync else 0, updated_at=now))
	else:
		st.query_version, st.result_hash, st.needs_resync, st.updated_at = version, rhash, 1 if resync else 0, now


def _flag_resync(client_id, name, version, now):
	st = db.session.get(InvState, (client_id, name))
	if st is None:
		db.session.add(InvState(client_id=client_id, query_name=name, query_version=version, result_hash='',
								needs_resync=1, updated_at=now))
	else:
		st.needs_resync, st.updated_at = 1, now


def _history(client_id, name, action, rows, ts):
	if rows:
		db.session.execute(InvHistory.__table__.insert(), [
			{'client_id': client_id, 'query_name': name, 'action': action, 'data': d, 'ts': ts} for d in rows])


def _current_hashes(client_id, name):
	return [h for (h,) in db.session.execute(select(InvCurrent.row_hash).where(
		InvCurrent.client_id == client_id, InvCurrent.query_name == name))]


def _insert_current(client_id, name, rows, now):
	if rows:
		db.session.execute(InvCurrent.__table__.insert(), [
			{'client_id': client_id, 'query_name': name, 'row_hash': h, 'data': d, 'first_seen': now, 'last_seen': now}
			for h, d in rows])


def _touch(client_id, name, hashes, now):
	hashes = list(hashes)
	for i in range(0, len(hashes), 500):
		db.session.execute(update(InvCurrent).where(
			InvCurrent.client_id == client_id, InvCurrent.query_name == name,
			InvCurrent.row_hash.in_(hashes[i:i + 500])).values(last_seen=now))


def _delete_current(client_id, name, hashes):
	hashes = list(hashes)
	for i in range(0, len(hashes), 500):
		db.session.execute(delete(InvCurrent).where(
			InvCurrent.client_id == client_id, InvCurrent.query_name == name,
			InvCurrent.row_hash.in_(hashes[i:i + 500])))


def _apply_full(client_id, q, p, now):
	ignore = q.ignore_columns or []
	new = {}
	for row in p['rows']:
		data = {k: v for k, v in row.items() if k not in ignore}
		new[core.row_hash(data)] = data
	existing = set(_current_hashes(client_id, q.name))
	gone, fresh, kept = existing - set(new), set(new) - existing, existing & set(new)

	if gone:
		old = {}
		for h, d in db.session.execute(select(InvCurrent.row_hash, InvCurrent.data).where(
				InvCurrent.client_id == client_id, InvCurrent.query_name == q.name)):
			if h in gone:
				old[h] = d
		_history(client_id, q.name, 'removed', list(old.values()), now)
		_delete_current(client_id, q.name, gone)
	_touch(client_id, q.name, kept, now)
	_insert_current(client_id, q.name, [(h, new[h]) for h in fresh], now)
	_history(client_id, q.name, 'added', [new[h] for h in fresh], now)


def _apply_diff(client_id, q, p, now):
	ignore = q.ignore_columns or []
	added = {}
	for a in p['added']:
		data = {k: v for k, v in a['data'].items() if k not in ignore}
		if core.row_hash(data) != a['row_hash']:
			# agent and server disagree on the hash: the stored rows cannot be trusted
			raise Discard('row_hash mismatch for a row of %s' % q.name, resync=True)
		added[a['row_hash']] = data

	existing = set(_current_hashes(client_id, q.name))
	removed = set(p['removed']) & existing
	if removed:
		old = [d for h, d in db.session.execute(select(InvCurrent.row_hash, InvCurrent.data).where(
			InvCurrent.client_id == client_id, InvCurrent.query_name == q.name)) if h in removed]
		_history(client_id, q.name, 'removed', old, now)
		_delete_current(client_id, q.name, removed)
	fresh = {h: d for h, d in added.items() if h not in existing}
	_touch(client_id, q.name, set(added) & existing, now)
	_insert_current(client_id, q.name, list(fresh.items()), now)
	_history(client_id, q.name, 'added', list(fresh.values()), now)


def process_result(payload, now=None):
	"""Apply one validated result. Returns a note ('' when it is clean). Raises Discard."""
	now = now or _now()
	cid, name = payload['client_id'], payload['query']
	q = effective_queries(cid).get(name)
	if q is None:
		raise Discard('query %s is not assigned to the client' % name)
	if payload['query_version'] != q.version:
		raise Discard('query %s version %d is not the current version %d'
					  % (name, payload['query_version'], q.version), resync=True)
	limit = q.max_rows
	if len(payload['rows']) > limit or len(payload['added']) > limit:
		raise Discard('query %s returned more than max_rows (%d)' % (name, limit), resync=True)
	if payload['mode'] != q.mode:
		raise Discard('query %s mode %s differs from the pack (%s)' % (name, payload['mode'], q.mode), resync=True)

	full = payload['mode'] == 'snapshot' or payload['full']
	st = db.session.get(InvState, (cid, name))
	if not full and (st is None or st.query_version != q.version or st.needs_resync):
		raise Discard('diff for %s needs a full result first' % name, resync=True)

	(_apply_full if full else _apply_diff)(cid, q, payload, now)
	db.session.flush()

	actual = core.result_hash(_current_hashes(cid, name))
	note = ''
	if actual != payload['result_hash']:
		if full:
			# a full result is the baseline; asking for another one would loop forever
			note = 'result_hash differs from the stored rows after a full result'
			log_Warn('[osq] %s %s: %s' % (cid, name, note))
		else:
			_set_state(cid, name, q.version, actual, True, now)
			return 'result_hash mismatch after diff, full result requested'
	_set_state(cid, name, q.version, actual, False, now)
	return note


@contextmanager
def client_lock(client_id, wait=30):
	"""One process at a time applies results for a client (MySQL named lock; other databases, as in
	the tests, run single process). Yields False when the lock could not be taken in `wait` seconds."""
	conn = None
	if db.engine.dialect.name != 'mysql':
		yield True
		return
	conn = db.engine.connect()
	name = 'osq:' + client_id[:60]
	try:
		got = conn.exec_driver_sql('SELECT GET_LOCK(%s, %s)', (name, wait)).scalar() == 1
		try:
			yield got
		finally:
			if got:
				conn.exec_driver_sql('SELECT RELEASE_LOCK(%s)', (name,))
	finally:
		conn.close()


def process_staging(limit=BATCH, client_id=None):
	"""Apply unprocessed staged results in id order (one client's, or everyone's). Returns the number
	handled. A client is skipped when another process is working on it."""
	stmt = select(InvStaging).where(InvStaging.processed == 0).order_by(InvStaging.id).limit(limit)
	if client_id:
		stmt = stmt.where(InvStaging.client_id == client_id)
	handled = 0
	for cid in dict.fromkeys(r.client_id for r in db.session.execute(stmt).scalars().all()):
		with client_lock(cid, wait=0 if not client_id else 30) as got:
			if not got:
				continue
			db.session.expire_all()
			rows = db.session.execute(select(InvStaging).where(InvStaging.processed == 0, InvStaging.client_id == cid)
									  .order_by(InvStaging.id).limit(limit)).scalars().all()
			for row in rows:
				_process_row(row)
				handled += 1
	return handled


def _process_row(row):
	note = ''
	try:
		note = process_result(row.payload)
		db.session.commit()
	except Discard as d:
		db.session.rollback()
		note = str(d)
		if d.resync:
			_flag_resync(row.client_id, row.payload.get('query', ''), int(row.payload.get('query_version') or 1), _now())
		log_Warn('[osq] %s: %s' % (row.client_id, note))
	except Exception as e:
		db.session.rollback()
		note = 'error: %s' % e
		log_Error('[osq] %s: %s' % (row.client_id, note))
	row = db.session.get(InvStaging, row.id)
	row.processed, row.error = 1, note[:65000] or None
	db.session.commit()


# --------------------------------------------------------------------------- housekeeping

def purge_removed_queries():
	"""Drop rows and state of queries nobody can run any more: deleted, disabled, or in no enabled pack and
	assigned to no group. Returns rows removed."""
	via_pack = {n for (n,) in db.session.execute(
		select(InvQuery.name).join(InvPackQuery, InvPackQuery.query_id == InvQuery.id)
		.join(InvQueryPack, InvQueryPack.id == InvPackQuery.pack_id)
		.where(InvQuery.enabled == 1, InvQueryPack.enabled == 1))}
	via_group = {n for (n,) in db.session.execute(
		select(InvQuery.name).join(InvGroupQuery, InvGroupQuery.query_id == InvQuery.id).where(InvQuery.enabled == 1))}
	live = via_pack | via_group
	total = 0
	for table in (InvCurrent, InvState):
		names = {n for (n,) in db.session.execute(select(table.query_name).distinct())}
		for n in names - live:
			total += db.session.execute(delete(table).where(table.query_name == n)).rowcount or 0
	db.session.commit()
	return total


def purge_retention(history_days=90, staging_days=7):
	"""Remove old history and processed staging rows. Returns (history, staging) removed."""
	now = _now()
	h = db.session.execute(delete(InvHistory).where(InvHistory.ts < now - timedelta(days=history_days))).rowcount
	s = db.session.execute(delete(InvStaging).where(InvStaging.processed == 1,
													InvStaging.received_at < now - timedelta(days=staging_days))).rowcount
	db.session.commit()
	return h or 0, s or 0


def seed_default_pack():
	"""Create the 'default' pack (system_info, os_version, apps) when it does not exist."""
	pack = db.session.execute(select(InvQueryPack).where(InvQueryPack.name == DEFAULT_PACK)).scalar_one_or_none()
	if pack is not None:
		return pack
	pack = InvQueryPack(name=DEFAULT_PACK, enabled=1)
	db.session.add(pack)
	db.session.flush()
	for name, sql, interval in DEFAULT_QUERIES:
		q = db.session.execute(select(InvQuery).where(InvQuery.name == name)).scalar_one_or_none()
		if q is None:
			q = InvQuery(name=name, sql=sql, interval=interval, mode='diff' if name == 'apps' else 'snapshot',
						 version=1, ignore_columns=[], max_rows=5000, enabled=1)
			db.session.add(q)
			db.session.flush()
		db.session.add(InvPackQuery(pack_id=pack.id, query_id=q.id))
	db.session.commit()
	return pack


DEFAULT_QUERIES = [
	('system_info', 'SELECT hostname, computer_name, hardware_model, hardware_serial, cpu_brand, physical_memory FROM system_info;', 86400),
	('os_version', 'SELECT name, version, major, minor, patch, build, platform FROM os_version;', 86400),
	('apps', 'SELECT name, bundle_identifier, bundle_short_version, path FROM apps;', 86400),
]
