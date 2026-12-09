"""Add the server settings table (Admin -> Settings).

Revision ID: 100020
Revises: 100019
"""
from alembic import op, context
import sqlalchemy as sa

revision = '100020'
down_revision = '100019'


def upgrade():
    if not context.is_offline_mode() and sa.inspect(op.get_bind()).has_table('mp_settings'):
        return
    op.create_table('mp_settings',
        sa.Column('rid', sa.BigInteger().with_variant(sa.Integer(), 'sqlite'), primary_key=True, autoincrement=True),
        sa.Column('name', sa.String(100), nullable=False),
        sa.Column('value', sa.String(1000), nullable=False, server_default=''),
        sa.Column('mdate', sa.DateTime(), nullable=True, server_default='1970-01-01 00:00:00'),
        sa.UniqueConstraint('name', name='uq_mp_settings_name'))


def downgrade():
    op.drop_table('mp_settings')
