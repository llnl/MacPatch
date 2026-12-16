"""Console osquery endpoints and migration 100019 on SQLite. Run: python -m pytest _tests/test_osquery.py"""
import importlib.util
import sys
import types
from datetime import datetime
from pathlib import Path

import pytest
from flask import Blueprint, Flask
from sqlalchemy import select

CONSOLE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(CONSOLE))
from mpconsole.config import Config
Config.LOCAL_AUTH_ALLOWED = True       # login_required reads this when the views are imported; machines differ
from mpconsole.app import db
from mpconsole import model as m


@pytest.fixture
def app():
    app = Flask(__name__, template_folder=str(CONSOLE / 'mpconsole/templates'),
                static_folder=str(CONSOLE / 'mpconsole/static'))
    app.config.update(SQLALCHEMY_DATABASE_URI='sqlite://', SECRET_KEY='x', TESTING=True)
    db.init_app(app)
    from flask_login import LoginManager
    LoginManager(app).user_loader(lambda uid: None)
    from flask import Blueprint
    main = Blueprint('main', 'main')                    # session_expired_response links to main.index
    main.add_url_rule('/', 'index', lambda: 'home')
    app.register_blueprint(main)
    # base.html links to every section of the console; give each endpoint it names a stand-in route
    import re
    names = set(re.findall(r"url_for\('([a-z_]+\.[A-Za-z_]+)'", (CONSOLE / 'mpconsole/templates/base.html').read_text()))
    by_bp = {}
    for n in names:
        bp, ep = n.split('.')
        if bp not in ('osquery', 'main'):
            by_bp.setdefault(bp, []).append(ep)
    for bp, eps in by_bp.items():
        b = Blueprint(bp, bp)
        for ep in eps:
            b.add_url_rule('/_%s/%s' % (bp, ep), ep, lambda: '')
        app.register_blueprint(b)
    from mpconsole.osquery import osquery
    app.register_blueprint(osquery, url_prefix='/osquery')
    app.jinja_env.globals['csrf_token'] = lambda: 'test-token'     # Flask-WTF provides it in the real app
    with app.app_context():
        for t in (m.InvQueryPack, m.InvQuery, m.InvPackQuery, m.InvPackAssignment, m.InvGroupQuery, m.InvClientCaps, m.InvState, m.InvCurrent,
                  m.InvHistory, m.MpClientGroups, m.MpClientGroupAdmins, m.MpClient, m.AdmUsersInfo):
            t.__table__.create(db.engine)
        db.session.add(m.InvQueryPack(id=1, name='default', enabled=1))
        db.session.add(m.MpClientGroups(rid=1, group_id='G1', group_name='One', group_owner='plain'))
        db.session.add(m.MpClientGroups(rid=2, group_id='G2', group_name='Two', group_owner='someone-else'))
        db.session.add(m.AdmUsersInfo(rid=1, user_id='root', user_type=0, enabled=1, admin=1))
        db.session.add(m.AdmUsersInfo(rid=2, user_id='plain', user_type=1, enabled=1, admin=0))
        db.session.commit()
        yield app


def login(c, user):
    with c.session_transaction() as s:
        s['user'] = user
        s['role'] = (1 if user == 'root' else 0, 0, 0, 0)


@pytest.fixture
def admin(app):
    c = app.test_client(); login(c, 'root'); return c


@pytest.fixture
def plain(app):
    c = app.test_client(); login(c, 'plain'); return c


def mkquery(c, **kw):
    body = {'name': 'apps', 'sql': 'SELECT name, bundle_identifier FROM apps;', 'interval': 3600, 'mode': 'diff'}
    body.update(kw)
    return c.post('/osquery/queries', json=body)


def test_requires_login(app):
    assert app.test_client().get('/osquery/packs').status_code in (401, 302, 403)


def test_non_admin_cannot_edit(plain):
    assert mkquery(plain).status_code == 403
    assert plain.post('/osquery/packs', json={'name': 'x'}).status_code == 403
    assert plain.get('/osquery/packs').status_code == 200


def test_query_crud_and_version_bump(admin):
    r = mkquery(admin)
    assert r.status_code == 201 and r.get_json()['version'] == 1
    qid = r.get_json()['id']
    assert admin.put('/osquery/queries/%d' % qid, json={'interval': 7200}).get_json()['version'] == 1
    assert admin.put('/osquery/queries/%d' % qid, json={'sql': 'SELECT name FROM apps'}).get_json()['version'] == 2
    q = admin.get('/osquery/packs').get_json()['queries'][0]
    assert q['sql'] == 'SELECT name FROM apps' and q['interval'] == 7200
    assert admin.put('/osquery/queries/%d' % qid, json={'ignore_columns': ['path']}).get_json()['version'] == 3
    assert admin.delete('/osquery/queries/%d' % qid).status_code == 200
    assert admin.get('/osquery/packs').get_json()['queries'] == []


def test_same_sql_does_not_bump(admin):
    qid = mkquery(admin).get_json()['id']
    v = admin.put('/osquery/queries/%d' % qid, json={'sql': 'SELECT name, bundle_identifier FROM apps'}).get_json()['version']
    assert v == 1


@pytest.mark.parametrize('kw', [
    {'sql': 'DROP TABLE apps'}, {'sql': 'SELECT * FROM process_events'}, {'sql': 'SELECT 1; SELECT 2'},
    {'interval': 5}, {'interval': True}, {'mode': 'x'}, {'name': 'bad name'}, {'max_rows': 0},
    {'ignore_columns': 'path'}])
def test_query_validation(admin, kw):
    assert mkquery(admin, **kw).status_code == 400


def test_duplicate_query_name(admin):
    assert mkquery(admin).status_code == 201
    assert mkquery(admin).status_code == 409                     # names are unique across the whole library
    other = mkquery(admin, name='other').get_json()['id']
    assert admin.put('/osquery/queries/%d' % other, json={'name': 'apps'}).status_code == 409


def test_pack_holds_library_queries(admin, plain):
    a = mkquery(admin).get_json()['id']
    b = mkquery(admin, name='os_version', sql='SELECT name FROM os_version').get_json()['id']
    pid = admin.post('/osquery/packs', json={'name': 'sec'}).get_json()['id']
    assert plain.put('/osquery/packs/%d/queries' % pid, json={'query_ids': [a]}).status_code == 403
    assert admin.put('/osquery/packs/%d/queries' % pid, json={'query_ids': [a, b, a]}).status_code == 200
    assert admin.put('/osquery/packs/1/queries', json={'query_ids': [a]}).status_code == 200      # one query, two packs
    got = admin.get('/osquery/packs').get_json()
    packs = {p['name']: p for p in got['data']}
    assert packs['sec']['query_ids'] == sorted([a, b]) and packs['default']['query_ids'] == [a]
    assert sorted(q['name'] for q in got['queries']) == ['apps', 'os_version']
    # bad input
    assert admin.put('/osquery/packs/%d/queries' % pid, json={'query_ids': [9999]}).status_code == 400
    assert admin.put('/osquery/packs/%d/queries' % pid, json={'query_ids': ['x']}).status_code == 400
    assert admin.put('/osquery/packs/%d/queries' % pid, json={'query_ids': True}).status_code == 400
    assert admin.put('/osquery/packs/9999/queries', json={'query_ids': []}).status_code == 404
    # deleting a pack keeps the queries; deleting a query removes it from every pack
    assert admin.delete('/osquery/packs/%d' % pid).status_code == 200
    assert {q['name'] for q in admin.get('/osquery/packs').get_json()['queries']} == {'apps', 'os_version'}
    assert admin.delete('/osquery/queries/%d' % a).status_code == 200
    assert admin.get('/osquery/packs').get_json()['data'][0]['query_ids'] == []
    assert db.session.execute(select(m.InvPackQuery)).first() is None


def test_editing_a_query_touches_its_packs(admin):
    qid = mkquery(admin).get_json()['id']
    admin.put('/osquery/packs/1/queries', json={'query_ids': [qid]})
    pack = db.session.get(m.InvQueryPack, 1)
    pack.updated_at = datetime(2000, 1, 1); db.session.commit()
    admin.put('/osquery/queries/%d' % qid, json={'interval': 7200})
    db.session.expire_all()
    assert db.session.get(m.InvQueryPack, 1).updated_at.year > 2000


def test_pack_crud_and_groups(admin):
    pid = admin.post('/osquery/packs', json={'name': 'sec'}).get_json()['id']
    assert admin.post('/osquery/packs', json={'name': 'sec'}).status_code == 409
    assert admin.put('/osquery/packs/%d/groups' % pid, json={'group_ids': ['G1']}).status_code == 200
    assert admin.put('/osquery/packs/%d/groups' % pid, json={'group_ids': ['nope']}).status_code == 400
    packs = {p['name']: p for p in admin.get('/osquery/packs').get_json()['data']}
    assert packs['sec']['group_ids'] == ['G1']
    assert admin.delete('/osquery/packs/1').status_code == 400          # default pack is protected
    assert admin.put('/osquery/packs/1', json={'name': 'other'}).status_code == 400
    assert admin.delete('/osquery/packs/%d' % pid).status_code == 200
    assert db.session.execute(select(m.InvPackAssignment)).first() is None


def seed_rows():
    now = datetime.now()
    for cid, host, ver in (('C1', 'mac1', '16.0'), ('C2', 'mac2', '15.0')):
        db.session.add(m.MpClient(rid=len(cid) + int(cid[1]), cuuid=cid, hostname=host))
        db.session.add(m.InvCurrent(client_id=cid, query_name='apps', row_hash=cid * 32, first_seen=now, last_seen=now,
                                    data={'name': 'Mail', 'bundle_identifier': 'com.apple.mail', 'bundle_short_version': ver}))
    db.session.add(m.InvHistory(client_id='C1', query_name='apps', action='added', data={'name': 'Mail'}, ts=now))
    db.session.commit()


def test_reports(plain):
    seed_rows()
    r = plain.get('/osquery/apps?name=mail').get_json()['data']
    assert [(x['hostname'], x['version']) for x in r] == [('mac1', '16.0'), ('mac2', '15.0')]
    assert len(plain.get('/osquery/apps?bundle_id=com.apple.mail').get_json()['data']) == 2
    assert plain.get('/osquery/apps').status_code == 400
    assert plain.get('/osquery/apps?name=%25').get_json()['data'] == []          # wildcard is escaped
    inv = plain.get('/osquery/client/C1').get_json()
    assert inv['queries']['apps'][0]['data']['bundle_short_version'] == '16.0'
    h = plain.get('/osquery/history?client_id=C1&query=apps').get_json()['data']
    assert len(h) == 1 and h[0]['action'] == 'added'


def test_search_and_pages(plain):
    seed_rows()
    db.session.add(m.InvCurrent(client_id='C1', query_name='os_version', row_hash='o' * 64, first_seen=datetime.now(),
                                last_seen=datetime.now(), data={'name': 'macOS', 'version': '27.3'}))
    db.session.commit()
    assert plain.get('/osquery/search/queries').get_json()['data'] == ['apps', 'os_version']

    r = plain.get('/osquery/search/data?query=apps').get_json()
    assert [x['_hostname'] for x in r['data']] == ['mac1', 'mac2'] and not r['truncated']
    assert set(r['columns']) == {'name', 'bundle_identifier', 'bundle_short_version'}
    assert [x['_hostname'] for x in plain.get('/osquery/search/data?query=apps&q=16.0').get_json()['data']] == ['mac1']   # any value
    assert [x['_hostname'] for x in plain.get('/osquery/search/data?query=apps&q=MAC2').get_json()['data']] == ['mac2']   # host name
    assert plain.get('/osquery/search/data?query=apps&q=%25').get_json()['data'] == []                                    # wildcard is escaped
    assert [x['_hostname'] for x in plain.get('/osquery/search/data?query=apps&cuuid=C2').get_json()['data']] == ['mac2']
    assert plain.get('/osquery/search/data').status_code == 400
    assert plain.get('/osquery/search/data?query=bad name').status_code == 400
    assert plain.get('/osquery/search/data?query=os_version').get_json()['data'][0]['version'] == '27.3'   # other queries work too

    cut = plain.get('/osquery/search/data?query=apps&limit=1').get_json()
    assert len(cut['data']) == 1 and cut['truncated'] and cut['limit'] == 1
    assert plain.get('/osquery/search/data?query=apps&limit=99999').get_json()['limit'] == 5000                # capped

    assert plain.get('/osquery/history?client_id=C1').get_json()['data'][0]['hostname'] == 'mac1'
    for url in ('/osquery/search', '/osquery/changes', '/osquery/host/C1', '/osquery/host/unknown'):
        assert plain.get(url).status_code == 200, url
    assert b'mac1' in plain.get('/osquery/host/C1').data
    assert plain.get('/osquery/host/' + 'x' * 65).status_code == 404


def test_migration_runs_and_seeds():
    """upgrade() of 100019 on an empty SQLite database, twice (second run is a no-op), then downgrade()."""
    from alembic.migration import MigrationContext
    from alembic.operations import Operations
    import sqlalchemy as sa
    spec = importlib.util.spec_from_file_location('mig', CONSOLE / 'mpconsole/migrations/versions/100019_osquery_inventory.py')
    mig = importlib.util.module_from_spec(spec); spec.loader.exec_module(mig)
    eng = sa.create_engine('sqlite://')
    with eng.begin() as conn:
        ctx = MigrationContext.configure(conn)
        mig.context = types.SimpleNamespace(is_offline_mode=lambda: False)   # alembic's env proxy needs a real run
        with Operations.context(ctx):
            mig.upgrade()
            mig.upgrade()
        assert [r[0] for r in conn.execute(sa.text('select name from inv_query order by name'))] == ['apps', 'os_version', 'system_info']
        assert conn.execute(sa.text("select count(*) from inv_query_pack where name='default'")).scalar() == 1
        held = [r[0] for r in conn.execute(sa.text(
            "select q.name from inv_pack_query l join inv_query q on q.id = l.query_id "
            "join inv_query_pack p on p.id = l.pack_id where p.name = 'default' order by q.name"))]
        assert held == ['apps', 'os_version', 'system_info']          # the default pack holds the seeded queries
        assert [r[0] for r in conn.execute(sa.text('select mode from inv_query where name = :n'), {'n': 'apps'})] == ['diff']
        with Operations.context(MigrationContext.configure(conn)):
            mig.downgrade()
        assert not sa.inspect(conn).has_table('inv_query') and not sa.inspect(conn).has_table('inv_pack_query')


def test_pages_render_and_nav_entry(admin, plain):
    for client, can_edit in ((admin, True), (plain, False)):
        for path in ('/osquery/queries', '/osquery/query-packs', '/osquery/'):
            r = client.get(path)
            assert r.status_code == 200, path
        html = client.get('/osquery/query-packs').get_data(as_text=True)
        assert ('id="addButton"' in html) is can_edit
        assert 'var canEdit = %s;' % ('true' if can_edit else 'false') in html


def test_groups_for_assignment_page_come_from_the_database(admin):
    html = admin.get('/osquery/query-packs').get_data(as_text=True)
    assert '"id": "G1"' in html and '"name": "One"' in html


def test_query_pages_are_full_pages(admin, plain):
    qid = mkquery(admin, ignore_columns=['path']).get_json()['id']
    # new: admin only, and there is no pack to choose
    assert plain.get('/osquery/queries/new').status_code == 403
    html = admin.get('/osquery/queries/new').get_data(as_text=True)
    assert 'id="querySave"' in html and 'id="qPack"' not in html and 'id="queryModal"' not in html
    # edit: filled in, version shown, says it is in no pack yet
    html = admin.get('/osquery/queries/%d/edit' % qid).get_data(as_text=True)
    assert 'value="apps"' in html and 'value="path"' in html and '(version 1)' in html
    assert 'in no pack' in html and 'id="querySave"' in html
    admin.put('/osquery/packs/1/queries', json={'query_ids': [qid]})
    assert 'In packs: default' in admin.get('/osquery/queries/%d/edit' % qid).get_data(as_text=True)
    # non-admin sees it read-only: no save button, inputs disabled
    html = plain.get('/osquery/queries/%d/edit' % qid).get_data(as_text=True)
    assert 'id="querySave"' not in html and 'id="qSql"' in html and 'disabled' in html and '>Back<' in html
    assert admin.get('/osquery/queries/9999/edit').status_code == 404


def test_query_edit_page_escapes_the_sql(admin):
    qid = mkquery(admin, name='x', sql="SELECT name FROM apps WHERE name = '</textarea><script>alert(1)</script>'").get_json()['id']
    html = admin.get('/osquery/queries/%d/edit' % qid).get_data(as_text=True)
    assert '</textarea><script>alert(1)' not in html and '&lt;/textarea&gt;' in html


def test_queries_list_page_has_no_modal(admin):
    html = admin.get('/osquery/queries').get_data(as_text=True)
    assert 'id="queryModal"' not in html and '/osquery/queries/new' in html and 'In no pack' in html


def test_open_dialog_css_only_targets_a_showing_dialog():
    """body.modal-open is set while ANY dialog is open. A rule on plain `.modal` there makes the hidden shared
    #modalDialog a full-screen layer over a page's own dialog, which then cannot be clicked."""
    css = (CONSOLE / 'mpconsole/static/css/mp.css').read_text()
    assert 'body.modal-open .modal.show {' in css
    assert 'body.modal-open .modal {' not in css and 'body.modal-open .modal .modal-dialog' not in css


# ------------------------------------------------------------------ migration 100019 on databases in odd states
def _mig():
    import sqlalchemy as sa
    from alembic.migration import MigrationContext
    from alembic.operations import Operations
    spec = importlib.util.spec_from_file_location('mig', CONSOLE / 'mpconsole/migrations/versions/100019_osquery_inventory.py')
    mig = importlib.util.module_from_spec(spec); spec.loader.exec_module(mig)
    mig.context = types.SimpleNamespace(is_offline_mode=lambda: False)

    def run(conn):
        with Operations.context(MigrationContext.configure(conn)):
            mig.upgrade()
    return sa, mig, run


def _library(sa, conn):
    return [tuple(r) for r in conn.execute(sa.text(
        'select p.name, q.name from inv_pack_query l join inv_query_pack p on p.id = l.pack_id '
        'join inv_query q on q.id = l.query_id order by 1, 2'))]


def test_migration_completes_a_half_present_schema():
    """Only some inv_* tables exist (an earlier version, or a manual cleanup): the missing ones are created."""
    sa, mig, run = _mig()
    with sa.create_engine('sqlite://').begin() as conn:
        conn.execute(sa.text('create table inv_query_pack (id integer primary key autoincrement, name varchar(64) not null unique, '
                             'enabled integer not null default 1, updated_at datetime not null default current_timestamp)'))
        run(conn)
        assert sorted(sa.inspect(conn).get_table_names()) == sorted(mig.ALL_TABLES)
        assert _library(sa, conn) == [('default', 'apps'), ('default', 'os_version'), ('default', 'system_info')]
        run(conn)                                                       # and again: nothing duplicated
        assert len(_library(sa, conn)) == 3


def test_migration_converts_the_first_layout_where_a_query_belonged_to_a_pack():
    sa, mig, run = _mig()
    with sa.create_engine('sqlite://').begin() as conn:
        for ddl in (
                'create table inv_query_pack (id integer primary key autoincrement, name varchar(64) not null unique, '
                'enabled integer not null default 1, updated_at datetime not null default current_timestamp)',
                'create table inv_query (id integer primary key autoincrement, pack_id integer not null, name varchar(64) not null, '
                '"sql" text not null, "interval" integer not null default 86400, mode varchar(16) not null default \'snapshot\', '
                'version integer not null default 1, ignore_columns json, max_rows integer not null default 5000, enabled integer not null default 1)',
                'create table inv_pack_assignment (pack_id integer not null, group_id varchar(64) not null, primary key (pack_id, group_id))'):
            conn.execute(sa.text(ddl))
        conn.execute(sa.text("insert into inv_query_pack (id, name) values (1, 'default'), (2, 'security')"))
        conn.execute(sa.text(
            'insert into inv_query (pack_id, name, "sql", "interval", mode, version, ignore_columns, max_rows) values '
            "(1, 'apps', 'SELECT name FROM apps', 86400, 'diff', 3, '[\"path\"]', 5000),"
            "(2, 'apps', 'SELECT name, path FROM apps', 3600, 'snapshot', 2, '[]', 100),"      # same name in another pack
            "(2, 'procs', 'SELECT name FROM processes', 600, 'snapshot', 1, '[]', 5000)"))
        conn.execute(sa.text("insert into inv_pack_assignment values (2, 'G1')"))
        run(conn)

        assert 'pack_id' not in {c['name'] for c in sa.inspect(conn).get_columns('inv_query')}
        assert [r[0] for r in conn.execute(sa.text('select name from inv_query order by id'))] == \
            ['apps', 'apps_security', 'procs', 'system_info', 'os_version']          # the repeat is renamed, defaults seeded
        lib = _library(sa, conn)
        assert ('security', 'apps_security') in lib and ('security', 'procs') in lib and ('default', 'apps') in lib
        ic = conn.execute(sa.select(sa.column('ignore_columns', sa.JSON())).select_from(sa.table('inv_query'))
                          .where(sa.text("name = 'apps'"))).scalar()
        assert ic == ['path']                                                          # a list, not a double-encoded string
        assert [tuple(r) for r in conn.execute(sa.text("select version, mode from inv_query where name = 'apps'"))] == [(3, 'diff')]
        assert [tuple(r) for r in conn.execute(sa.text('select * from inv_pack_assignment'))] == [(2, 'G1')]
        before = _library(sa, conn)
        run(conn)
        assert _library(sa, conn) == before


# ------------------------------------------------------------------ packs chosen on a client group
def _pack(admin, name='sec'):
    return admin.post('/osquery/packs', json={'name': name}).get_json()['id']


def test_group_packs_list_shows_default_as_always_on(admin, plain):
    pid = _pack(admin)
    admin.put('/osquery/packs/%d/groups' % pid, json={'group_ids': ['G1']})
    r = plain.get('/osquery/group/G1/packs').get_json()                     # plain owns G1
    by = {p['name']: p for p in r['packs']}
    assert r['can_edit'] is True and r['group']['group_name'] == 'One'
    assert by['default']['default'] and by['default']['assigned']
    assert by['sec']['assigned'] and not by['sec']['default']
    other = plain.get('/osquery/group/G2/packs').get_json()                 # plain does not own G2
    assert other['can_edit'] is False and not {p['name']: p for p in other['packs']}['sec']['assigned']
    assert plain.get('/osquery/group/nope/packs').status_code == 404


def test_group_owner_can_set_their_groups_packs_but_not_others(admin, plain):
    a, b = _pack(admin, 'a'), _pack(admin, 'b')
    # owner of G1, not an admin
    assert plain.put('/osquery/group/G1/packs', json={'pack_ids': [a, b]}).status_code == 200
    assert {x.pack_id for x in m.InvPackAssignment.query.filter_by(group_id='G1')} == {a, b}
    # replaces, does not add
    assert plain.put('/osquery/group/G1/packs', json={'pack_ids': [b]}).status_code == 200
    assert {x.pack_id for x in m.InvPackAssignment.query.filter_by(group_id='G1')} == {b}
    # not theirs
    r = plain.put('/osquery/group/G2/packs', json={'pack_ids': [a]})
    assert r.status_code == 403 and 'rights' in r.get_json()['errormsg']
    assert m.InvPackAssignment.query.filter_by(group_id='G2').count() == 0
    # an admin can set any group
    assert admin.put('/osquery/group/G2/packs', json={'pack_ids': [a]}).status_code == 200
    # a group admin (not owner) can too
    db.session.add(m.MpClientGroupAdmins(rid=1, group_id='G2', group_admin='plain')); db.session.commit()
    assert plain.put('/osquery/group/G2/packs', json={'pack_ids': [b]}).status_code == 200


def test_default_pack_is_never_stored_and_input_is_checked(admin):
    a = _pack(admin)
    assert admin.put('/osquery/group/G1/packs', json={'pack_ids': [1, a]}).status_code == 200       # 1 is the default pack
    assert {x.pack_id for x in m.InvPackAssignment.query.filter_by(group_id='G1')} == {a}
    for bad in ({'pack_ids': [9999]}, {'pack_ids': ['x']}, {'pack_ids': True}, {'pack_ids': [0]}, {}):
        assert admin.put('/osquery/group/G1/packs', json=bad).status_code == 400, bad
    assert admin.put('/osquery/group/nope/packs', json={'pack_ids': []}).status_code == 404
    assert m.InvPackAssignment.query.filter_by(group_id='G1').count() == 1                          # failed calls changed nothing
    assert admin.put('/osquery/group/G1/packs', json={'pack_ids': []}).status_code == 200            # can clear them
    assert m.InvPackAssignment.query.filter_by(group_id='G1').count() == 0


def test_group_packs_need_login(app):
    assert app.test_client().get('/osquery/group/G1/packs').status_code in (401, 302, 403)


def test_group_gets_single_queries_as_well_as_packs(admin, plain):
    a = mkquery(admin).get_json()['id']
    b = mkquery(admin, name='procs', sql='SELECT name FROM processes').get_json()['id']
    admin.put('/osquery/packs/1/queries', json={'query_ids': [a]})                    # apps is in the default pack
    # the owner of G1 (not an admin) picks a single query for their group
    assert plain.put('/osquery/group/G1/packs', json={'query_ids': [a, b]}).status_code == 200
    r = plain.get('/osquery/group/G1/packs').get_json()
    qs = {q['name']: q for q in r['queries']}
    assert qs['procs']['assigned'] and qs['apps']['assigned'] and qs['apps']['in_default'] and not qs['procs']['in_default']
    assert qs['procs']['in_packs'] == [] and qs['apps']['in_packs'] == ['default']
    # packs and queries are saved separately: leaving one out leaves it alone
    pid = _pack(admin)
    assert plain.put('/osquery/group/G1/packs', json={'pack_ids': [pid]}).status_code == 200
    r = plain.get('/osquery/group/G1/packs').get_json()
    assert {q['name'] for q in r['queries'] if q['assigned']} == {'apps', 'procs'}      # queries untouched
    assert [p['name'] for p in r['packs'] if p['assigned'] and not p['default']] == ['sec']
    assert plain.put('/osquery/group/G1/packs', json={'query_ids': []}).status_code == 200
    r = plain.get('/osquery/group/G1/packs').get_json()
    assert not any(q['assigned'] for q in r['queries']) and [p['name'] for p in r['packs'] if p['assigned'] and not p['default']] == ['sec']
    # not their group
    assert plain.put('/osquery/group/G2/packs', json={'query_ids': [a]}).status_code == 403
    assert m.InvGroupQuery.query.filter_by(group_id='G2').count() == 0
    # input checks
    for bad in ({'query_ids': [9999]}, {'query_ids': ['x']}, {'query_ids': True}, {'query_ids': [0]}):
        assert admin.put('/osquery/group/G1/packs', json=bad).status_code == 400, bad


def test_deleting_a_query_removes_it_from_groups(admin):
    a = mkquery(admin).get_json()['id']
    admin.put('/osquery/group/G1/packs', json={'query_ids': [a]})
    assert m.InvGroupQuery.query.filter_by(group_id='G1').count() == 1
    assert admin.delete('/osquery/queries/%d' % a).status_code == 200
    assert m.InvGroupQuery.query.filter_by(group_id='G1').count() == 0


def test_page_ids_do_not_collide_with_the_sidebar():
    """Bootstrap finds a tab pane with document.querySelector('#id'), which returns the FIRST element with that id.
    A pane that reuses a sidebar id (base.html has ids like 'inventory', 'reports') silently never opens."""
    import re
    base = (CONSOLE / 'mpconsole/templates/base.html').read_text()
    base_ids = set(re.findall(r'\bid="([A-Za-z][\w-]*)"', base))
    for name in ('clients/client_group.html', 'osquery/packs.html', 'osquery/queries.html', 'osquery/query_edit.html'):
        page = (CONSOLE / 'mpconsole/templates' / name).read_text()
        ids = re.findall(r'\bid="([A-Za-z][\w-]*)"', page)
        clash = sorted(set(ids) & base_ids)
        assert not clash, '%s reuses ids from base.html: %s' % (name, clash)
        dup = sorted({i for i in ids if ids.count(i) > 1})
        assert not dup or name == 'clients/client_group.html', '%s repeats ids: %s' % (name, dup)


def test_client_group_page_has_the_inventory_tab_between_software_and_users():
    html = (CONSOLE / 'mpconsole/templates/clients/client_group.html').read_text()
    order = [html.index(x) for x in ('href="#reqSoftware"', 'href="#groupInventory"', 'href="#users"')]
    assert order == sorted(order)
    assert 'id="groupInventory"' in html and 'selectedTab == 6' in html


# ------------------------------------------------------------------ visual query builder
def test_new_query_page_offers_the_visual_builder_but_editing_does_not(admin, plain):
    html = admin.get('/osquery/queries/new').get_data(as_text=True)
    assert 'id="modeVisual"' in html and 'id="vqb"' in html and 'osquery-sql.js' in html and 'osquery-builder.js' in html
    assert 'osquery-catalog.json' in html and 'query-builder.standalone.js' in html
    qid = mkquery(admin).get_json()['id']
    edit = admin.get('/osquery/queries/%d/edit' % qid).get_data(as_text=True)
    assert 'id="vqb"' not in edit and 'osquery-builder.js' not in edit        # hand written SQL cannot be turned back into rules
    assert 'id="vqb"' not in plain.get('/osquery/queries/%d/edit' % qid).get_data(as_text=True)


def test_catalog_is_valid_and_matches_what_the_server_accepts():
    import json
    cat = json.loads((CONSOLE / 'mpconsole/static/static_components/macpatch/osquery-catalog.json').read_text())
    tables = cat['tables']
    assert cat['platform'] == 'darwin' and len(tables) > 100
    assert not [t for t in tables if t.endswith('_events')]                      # the server rejects event tables
    for name in ('apps', 'os_version', 'system_info', 'processes', 'file', 'launchd'):
        assert name in tables and tables[name]['columns'], name
    for name, t in tables.items():
        names = [c['name'] for c in t['columns']]
        assert names and len(names) == len(set(names)), name                    # no empty or repeated columns
        assert all(c['type'] in ('text', 'integer', 'double') for c in t['columns']), name
    # every table the seeded default queries read is in the catalogue, with the columns they select
    from mpconsole import osq_core
    mig = (CONSOLE / 'mpconsole/migrations/versions/100019_osquery_inventory.py').read_text()
    for table in ('system_info', 'os_version', 'apps'):
        assert table in tables
    assert {'name', 'bundle_identifier', 'bundle_short_version', 'path'} <= {c['name'] for c in tables['apps']['columns']}
    # and the SQL the builder writes for a table is accepted by the server's validator
    for name in tables:
        sql, found = osq_core.validate_sql('SELECT * FROM %s;' % name)
        assert found == [name], name


def test_catalog_generator_reads_the_platform_list_not_folder_names(tmp_path):
    import subprocess, sys, json
    specs = tmp_path / 'specs'; (specs / 'darwin').mkdir(parents=True); (specs / 'linux').mkdir()
    (specs / 'CMakeLists.txt').write_text('''
set(platform_independent_spec_files
    time.table
  )
  set(platform_dependent_spec_files
    "darwin/mac_only.table:macos"
    "linux/lin_only.table:linux"
    "darwin/mac_events.table:macos"
  )
''')
    (specs / 'time.table').write_text('table_name("time")\ndescription("t")\nschema([Column("hour", INTEGER, "h")])\n')
    (specs / 'darwin' / 'mac_only.table').write_text('table_name("mac_only")\ndescription("m")\nschema([Column("a", TEXT, "x", required=True)])\nextended_schema(LINUX, [Column("nope", TEXT, "x")])\nextended_schema(DARWIN, [Column("extra", BIGINT, "x")])\n')
    (specs / 'linux' / 'lin_only.table').write_text('table_name("lin_only")\ndescription("l")\nschema([Column("a", TEXT, "x")])\n')
    (specs / 'darwin' / 'mac_events.table').write_text('table_name("mac_events")\ndescription("e")\nschema([Column("a", TEXT, "x")])\nattributes(event_subscriber=True)\n')
    out = subprocess.run([sys.executable, str(CONSOLE / 'tools/gen_osquery_catalog.py'), str(specs)], capture_output=True, text=True, check=True).stdout
    tables = json.loads(out)['tables']
    assert sorted(tables) == ['mac_only', 'time']                                 # no linux table, no event table
    assert [c['name'] for c in tables['mac_only']['columns']] == ['a', 'extra']  # macOS extras kept, linux extras dropped
    assert tables['mac_only']['columns'][0]['required'] is True and tables['mac_only']['columns'][1]['type'] == 'integer'


def test_javascript_sql_generator_tests_pass():
    """The generator writes the SQL agents run: its own tests (node --test) are part of this suite."""
    import shutil, subprocess
    node = shutil.which('node')
    if not node:
        pytest.skip('node is not installed')
    r = subprocess.run([node, '--test', str(CONSOLE / '_tests/osquery_sql.test.js')], capture_output=True, text=True)
    assert r.returncode == 0, r.stdout[-1500:] + r.stderr[-500:]


def test_generated_sql_is_accepted_by_the_server_and_hostile_values_stay_data():
    """Run the JS generator over every operator with hostile values; each query must pass the server's validator
    and run on a real SQL engine without changing the table (a value never becomes SQL)."""
    import json, shutil, sqlite3, subprocess
    node = shutil.which('node')
    if not node:
        pytest.skip('node is not installed')
    js = r"""
const S = require(process.argv[1]);
const hostile = ["x'; DROP TABLE apps; --", "' OR '1'='1", "''", "a\\", "50%_off", '"; DELETE FROM apps; --', "/*", "*/ OR 1=1 /*", "é☕", "a'b'c", ";", "-- c", "x' UNION SELECT * FROM apps --"];
const types = { name: 'text', pid: 'integer', cpu: 'double' };
const many = { between: 2, not_between: 2, in: 3, not_in: 3 }, none = ['is_empty', 'is_not_empty', 'is_null', 'is_not_null'];
const out = [];
S.OPERATORS.forEach((op) => hostile.forEach((h) => ['name', 'pid'].forEach((f) => {
  const v = none.includes(op) ? null : many[op] ? Array(many[op]).fill(h) : h;
  out.push(S.build({ table: 'apps', where: { condition: 'AND', rules: [{ field: f, operator: op, value: v }] }, columnTypes: types }));
})));
console.log(JSON.stringify(out));
"""
    r = subprocess.run([node, '-e', js, str(CONSOLE / 'mpconsole/static/static_components/macpatch/osquery-sql.js')],
                       capture_output=True, text=True, check=True)
    queries = json.loads(r.stdout)
    from mpconsole import osq_core
    assert len(queries) > 400
    for sql in queries:
        assert osq_core.validate_sql(sql)[1] == ['apps'], sql
        db = sqlite3.connect(':memory:')
        db.execute('create table apps (name text, pid integer, cpu double)')
        db.executemany('insert into apps values (?, ?, ?)', [('Mail', 1, .1), ('Safari', 2, .2), ("x'; DROP TABLE apps; --", 3, .3)])
        db.execute(sql.rstrip(';')).fetchall()                                   # a syntax error would mean a value escaped its quotes
        assert db.execute('select count(*) from apps').fetchone()[0] == 3, sql


def test_the_sql_editing_path_is_unchanged_when_not_creating(admin):
    qid = mkquery(admin).get_json()['id']
    html = admin.get('/osquery/queries/%d/edit' % qid).get_data(as_text=True)
    assert 'id="qSql"' in html and 'id="querySave"' in html
    assert 'query-builder' not in html and 'osquery-catalog' not in html          # nothing of the builder is loaded
