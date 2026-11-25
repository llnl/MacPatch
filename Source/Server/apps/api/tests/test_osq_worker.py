"""Worker and API scenarios on an in-memory SQLite database (the real models, MySQL only differs in types)."""
import gzip, hashlib, json
from datetime import datetime, timedelta

import pytest
from flask import Flask
from sqlalchemy import select

from mpapi.extensions import db
from mpapi import model as m
from mpapi.shared import osq_core as core, osq_service as svc

TABLES = ['apps', 'os_version', 'system_info']


@pytest.fixture
def app():
    app = Flask(__name__)
    app.config.update(SQLALCHEMY_DATABASE_URI='sqlite://', TESTING=True, REQUIRE_SIGNATURES=False,
                      ALLOW_MIXED_SIGNATURES=True, CELERY_BROKER_URL='memory://', CELERY_TASK_ALWAYS_EAGER=True)
    db.init_app(app)
    from mpapi.celery_app import init_celery
    init_celery(app)
    with app.app_context():
        for t in (m.InvQueryPack, m.InvQuery, m.InvPackQuery, m.InvPackAssignment, m.InvGroupQuery, m.InvClientCaps, m.InvState, m.InvCurrent,
                  m.InvHistory, m.InvStaging, m.MpClientGroupMembers):
            t.__table__.create(db.engine)
        svc.seed_default_pack()
        yield app


def rows(*names):
    return [{'name': n, 'bundle_identifier': 'com.x.' + n, 'bundle_short_version': '1', 'path': '/A/' + n} for n in names]


def full(cid='C1', name='apps', rs=None, version=1, mode='diff'):
    rs = rows('a', 'b') if rs is None else rs
    return {'client_id': cid, 'query': name, 'query_version': version, 'collected_at': 1, 'mode': mode, 'full': True,
            'result_hash': core.result_hash(core.row_hash(r) for r in rs), 'rows': rs, 'added': [], 'removed': []}


def diff(cid='C1', name='apps', add=(), remove=(), final=None, version=1):
    return {'client_id': cid, 'query': name, 'query_version': version, 'collected_at': 2, 'mode': 'diff', 'full': False,
            'result_hash': core.result_hash(final), 'rows': [],
            'added': [{'row_hash': core.row_hash(r), 'data': r} for r in add], 'removed': [core.row_hash(r) for r in remove]}


def current(cid='C1', name='apps'):
    return {d['name'] for (d,) in db.session.execute(select(m.InvCurrent.data).where(
        m.InvCurrent.client_id == cid, m.InvCurrent.query_name == name))}


def history(action):
    return sorted(d['name'] for (d,) in db.session.execute(select(m.InvHistory.data).where(m.InvHistory.action == action)))


def stage(p):
    svc.stage_result(p['client_id'], p)
    return svc.process_staging()


def last_error():
    return db.session.execute(select(m.InvStaging.error).order_by(m.InvStaging.id.desc())).scalars().first()


def test_full_then_diff(app):
    assert stage(full()) == 1 and last_error() is None
    assert current() == {'a', 'b'} and history('added') == ['a', 'b']
    a, b, c = rows('a', 'b', 'c')
    stage(diff(add=[c], remove=[a], final=[core.row_hash(b), core.row_hash(c)]))
    assert last_error() is None
    assert current() == {'b', 'c'} and history('removed') == ['a'] and history('added') == ['a', 'b', 'c']
    st = db.session.get(m.InvState, ('C1', 'apps'))
    assert st.needs_resync == 0 and st.result_hash == core.result_hash([core.row_hash(b), core.row_hash(c)])


def test_snapshot_replaces_rows(app):
    p = full(name='os_version', rs=[{'name': 'macOS', 'version': '15'}], mode='snapshot')
    stage(p)
    p2 = full(name='os_version', rs=[{'name': 'macOS', 'version': '16'}], mode='snapshot')
    stage(p2)
    assert {d['version'] for (d,) in db.session.execute(select(m.InvCurrent.data).where(m.InvCurrent.query_name == 'os_version'))} == {'16'}
    assert history('removed') == ['macOS']


def test_diff_without_baseline_requests_resync(app):
    a, = rows('a')
    stage(diff(add=[a], final=[core.row_hash(a)]))
    assert 'full result' in last_error()
    assert current() == set()
    assert db.session.get(m.InvState, ('C1', 'apps')).needs_resync == 1


def test_hash_mismatch_flags_resync_and_full_clears(app):
    stage(full())
    c, = rows('c')
    stage(diff(add=[c], final=[core.row_hash(c)]))             # agent's total does not match the server's
    assert 'mismatch' in last_error()
    assert db.session.get(m.InvState, ('C1', 'apps')).needs_resync == 1
    assert svc.build_pack('C1')['resync'] == []                 # no caps yet -> nothing served
    svc.save_capabilities('C1', {'osquery_version': '5', 'tables': TABLES})
    assert svc.build_pack('C1')['resync'] == ['apps']
    stage(full(rs=rows('a', 'b', 'c')))
    assert db.session.get(m.InvState, ('C1', 'apps')).needs_resync == 0
    assert current() == {'a', 'b', 'c'}


def test_version_bump(app):
    stage(full())
    q = db.session.execute(select(m.InvQuery).where(m.InvQuery.name == 'apps')).scalar_one()
    q.version = 2
    db.session.commit()
    stage(full(version=1))
    assert 'version' in last_error()
    stage(full(version=2, rs=rows('z')))
    assert last_error() is None and current() == {'z'}


def test_query_removed_purges_rows(app):
    stage(full())
    db.session.execute(m.InvPackQuery.__table__.delete())
    db.session.execute(m.InvQuery.__table__.delete().where(m.InvQuery.name == 'apps'))
    db.session.commit()
    assert svc.purge_removed_queries() >= 3
    assert current() == set() and db.session.get(m.InvState, ('C1', 'apps')) is None


def test_unassigned_query_discarded(app):
    stage(full(name='nope'))
    assert 'not assigned' in last_error()


def test_max_rows_enforced(app):
    q = db.session.execute(select(m.InvQuery).where(m.InvQuery.name == 'apps')).scalar_one()
    q.max_rows = 1
    db.session.commit()
    stage(full())
    assert 'max_rows' in last_error() and current() == set()


def test_diff_row_hash_mismatch_discarded(app):
    stage(full())
    c, = rows('c')
    p = diff(add=[c], final=[])
    p['added'][0]['row_hash'] = 'b' * 64
    stage(p)
    assert 'row_hash' in last_error() and current() == {'a', 'b'}


def test_ignore_columns_applied(app):
    q = db.session.execute(select(m.InvQuery).where(m.InvQuery.name == 'apps')).scalar_one()
    q.ignore_columns = ['path']
    db.session.commit()
    rs = rows('a')
    ignoring = core.row_hash(rs[0], ['path'])
    p = full(rs=rs)
    p['result_hash'] = core.result_hash([ignoring])
    stage(p)
    assert last_error() is None
    (d,), = db.session.execute(select(m.InvCurrent.data)).all()
    assert 'path' not in d


def test_bad_payload_does_not_stop_queue(app):
    db.session.add(m.InvStaging(client_id='C1', payload={'junk': True}, received_at=datetime.now()))
    db.session.commit()
    stage(full())
    assert current() == {'a', 'b'}
    errs = db.session.execute(select(m.InvStaging.error).order_by(m.InvStaging.id)).scalars().all()
    assert errs[0] is not None and errs[1] is None


def test_pack_filters_by_caps_and_assignment(app):
    assert svc.build_pack('C1')['queries'] == []                # unknown capabilities
    svc.save_capabilities('C1', {'osquery_version': '5', 'tables': ['apps', 'os_version', 'processes']})
    names = [q['name'] for q in svc.build_pack('C1')['queries']]
    assert names == ['apps', 'os_version']                      # system_info table missing
    # a library query that is in no pack the client has is not served
    procs = m.InvQuery(name='procs', sql='SELECT name FROM processes', interval=60, mode='snapshot')
    sec = m.InvQueryPack(name='sec', enabled=1)
    db.session.add_all([procs, sec]); db.session.flush()
    db.session.add(m.InvPackQuery(pack_id=sec.id, query_id=procs.id))
    db.session.add(m.InvPackAssignment(pack_id=sec.id, group_id='G1'))
    db.session.commit()
    assert 'procs' not in [q['name'] for q in svc.build_pack('C1')['queries']]
    # ...until the client's group is assigned the pack
    db.session.add(m.MpClientGroupMembers(rid=1, group_id='G1', cuuid='C1'))
    db.session.commit()
    q = {q['name']: q for q in svc.build_pack('C1')['queries']}
    assert sorted(q) == ['apps', 'os_version', 'procs'] and q['procs']['interval'] == 60
    h1 = svc.build_pack('C1')['pack_hash']
    assert svc.build_pack('C1')['pack_hash'] == h1
    # a disabled pack drops its queries
    sec.enabled = 0
    db.session.commit()
    assert 'procs' not in [q['name'] for q in svc.build_pack('C1')['queries']]


def test_query_in_two_packs_is_served_once(app):
    svc.save_capabilities('C1', {'osquery_version': '5', 'tables': TABLES})
    apps = db.session.execute(select(m.InvQuery).where(m.InvQuery.name == 'apps')).scalar_one()
    sec = m.InvQueryPack(name='sec', enabled=1)
    db.session.add(sec); db.session.flush()
    db.session.add(m.InvPackQuery(pack_id=sec.id, query_id=apps.id))
    db.session.add(m.InvPackAssignment(pack_id=sec.id, group_id='G1'))
    db.session.add(m.MpClientGroupMembers(rid=1, group_id='G1', cuuid='C1'))
    db.session.commit()
    assert [q['name'] for q in svc.build_pack('C1')['queries']].count('apps') == 1


def test_seed_is_idempotent_and_links_default_queries(app):
    pack = svc.seed_default_pack()
    assert pack.name == 'default'
    linked = db.session.execute(select(m.InvQuery.name).join(m.InvPackQuery, m.InvPackQuery.query_id == m.InvQuery.id)
                                .where(m.InvPackQuery.pack_id == pack.id)).scalars().all()
    assert sorted(linked) == ['apps', 'os_version', 'system_info']


def test_query_only_in_a_removed_pack_is_purged(app):
    stage(full())
    apps = db.session.execute(select(m.InvQuery).where(m.InvQuery.name == 'apps')).scalar_one()
    db.session.execute(m.InvPackQuery.__table__.delete().where(m.InvPackQuery.query_id == apps.id))   # taken out of every pack
    db.session.commit()
    assert svc.purge_removed_queries() >= 3 and current() == set()


def test_query_assigned_straight_to_a_group_reaches_its_clients_only(app):
    svc.save_capabilities('C1', {'osquery_version': '5', 'tables': TABLES + ['processes']})
    svc.save_capabilities('C2', {'osquery_version': '5', 'tables': TABLES + ['processes']})
    procs = m.InvQuery(name='procs', sql='SELECT name FROM processes', interval=60, mode='snapshot')
    db.session.add(procs); db.session.flush()                              # in the library, in no pack
    db.session.add(m.MpClientGroupMembers(rid=1, group_id='G1', cuuid='C1'))
    db.session.add(m.MpClientGroupMembers(rid=2, group_id='G2', cuuid='C2'))
    db.session.commit()
    assert 'procs' not in [q['name'] for q in svc.build_pack('C1')['queries']]
    db.session.add(m.InvGroupQuery(group_id='G1', query_id=procs.id)); db.session.commit()
    assert 'procs' in [q['name'] for q in svc.build_pack('C1')['queries']]          # group G1's client runs it
    assert 'procs' not in [q['name'] for q in svc.build_pack('C2')['queries']]      # another group's client does not
    # not served twice when a pack also holds it
    sec = m.InvQueryPack(name='sec', enabled=1); db.session.add(sec); db.session.flush()
    db.session.add_all([m.InvPackQuery(pack_id=sec.id, query_id=procs.id), m.InvPackAssignment(pack_id=sec.id, group_id='G1')])
    db.session.commit()
    assert [q['name'] for q in svc.build_pack('C1')['queries']].count('procs') == 1
    # a disabled query is not served even when assigned
    procs.enabled = 0; db.session.commit()
    assert 'procs' not in [q['name'] for q in svc.build_pack('C1')['queries']]


def test_group_assigned_query_keeps_its_rows_when_purging(app):
    svc.save_capabilities('C1', {'osquery_version': '5', 'tables': TABLES})
    stage(full())
    apps = db.session.execute(select(m.InvQuery).where(m.InvQuery.name == 'apps')).scalar_one()
    db.session.execute(m.InvPackQuery.__table__.delete())                          # out of every pack...
    db.session.add(m.InvGroupQuery(group_id='G1', query_id=apps.id)); db.session.commit()
    assert svc.purge_removed_queries() == 0 and current() == {'a', 'b'}            # ...but a group still has it
    db.session.execute(m.InvGroupQuery.__table__.delete()); db.session.commit()
    assert svc.purge_removed_queries() >= 3 and current() == set()                 # now nobody does


def test_retention(app):
    old = datetime.now() - timedelta(days=100)
    db.session.add(m.InvHistory(client_id='C1', query_name='apps', action='added', data={}, ts=old))
    db.session.add(m.InvStaging(client_id='C1', payload={}, received_at=old, processed=1))
    db.session.add(m.InvStaging(client_id='C1', payload={}, received_at=old, processed=0))
    db.session.commit()
    assert svc.purge_retention(90, 7) == (1, 1)


# ------------------------------------------------------------------ HTTP
@pytest.fixture
def client(app):
    from mpapi.inventory_5 import inventory_5
    app.register_blueprint(inventory_5, url_prefix='/api/v5')
    return app.test_client()


def test_http_flow(client, app):
    r = client.post('/api/v5/inventory/capabilities/C1', json={'client_id': 'C1', 'osquery_version': '5.1', 'tables': TABLES})
    assert r.status_code == 200
    r = client.get('/api/v5/inventory/pack/C1')
    body = r.get_json()['result']
    assert [q['name'] for q in body['queries']] == ['apps', 'os_version', 'system_info']
    etag = r.headers['ETag']
    assert etag == '"%s"' % body['pack_hash']
    assert client.get('/api/v5/inventory/pack/C1', headers={'If-None-Match': etag}).status_code == 304

    payload = json.dumps(full()).encode()
    r = client.post('/api/v5/inventory/results/C1', data=gzip.compress(payload), content_type='application/octet-stream')
    assert r.status_code == 202
    assert current() == {'a', 'b'}                 # applied by the Celery task, nothing left for the sweep
    assert svc.process_staging() == 0


@pytest.mark.parametrize('data,code', [(b'\x1f\x8bnot gzip', 400), (b'not json', 400), (b'[]', 400)])
def test_http_bad_bodies(client, data, code):
    assert client.post('/api/v5/inventory/results/C1', data=data).status_code == code


def test_http_limits_and_client_mismatch(client, app):
    app.config['INVENTORY_OSQ_MAX_BODY'] = 10
    assert client.post('/api/v5/inventory/results/C1', data=b'x' * 11).status_code == 413
    app.config['INVENTORY_OSQ_MAX_BODY'] = 5 * 1024 * 1024
    app.config['INVENTORY_OSQ_MAX_JSON'] = 100
    assert client.post('/api/v5/inventory/results/C1', data=gzip.compress(b' ' * 5000 + b'{}')).status_code == 413
    app.config['INVENTORY_OSQ_MAX_JSON'] = 64 * 1024 * 1024
    assert client.post('/api/v5/inventory/results/C1', json=full(cid='C2')).status_code == 400
    assert db.session.execute(select(m.InvStaging)).first() is None


def test_broker_down_leaves_result_for_sweep(client, app, monkeypatch):
    from mpapi import celery_app
    def boom(*a, **k):
        raise ConnectionError('broker down')
    monkeypatch.setattr(celery_app.apply_client, 'apply_async', boom)
    r = client.post('/api/v5/inventory/results/C1', json=full())
    assert r.status_code == 202 and current() == set()
    celery_app.sweep()
    assert current() == {'a', 'b'}


def test_nightly_task(app):
    from mpapi import celery_app
    assert celery_app.nightly() == (0, 0)
