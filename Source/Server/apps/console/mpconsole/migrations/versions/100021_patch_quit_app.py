"""Add the quit application settings to custom patches.

Revision ID: 100021
Revises: 100020
"""
from alembic import op, context
import sqlalchemy as sa

revision = '100021'
down_revision = '100020'


def _columns():
    if context.is_offline_mode():
        return set()
    return {c['name'] for c in sa.inspect(op.get_bind()).get_columns('mp_patches')}


def upgrade():
    existing = _columns()
    if 'pkg_quit_app' not in existing:
        op.add_column('mp_patches', sa.Column('pkg_quit_app', sa.Integer(), nullable=False, server_default='0'))
    if 'pkg_quit_app_name' not in existing:
        op.add_column('mp_patches', sa.Column('pkg_quit_app_name', sa.String(255), nullable=True))


def downgrade():
    op.drop_column('mp_patches', 'pkg_quit_app_name')
    op.drop_column('mp_patches', 'pkg_quit_app')
