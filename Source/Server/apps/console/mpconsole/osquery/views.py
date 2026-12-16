"""
osquery inventory in the console (JSON endpoints, the pages are templates on top of these).

Pages: /osquery/queries (+ /queries/new, /queries/<id>/edit) and /osquery/query-packs (sidebar section Inventory)

Query editor (admin right or local admin)
    GET    /osquery/packs                       {data: packs (with query_ids and group_ids), queries: the library}
    POST   /osquery/packs                       {name, enabled}
    PUT    /osquery/packs/<id>                  {name, enabled}
    DELETE /osquery/packs/<id>                  (the queries stay in the library)
    PUT    /osquery/packs/<id>/groups           {group_ids: [..]}
    GET/PUT /osquery/group/<group_id>/packs     what ONE client group runs {pack_ids: [..], query_ids: [..]}; owner, group admin or admin
    PUT    /osquery/packs/<id>/queries          {query_ids: [..]}   which queries the pack holds
    POST   /osquery/queries                     {name, sql, interval, mode, ignore_columns, max_rows, enabled}
    PUT    /osquery/queries/<id>                same fields, all optional; `version` goes up when `sql`,
                                                `ignore_columns`, `mode` or `name` change (agents then send a full result)
    DELETE /osquery/queries/<id>                also takes it out of every pack
    A query belongs to the library; packs only list queries. Query names are unique.
Reports (any signed in user)
    Pages: /osquery/search, /osquery/host/<cuuid>, /osquery/changes (sidebar section Inventory)
    GET /osquery/search/queries                 names of the queries that have data
    GET /osquery/search/data?query=&q=&cuuid=&limit=   rows of one query across hosts, q matches the host name or any value
    GET /osquery/apps?bundle_id=&name=          who has an app, with versions
    GET /osquery/client/<cuuid>                 current inventory of one client, grouped by query
    GET /osquery/history?client_id=&query=&days=&limit=
"""
import re
from datetime import datetime, timedelta

from flask import jsonify, render_template, request
from sqlalchemy import Text, cast, desc, or_, select

from . import osquery
from mpconsole.app import db
from mpconsole.app_decorators import login_required
from mpconsole.model import (InvClientCaps, InvCurrent, InvGroupQuery, InvHistory, InvPackAssignment, InvPackQuery, InvQuery,
							 InvQueryPack, InvState, MpClient, MpClientGroups)
from mpconsole.modes import adminRole, groupAdminRights, localAdmin
from mpconsole import osq_core as core

NAME = re.compile(r'^[A-Za-z0-9_.-]{1,64}$')
MIN_INTERVAL = 60
MAX_ROWS_LIMIT = 200000
EDIT_FIELDS = ('name', 'sql', 'interval', 'mode', 'ignore_columns', 'max_rows', 'enabled')


def _admin():
	return adminRole() or localAdmin()


def _forbidden(msg='Administrator access is required.'):
	return jsonify(errormsg=msg), 403


def _bad(msg, code=400):
	return jsonify(errormsg=msg), code


def _int(v, lo, hi):
	return not isinstance(v, bool) and isinstance(v, int) and lo <= v <= hi


def _query_dict(q):
	return {'id': q.id, 'name': q.name, 'sql': q.sql, 'interval': q.interval, 'mode': q.mode,
			'version': q.version, 'ignore_columns': q.ignore_columns or [], 'max_rows': q.max_rows,
			'enabled': bool(q.enabled)}


def _check_query(body, current=None):
	"""Validate the editable fields present in `body`. Returns (clean dict, error message)."""
	out = {}
	if 'name' in body:
		if not isinstance(body['name'], str) or not NAME.match(body['name']):
			return None, 'name must be 1-64 letters, digits, _ . or -.'
		out['name'] = body['name']
	if 'sql' in body:
		try:
			out['sql'] = core.validate_sql(body['sql'])[0]
		except core.SqlError as e:
			return None, str(e)
	if 'interval' in body:
		if not _int(body['interval'], MIN_INTERVAL, 31 * 86400):
			return None, 'interval must be %d to %d seconds.' % (MIN_INTERVAL, 31 * 86400)
		out['interval'] = body['interval']
	if 'mode' in body:
		if body['mode'] not in core.MODES:
			return None, 'mode must be snapshot or diff.'
		out['mode'] = body['mode']
	if 'ignore_columns' in body:
		ic = body['ignore_columns']
		if not isinstance(ic, list) or len(ic) > 100 or not all(isinstance(c, str) and 0 < len(c) <= 64 for c in ic):
			return None, 'ignore_columns must be a list of column names.'
		out['ignore_columns'] = sorted(set(ic))
	if 'max_rows' in body:
		if not _int(body['max_rows'], 1, MAX_ROWS_LIMIT):
			return None, 'max_rows must be 1 to %d.' % MAX_ROWS_LIMIT
		out['max_rows'] = body['max_rows']
	if 'enabled' in body:
		if not isinstance(body['enabled'], (bool, int)):
			return None, 'enabled must be true or false.'
		out['enabled'] = 1 if body['enabled'] else 0
	return out, None


# --------------------------------------------------------------------------- pages

@osquery.route('/', methods=['GET'])
@osquery.route('/queries', methods=['GET'])
@login_required
def queriesPage():
	return render_template('osquery/queries.html', title='Inventory Queries', can_edit=_admin())


@osquery.route('/queries/new', methods=['GET'])
@login_required
def queryNewPage():
	if not _admin():
		return 'Administrator access is required.', 403
	return render_template('osquery/query_edit.html', title='Add Inventory Query', can_edit=True, query=None, packs=[])


@osquery.route('/queries/<int:query_id>/edit', methods=['GET'])
@login_required
def queryEditPage(query_id):
	q = db.session.get(InvQuery, query_id)
	if q is None:
		return 'Query not found.', 404
	in_packs = [p.name for p in InvQueryPack.query.join(InvPackQuery, InvPackQuery.pack_id == InvQueryPack.id)
				.filter(InvPackQuery.query_id == q.id).order_by(InvQueryPack.name).all()]
	return render_template('osquery/query_edit.html', title=('Edit' if _admin() else 'View') + ' Inventory Query',
						   can_edit=_admin(), query=_query_dict(q), packs=in_packs)


@osquery.route('/query-packs', methods=['GET'])
@login_required
def packsPage():
	groups = [{'id': g.group_id, 'name': g.group_name}
			  for g in MpClientGroups.query.order_by(MpClientGroups.group_name).all()]
	return render_template('osquery/packs.html', title='Inventory Query Packs', can_edit=_admin(), groups=groups)


# --------------------------------------------------------------------------- packs

@osquery.route('/packs', methods=['GET'])
@login_required
def packs():
	groups, members = {}, {}
	for a in InvPackAssignment.query.all():
		groups.setdefault(a.pack_id, []).append(a.group_id)
	for l in InvPackQuery.query.all():
		members.setdefault(l.pack_id, []).append(l.query_id)
	return jsonify(
		data=[{'id': p.id, 'name': p.name, 'enabled': bool(p.enabled), 'updated_at': str(p.updated_at),
			   'group_ids': sorted(groups.get(p.id, [])), 'query_ids': sorted(members.get(p.id, []))}
			  for p in InvQueryPack.query.order_by(InvQueryPack.name).all()],
		queries=[_query_dict(q) for q in InvQuery.query.order_by(InvQuery.name).all()])


@osquery.route('/packs', methods=['POST'])
@login_required
def packAdd():
	if not _admin():
		return _forbidden()
	body = request.get_json(silent=True) or {}
	name = body.get('name')
	if not isinstance(name, str) or not NAME.match(name):
		return _bad('name must be 1-64 letters, digits, _ . or -.')
	if InvQueryPack.query.filter(InvQueryPack.name == name).first():
		return _bad('A pack with that name exists.', 409)
	pack = InvQueryPack(name=name, enabled=0 if body.get('enabled') is False else 1)
	db.session.add(pack)
	db.session.commit()
	return jsonify(id=pack.id), 201


@osquery.route('/packs/<int:pack_id>', methods=['PUT'])
@login_required
def packEdit(pack_id):
	if not _admin():
		return _forbidden()
	pack = db.session.get(InvQueryPack, pack_id)
	if pack is None:
		return _bad('Pack not found.', 404)
	body = request.get_json(silent=True) or {}
	if 'name' in body:
		if pack.name == 'default' and body['name'] != 'default':
			return _bad('The default pack cannot be renamed.')
		if not isinstance(body['name'], str) or not NAME.match(body['name']):
			return _bad('name must be 1-64 letters, digits, _ . or -.')
		if InvQueryPack.query.filter(InvQueryPack.name == body['name'], InvQueryPack.id != pack_id).first():
			return _bad('A pack with that name exists.', 409)
		pack.name = body['name']
	if 'enabled' in body:
		pack.enabled = 1 if body['enabled'] else 0
	pack.updated_at = datetime.now()
	db.session.commit()
	return jsonify(result='ok')


@osquery.route('/packs/<int:pack_id>', methods=['DELETE'])
@login_required
def packDelete(pack_id):
	if not _admin():
		return _forbidden()
	pack = db.session.get(InvQueryPack, pack_id)
	if pack is None:
		return _bad('Pack not found.', 404)
	if pack.name == 'default':
		return _bad('The default pack cannot be deleted.')
	# explicit deletes: SQLite and older MySQL tables may not enforce ON DELETE CASCADE; the queries stay
	InvPackQuery.query.filter(InvPackQuery.pack_id == pack_id).delete()
	InvPackAssignment.query.filter(InvPackAssignment.pack_id == pack_id).delete()
	db.session.delete(pack)
	db.session.commit()
	return jsonify(result='ok')


@osquery.route('/packs/<int:pack_id>/groups', methods=['PUT'])
@login_required
def packGroups(pack_id):
	if not _admin():
		return _forbidden()
	if db.session.get(InvQueryPack, pack_id) is None:
		return _bad('Pack not found.', 404)
	ids = (request.get_json(silent=True) or {}).get('group_ids')
	if not isinstance(ids, list) or not all(isinstance(i, str) for i in ids):
		return _bad('group_ids must be a list of client group ids.')
	ids = sorted(set(ids))
	known = {g for (g,) in db.session.execute(select(MpClientGroups.group_id).where(MpClientGroups.group_id.in_(ids)))} if ids else set()
	if set(ids) - known:
		return _bad('Unknown client group: %s' % ', '.join(sorted(set(ids) - known)))
	InvPackAssignment.query.filter(InvPackAssignment.pack_id == pack_id).delete()
	for g in ids:
		db.session.add(InvPackAssignment(pack_id=pack_id, group_id=g))
	db.session.query(InvQueryPack).filter(InvQueryPack.id == pack_id).update({'updated_at': datetime.now()})
	db.session.commit()
	return jsonify(result='ok')


# --------------------------------------------------------------------------- packs of a client group

@osquery.route('/group/<string:group_id>/packs', methods=['GET'])
@login_required
def groupPacks(group_id):
	"""What a client group runs: the default pack (always), the packs assigned to the group, and the single
	queries assigned straight to it. Also the packs and queries that could be added."""
	group = MpClientGroups.query.filter(MpClientGroups.group_id == group_id).first()
	if group is None:
		return _bad('Client group not found.', 404)
	chosen = {a.pack_id for a in InvPackAssignment.query.filter(InvPackAssignment.group_id == group_id).all()}
	direct = {g.query_id for g in InvGroupQuery.query.filter(InvGroupQuery.group_id == group_id).all()}
	counts, by_pack = {}, {}
	for l in InvPackQuery.query.all():
		counts[l.pack_id] = counts.get(l.pack_id, 0) + 1
		by_pack.setdefault(l.query_id, []).append(l.pack_id)
	packs = InvQueryPack.query.order_by(InvQueryPack.name).all()
	names = {p.id: p.name for p in packs}
	default_ids = {p.id for p in packs if p.name == 'default'}
	return jsonify(
		group={'group_id': group.group_id, 'group_name': group.group_name},
		can_edit=bool(groupAdminRights(group_id)),
		packs=[{'id': p.id, 'name': p.name, 'enabled': bool(p.enabled), 'default': p.name == 'default',
				'assigned': p.name == 'default' or p.id in chosen, 'queries': counts.get(p.id, 0)} for p in packs],
		queries=[{'id': q.id, 'name': q.name, 'sql': q.sql, 'interval': q.interval, 'mode': q.mode, 'enabled': bool(q.enabled),
				  'assigned': q.id in direct,
				  'in_default': any(i in default_ids for i in by_pack.get(q.id, [])),
				  'in_packs': sorted(names[i] for i in by_pack.get(q.id, []) if i in names)}
				 for q in InvQuery.query.order_by(InvQuery.name).all()])


@osquery.route('/group/<string:group_id>/packs', methods=['PUT'])
@login_required
def groupPacksSave(group_id):
	"""Set what one client group runs. `pack_ids` and/or `query_ids`: a list that is present replaces that part,
	one that is missing leaves it alone. The default pack is not stored: every client gets it."""
	if MpClientGroups.query.filter(MpClientGroups.group_id == group_id).first() is None:
		return _bad('Client group not found.', 404)
	if not groupAdminRights(group_id):
		return _forbidden('You do not have rights to this client group.')
	body = request.get_json(silent=True) or {}
	if 'pack_ids' not in body and 'query_ids' not in body:
		return _bad('pack_ids or query_ids is required.')

	def ids_of(key):
		v = body.get(key)
		if not isinstance(v, list) or not all(_int(i, 1, 2**31 - 1) for i in v):
			return None, '%s must be a list of ids.' % key
		return sorted(set(v)), None

	pack_ids = query_ids = None
	if 'pack_ids' in body:
		pack_ids, err = ids_of('pack_ids')
		if err:
			return _bad(err)
		rows = InvQueryPack.query.filter(InvQueryPack.id.in_(pack_ids)).all() if pack_ids else []
		if len(rows) != len(pack_ids):
			return _bad('Unknown query pack: %s' % ', '.join(str(i) for i in sorted(set(pack_ids) - {r.id for r in rows})))
		pack_ids = [r.id for r in rows if r.name != 'default']
	if 'query_ids' in body:
		query_ids, err = ids_of('query_ids')
		if err:
			return _bad(err)
		known = {i for (i,) in db.session.execute(select(InvQuery.id).where(InvQuery.id.in_(query_ids)))} if query_ids else set()
		if set(query_ids) - known:
			return _bad('Unknown query id: %s' % ', '.join(str(i) for i in sorted(set(query_ids) - known)))

	if pack_ids is not None:
		InvPackAssignment.query.filter(InvPackAssignment.group_id == group_id).delete()
		for i in pack_ids:
			db.session.add(InvPackAssignment(pack_id=i, group_id=group_id))
		if pack_ids:
			db.session.query(InvQueryPack).filter(InvQueryPack.id.in_(pack_ids)).update({'updated_at': datetime.now()}, synchronize_session=False)
	if query_ids is not None:
		InvGroupQuery.query.filter(InvGroupQuery.group_id == group_id).delete()
		for i in query_ids:
			db.session.add(InvGroupQuery(group_id=group_id, query_id=i))
	db.session.commit()
	return jsonify(result='ok')


# --------------------------------------------------------------------------- pack contents

@osquery.route('/packs/<int:pack_id>/queries', methods=['PUT'])
@login_required
def packQueries(pack_id):
	if not _admin():
		return _forbidden()
	if db.session.get(InvQueryPack, pack_id) is None:
		return _bad('Pack not found.', 404)
	ids = (request.get_json(silent=True) or {}).get('query_ids')
	if not isinstance(ids, list) or not all(_int(i, 1, 2**31 - 1) for i in ids):
		return _bad('query_ids must be a list of query ids.')
	ids = sorted(set(ids))
	known = {i for (i,) in db.session.execute(select(InvQuery.id).where(InvQuery.id.in_(ids)))} if ids else set()
	if set(ids) - known:
		return _bad('Unknown query id: %s' % ', '.join(str(i) for i in sorted(set(ids) - known)))
	InvPackQuery.query.filter(InvPackQuery.pack_id == pack_id).delete()
	for i in ids:
		db.session.add(InvPackQuery(pack_id=pack_id, query_id=i))
	db.session.query(InvQueryPack).filter(InvQueryPack.id == pack_id).update({'updated_at': datetime.now()})
	db.session.commit()
	return jsonify(result='ok')


# --------------------------------------------------------------------------- queries

def _touch_packs_of(query_id):
	"""Packs holding the query changed: keep their modified time current."""
	ids = [p for (p,) in db.session.execute(select(InvPackQuery.pack_id).where(InvPackQuery.query_id == query_id))]
	if ids:
		db.session.query(InvQueryPack).filter(InvQueryPack.id.in_(ids)).update({'updated_at': datetime.now()}, synchronize_session=False)


@osquery.route('/queries', methods=['POST'])
@login_required
def queryAdd():
	if not _admin():
		return _forbidden()
	body = request.get_json(silent=True) or {}
	for f in ('name', 'sql'):
		if f not in body:
			return _bad('%s is required.' % f)
	clean, err = _check_query(body)
	if err:
		return _bad(err)
	if InvQuery.query.filter(InvQuery.name == clean['name']).first():
		return _bad('A query with that name exists.', 409)
	q = InvQuery(version=1, **clean)
	db.session.add(q)
	db.session.commit()
	return jsonify(id=q.id, version=1), 201


@osquery.route('/queries/<int:query_id>', methods=['PUT'])
@login_required
def queryEdit(query_id):
	if not _admin():
		return _forbidden()
	q = db.session.get(InvQuery, query_id)
	if q is None:
		return _bad('Query not found.', 404)
	body = request.get_json(silent=True) or {}
	clean, err = _check_query({k: v for k, v in body.items() if k in EDIT_FIELDS})
	if err:
		return _bad(err)
	if 'name' in clean and clean['name'] != q.name and InvQuery.query.filter(InvQuery.name == clean['name']).first():
		return _bad('A query with that name exists.', 409)

	bump = ('sql' in clean and clean['sql'] != q.sql) or \
		('ignore_columns' in clean and clean['ignore_columns'] != sorted(q.ignore_columns or [])) or \
		('mode' in clean and clean['mode'] != q.mode) or \
		('name' in clean and clean['name'] != q.name)
	for k, v in clean.items():
		setattr(q, k, v)
	if bump:
		q.version += 1
	_touch_packs_of(q.id)
	db.session.commit()
	return jsonify(result='ok', version=q.version)


@osquery.route('/queries/<int:query_id>', methods=['DELETE'])
@login_required
def queryDelete(query_id):
	if not _admin():
		return _forbidden()
	q = db.session.get(InvQuery, query_id)
	if q is None:
		return _bad('Query not found.', 404)
	_touch_packs_of(q.id)
	InvPackQuery.query.filter(InvPackQuery.query_id == q.id).delete()
	InvGroupQuery.query.filter(InvGroupQuery.query_id == q.id).delete()
	db.session.delete(q)
	db.session.commit()
	return jsonify(result='ok')   # the API worker purges the rows of a query no pack has any more


# --------------------------------------------------------------------------- reports

def _like(value):
	return '%' + value.replace('\\', '\\\\').replace('%', '\\%').replace('_', '\\_') + '%'


SEARCH_LIMIT = 5000


@osquery.route('/search', methods=['GET'])
@login_required
def searchPage():
	return render_template('osquery/search.html', title='Inventory Search', limit=SEARCH_LIMIT)


@osquery.route('/host/<string:cuuid>', methods=['GET'])
@login_required
def hostPage(cuuid):
	if len(cuuid) > 64:
		return 'Invalid client id.', 404
	client = MpClient.query.filter(MpClient.cuuid == cuuid).first()
	return render_template('osquery/host.html', title='Host Inventory', cuuid=cuuid,
						   hostname=client.hostname if client else cuuid)


@osquery.route('/changes', methods=['GET'])
@login_required
def changesPage():
	return render_template('osquery/changes.html', title='Inventory Changes', limit=SEARCH_LIMIT)


@osquery.route('/search/queries', methods=['GET'])
@login_required
def searchQueries():
	names = {n for (n,) in db.session.execute(select(InvCurrent.query_name).distinct())}
	return jsonify(data=sorted(names))


@osquery.route('/search/data', methods=['GET'])
@login_required
def searchData():
	"""Rows of ONE query across hosts. The query name is required so the search always starts from the query_name index."""
	query = (request.args.get('query') or '').strip()
	if not NAME.match(query):
		return _bad('query is required.')
	text = (request.args.get('q') or '').strip()
	cuuid = (request.args.get('cuuid') or '').strip()
	limit = min(max(request.args.get('limit', SEARCH_LIMIT, type=int), 1), SEARCH_LIMIT)

	stmt = (select(MpClient.cuuid, MpClient.hostname, InvCurrent.data, InvCurrent.first_seen, InvCurrent.last_seen)
			.join(MpClient, MpClient.cuuid == InvCurrent.client_id)
			.where(InvCurrent.query_name == query))
	if cuuid:
		stmt = stmt.where(InvCurrent.client_id == cuuid)
	if text:
		pattern = _like(text)
		stmt = stmt.where(or_(MpClient.hostname.like(pattern, escape='\\'),
							  cast(InvCurrent.data, Text).like(pattern, escape='\\')))
	# one more than the limit, to tell the page the result was cut
	rows = db.session.execute(stmt.order_by(MpClient.hostname).limit(limit + 1)).all()
	truncated = len(rows) > limit
	rows = rows[:limit]

	columns = []
	for r in rows:
		for k in (r.data or {}):
			if k not in columns:
				columns.append(k)
	return jsonify(columns=columns, truncated=truncated, limit=limit,
				   data=[dict(r.data or {}, _cuuid=r.cuuid, _hostname=r.hostname,
							  _first_seen=str(r.first_seen), _last_seen=str(r.last_seen)) for r in rows])


@osquery.route('/apps', methods=['GET'])
@login_required
def appSearch():
	bundle_id = (request.args.get('bundle_id') or '').strip()
	name = (request.args.get('name') or '').strip()
	if not bundle_id and not name:
		return _bad('bundle_id or name is required.')
	limit = min(max(request.args.get('limit', 1000, type=int), 1), 10000)
	version = InvCurrent.data['bundle_short_version'].as_string()
	app_name = InvCurrent.data['name'].as_string()
	stmt = (select(MpClient.cuuid, MpClient.hostname, InvCurrent.bundle_id, app_name.label('name'),
				   version.label('version'), InvCurrent.last_seen)
			.join(MpClient, MpClient.cuuid == InvCurrent.client_id)
			.where(InvCurrent.query_name == 'apps'))
	if bundle_id:
		stmt = stmt.where(InvCurrent.bundle_id == bundle_id)
	if name:
		stmt = stmt.where(app_name.like(_like(name), escape='\\'))
	rows = db.session.execute(stmt.order_by(MpClient.hostname).limit(limit)).all()
	return jsonify(data=[{'cuuid': r.cuuid, 'hostname': r.hostname, 'bundle_id': r.bundle_id, 'name': r.name,
						  'version': r.version, 'last_seen': str(r.last_seen)} for r in rows])


@osquery.route('/client/<string:cuuid>', methods=['GET'])
@login_required
def clientInventory(cuuid):
	if len(cuuid) > 64:
		return _bad('Invalid client id.')
	out = {}
	for r in InvCurrent.query.filter(InvCurrent.client_id == cuuid).order_by(InvCurrent.query_name, InvCurrent.first_seen).all():
		out.setdefault(r.query_name, []).append({'data': r.data, 'first_seen': str(r.first_seen), 'last_seen': str(r.last_seen)})
	state = {s.query_name: {'version': s.query_version, 'needs_resync': bool(s.needs_resync), 'updated_at': str(s.updated_at)}
			 for s in InvState.query.filter(InvState.client_id == cuuid).all()}
	caps = db.session.get(InvClientCaps, cuuid)
	return jsonify(queries=out, state=state,
				   capabilities=None if caps is None else {'osquery_version': caps.osquery_version, 'tables': len(caps.tables or []),
														   'updated_at': str(caps.updated_at)})


@osquery.route('/history', methods=['GET'])
@login_required
def history():
	days = min(max(request.args.get('days', 30, type=int), 1), 3650)
	limit = min(max(request.args.get('limit', 500, type=int), 1), SEARCH_LIMIT)
	stmt = select(InvHistory).where(InvHistory.ts >= datetime.now() - timedelta(days=days))
	for arg, col in (('client_id', InvHistory.client_id), ('query', InvHistory.query_name), ('action', InvHistory.action)):
		v = request.args.get(arg)
		if v:
			stmt = stmt.where(col == v)
	rows = db.session.execute(stmt.order_by(desc(InvHistory.ts), desc(InvHistory.id)).limit(limit)).scalars().all()
	names = dict(db.session.execute(select(MpClient.cuuid, MpClient.hostname)
									.where(MpClient.cuuid.in_({r.client_id for r in rows}))).all()) if rows else {}
	return jsonify(data=[{'id': r.id, 'client_id': r.client_id, 'hostname': names.get(r.client_id, ''), 'query': r.query_name,
						  'action': r.action, 'data': r.data, 'ts': str(r.ts)} for r in rows])
