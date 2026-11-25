"""Add the osquery inventory tables and the default query pack.

Revision ID: 100019
Revises: 100018
"""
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


def upgrade():
    if not context.is_offline_mode() and sa.inspect(op.get_bind()).has_table('inv_query_pack'):
        return
    op.create_table('inv_query_pack',
        sa.Column('id', sa.Integer(), primary_key=True, autoincrement=True),
        sa.Column('name', sa.String(64), nullable=False, unique=True),
        sa.Column('enabled', sa.Integer(), nullable=False, server_default='1'),
        sa.Column('updated_at', sa.DateTime(), nullable=False, server_default=sa.func.now()))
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
    op.create_table('inv_pack_query',
        sa.Column('pack_id', sa.Integer(), sa.ForeignKey('inv_query_pack.id', ondelete='CASCADE'), primary_key=True),
        sa.Column('query_id', sa.Integer(), sa.ForeignKey('inv_query.id', ondelete='CASCADE'), primary_key=True))
    op.create_table('inv_pack_assignment',
        sa.Column('pack_id', sa.Integer(), sa.ForeignKey('inv_query_pack.id', ondelete='CASCADE'), primary_key=True),
        sa.Column('group_id', sa.String(64), primary_key=True))
    op.create_table('inv_client_caps',
        sa.Column('client_id', sa.String(64), primary_key=True),
        sa.Column('osquery_version', sa.String(32), nullable=False),
        sa.Column('tables', sa.JSON(), nullable=False),
        sa.Column('updated_at', sa.DateTime(), nullable=False))
    op.create_table('inv_state',
        sa.Column('client_id', sa.String(64), primary_key=True),
        sa.Column('query_name', sa.String(64), primary_key=True),
        sa.Column('query_version', sa.Integer(), nullable=False),
        sa.Column('result_hash', sa.String(64), nullable=False),
        sa.Column('needs_resync', sa.Integer(), nullable=False, server_default='0'),
        sa.Column('updated_at', sa.DateTime(), nullable=False))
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
    op.create_table('inv_history',
        sa.Column('id', BIG, primary_key=True, autoincrement=True),
        sa.Column('client_id', sa.String(64), nullable=False),
        sa.Column('query_name', sa.String(64), nullable=False),
        sa.Column('action', sa.String(8), nullable=False),
        sa.Column('data', sa.JSON(), nullable=False),
        sa.Column('ts', sa.DateTime(), nullable=False))
    op.create_index('ix_inv_history_client_query_ts', 'inv_history', ['client_id', 'query_name', 'ts'])
    op.create_index('ix_inv_history_ts', 'inv_history', ['ts'])
    op.create_table('inv_staging',
        sa.Column('id', BIG, primary_key=True, autoincrement=True),
        sa.Column('client_id', sa.String(64), nullable=False),
        sa.Column('payload', sa.JSON(), nullable=False),
        sa.Column('received_at', sa.DateTime(), nullable=False),
        sa.Column('processed', sa.Integer(), nullable=False, server_default='0'),
        sa.Column('error', sa.Text(), nullable=True))
    op.create_index('ix_inv_staging_processed_id', 'inv_staging', ['processed', 'id'])

    if context.is_offline_mode():
        return
    bind = op.get_bind()
    pack = sa.table('inv_query_pack', sa.column('id'), sa.column('name'), sa.column('enabled'), sa.column('updated_at'))
    query = sa.table('inv_query', sa.column('id'), sa.column('name'), sa.column('sql'), sa.column('interval'),
                     sa.column('mode'), sa.column('version'), sa.column('ignore_columns', sa.JSON()),
                     sa.column('max_rows'), sa.column('enabled'))
    link = sa.table('inv_pack_query', sa.column('pack_id'), sa.column('query_id'))
    bind.execute(pack.insert().values(name='default', enabled=1, updated_at=datetime.now()))
    pack_id = bind.execute(sa.select(pack.c.id).where(pack.c.name == 'default')).scalar_one()
    for name, sql, mode in DEFAULT_QUERIES:
        bind.execute(query.insert().values(name=name, sql=sql, interval=86400, mode=mode, version=1,
                                           ignore_columns=[], max_rows=5000, enabled=1))
        query_id = bind.execute(sa.select(query.c.id).where(query.c.name == name)).scalar_one()
        bind.execute(link.insert().values(pack_id=pack_id, query_id=query_id))


def downgrade():
    for t in ('inv_staging', 'inv_history', 'inv_current', 'inv_state', 'inv_client_caps', 'inv_pack_assignment',
              'inv_pack_query', 'inv_query', 'inv_query_pack'):
        op.drop_table(t)
