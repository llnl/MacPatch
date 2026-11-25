"""Add the osquery inventory tables and the default query pack.

Revision ID: 100019
Revises: 100018

Creates whatever is missing, table by table, so it also works on a database that has only some of the tables
(an earlier version of this migration, or a manual cleanup). A database from the first version, where a query
belonged to one pack (inv_query.pack_id), is converted: the queries become the shared library and each one is
linked to the pack it was in. Existing rows in every other table are kept.
"""
import json
from datetime import datetime

from alembic import op, context
import sqlalchemy as sa

revision = '100019'
down_revision = '100018'

BIG = sa.BigInteger().with_variant(sa.Integer(), 'sqlite')

DEFAULT_QUERIES = [
    ('system_info', 'SELECT hostname, computer_name, hardware_model, hardware_serial, cpu_brand, physical_memory FROM system_info;', 'snapshot'),
    ('os_version', 'SELECT name, version, major, minor, patch, build, platform FROM os_version;', 'snapshot'),
    ('apps', 'SELECT name, bundle_identifier, bundle_short_version, path FROM apps;', 'diff'),
]

ALL_TABLES = ('inv_query_pack', 'inv_query', 'inv_pack_query', 'inv_pack_assignment', 'inv_group_query', 'inv_client_caps',
              'inv_state', 'inv_current', 'inv_history', 'inv_staging')


def _tables():
    return set() if context.is_offline_mode() else set(sa.inspect(op.get_bind()).get_table_names())


def _columns(table):
    return {c['name'] for c in sa.inspect(op.get_bind()).get_columns(table)}


def _create_query_pack():
    op.create_table('inv_query_pack',
        sa.Column('id', sa.Integer(), primary_key=True, autoincrement=True),
        sa.Column('name', sa.String(64), nullable=False, unique=True),
        sa.Column('enabled', sa.Integer(), nullable=False, server_default='1'),
        sa.Column('updated_at', sa.DateTime(), nullable=False, server_default=sa.func.now()))


def _create_query():
    op.create_table('inv_query',
        sa.Column('id', sa.Integer(), primary_key=True, autoincrement=True),
        sa.Column('name', sa.String(64), nullable=False, unique=True),
        sa.Column('sql', sa.Text(), nullable=False),
        sa.Column('interval', sa.Integer(), nullable=False, server_default='86400'),
        sa.Column('mode', sa.String(16), nullable=False, server_default='snapshot'),
        sa.Column('version', sa.Integer(), nullable=False, server_default='1'),
        sa.Column('ignore_columns', sa.JSON(), nullable=True),
        sa.Column('max_rows', sa.Integer(), nullable=False, server_default='5000'),
        sa.Column('enabled', sa.Integer(), nullable=False, server_default='1'))


def _create_pack_query():
    op.create_table('inv_pack_query',
        sa.Column('pack_id', sa.Integer(), sa.ForeignKey('inv_query_pack.id', ondelete='CASCADE'), primary_key=True),
        sa.Column('query_id', sa.Integer(), sa.ForeignKey('inv_query.id', ondelete='CASCADE'), primary_key=True))


def _create_pack_assignment():
    op.create_table('inv_pack_assignment',
        sa.Column('pack_id', sa.Integer(), sa.ForeignKey('inv_query_pack.id', ondelete='CASCADE'), primary_key=True),
        sa.Column('group_id', sa.String(64), primary_key=True))


def _create_group_query():
    op.create_table('inv_group_query',
        sa.Column('group_id', sa.String(64), primary_key=True),
        sa.Column('query_id', sa.Integer(), sa.ForeignKey('inv_query.id', ondelete='CASCADE'), primary_key=True))


def _create_client_caps():
    op.create_table('inv_client_caps',
        sa.Column('client_id', sa.String(64), primary_key=True),
        sa.Column('osquery_version', sa.String(32), nullable=False),
        sa.Column('tables', sa.JSON(), nullable=False),
        sa.Column('updated_at', sa.DateTime(), nullable=False))


def _create_state():
    op.create_table('inv_state',
        sa.Column('client_id', sa.String(64), primary_key=True),
        sa.Column('query_name', sa.String(64), primary_key=True),
        sa.Column('query_version', sa.Integer(), nullable=False),
        sa.Column('result_hash', sa.String(64), nullable=False),
        sa.Column('needs_resync', sa.Integer(), nullable=False, server_default='0'),
        sa.Column('updated_at', sa.DateTime(), nullable=False))


def _create_current():
    op.create_table('inv_current',
        sa.Column('client_id', sa.String(64), primary_key=True),
        sa.Column('query_name', sa.String(64), primary_key=True),
        sa.Column('row_hash', sa.String(64), primary_key=True),
        sa.Column('data', sa.JSON(), nullable=False),
        sa.Column('first_seen', sa.DateTime(), nullable=False),
        sa.Column('last_seen', sa.DateTime(), nullable=False),
        sa.Column('bundle_id', sa.String(255), sa.Computed("data->>'$.bundle_identifier'", persisted=True)))
    op.create_index('ix_inv_current_query', 'inv_current', ['query_name'])
    op.create_index('ix_inv_current_query_bundle', 'inv_current', ['query_name', 'bundle_id'])


def _create_history():
    op.create_table('inv_history',
        sa.Column('id', BIG, primary_key=True, autoincrement=True),
        sa.Column('client_id', sa.String(64), nullable=False),
        sa.Column('query_name', sa.String(64), nullable=False),
        sa.Column('action', sa.String(8), nullable=False),
        sa.Column('data', sa.JSON(), nullable=False),
        sa.Column('ts', sa.DateTime(), nullable=False))
    op.create_index('ix_inv_history_client_query_ts', 'inv_history', ['client_id', 'query_name', 'ts'])
    op.create_index('ix_inv_history_ts', 'inv_history', ['ts'])


def _create_staging():
    op.create_table('inv_staging',
        sa.Column('id', BIG, primary_key=True, autoincrement=True),
        sa.Column('client_id', sa.String(64), nullable=False),
        sa.Column('payload', sa.JSON(), nullable=False),
        sa.Column('received_at', sa.DateTime(), nullable=False),
        sa.Column('processed', sa.Integer(), nullable=False, server_default='0'),
        sa.Column('error', sa.Text(), nullable=True))
    op.create_index('ix_inv_staging_processed_id', 'inv_staging', ['processed', 'id'])


CREATORS = {
    'inv_query_pack': _create_query_pack, 'inv_query': _create_query, 'inv_pack_query': _create_pack_query,
    'inv_pack_assignment': _create_pack_assignment, 'inv_group_query': _create_group_query, 'inv_client_caps': _create_client_caps, 'inv_state': _create_state,
    'inv_current': _create_current, 'inv_history': _create_history, 'inv_staging': _create_staging,
}


def _json(value):
    """A JSON column read with raw SQL comes back as text; the typed insert would encode it a second time."""
    if isinstance(value, (str, bytes)):
        try:
            return json.loads(value)
        except ValueError:
            return None
    return value


def _convert_old_queries():
    """First version: inv_query(pack_id, name, ...), unique per pack. Make it the shared library: one row per query,
    unique names (a repeat gets its pack name as a suffix), and a link row per query to the pack it was in."""
    bind = op.get_bind()
    q = bind.dialect.identifier_preparer.quote
    cols = _columns('inv_query')
    old = bind.execute(sa.text('select * from inv_query order by id')).mappings().all()
    packs = {r[0]: r[1] for r in bind.execute(sa.text('select id, name from inv_query_pack'))}
    op.drop_table('inv_query')
    _create_query()
    if 'inv_pack_query' not in _tables():
        _create_pack_query()

    table = sa.table('inv_query', *[sa.column(c) for c in ('id', 'name', 'sql', 'interval', 'mode', 'version', 'max_rows', 'enabled')],
                     sa.column('ignore_columns', sa.JSON()))
    used, links = set(), []
    for r in old:
        name = r['name']
        if name in used:
            name = ('%s_%s' % (r['name'], packs.get(r['pack_id'], r['pack_id'])))[:64]
        used.add(name)
        bind.execute(table.insert().values(
            id=r['id'], name=name, sql=r['sql'], interval=r['interval'], mode=r['mode'], version=r['version'],
            ignore_columns=_json(r['ignore_columns']) if 'ignore_columns' in cols else None,
            max_rows=r['max_rows'], enabled=r['enabled']))
        links.append({'pack_id': r['pack_id'], 'query_id': r['id']})
    if links:
        bind.execute(sa.table('inv_pack_query', sa.column('pack_id'), sa.column('query_id')).insert(), links)


def _seed():
    """The default pack and its three queries, only where they are missing."""
    bind = op.get_bind()
    pack = sa.table('inv_query_pack', sa.column('id'), sa.column('name'), sa.column('enabled'), sa.column('updated_at'))
    query = sa.table('inv_query', sa.column('id'), sa.column('name'), sa.column('sql'), sa.column('interval'),
                     sa.column('mode'), sa.column('version'), sa.column('ignore_columns', sa.JSON()),
                     sa.column('max_rows'), sa.column('enabled'))
    link = sa.table('inv_pack_query', sa.column('pack_id'), sa.column('query_id'))
    if bind.execute(sa.select(pack.c.id).where(pack.c.name == 'default')).first() is None:
        bind.execute(pack.insert().values(name='default', enabled=1, updated_at=datetime.now()))
    pack_id = bind.execute(sa.select(pack.c.id).where(pack.c.name == 'default')).scalar_one()
    for name, sql, mode in DEFAULT_QUERIES:
        if bind.execute(sa.select(query.c.id).where(query.c.name == name)).first() is None:
            bind.execute(query.insert().values(name=name, sql=sql, interval=86400, mode=mode, version=1,
                                               ignore_columns=[], max_rows=5000, enabled=1))
        query_id = bind.execute(sa.select(query.c.id).where(query.c.name == name)).scalar_one()
        if bind.execute(sa.select(link.c.pack_id).where(link.c.pack_id == pack_id, link.c.query_id == query_id)).first() is None:
            bind.execute(link.insert().values(pack_id=pack_id, query_id=query_id))


def upgrade():
    if context.is_offline_mode():
        for t in ALL_TABLES:
            CREATORS[t]()
        return
    have = _tables()
    if 'inv_query' in have and 'pack_id' in _columns('inv_query'):
        _convert_old_queries()
        have = _tables()
    for t in ALL_TABLES:                      # parents first: the order of ALL_TABLES
        if t not in have:
            CREATORS[t]()
    _seed()


def downgrade():
    for t in reversed(ALL_TABLES):
        op.drop_table(t)
