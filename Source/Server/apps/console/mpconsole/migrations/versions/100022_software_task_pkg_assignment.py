"""Add the software packages assigned to a software task.

A task can offer several packages (for example ARM and X86 builds of one app).
Existing tasks keep working through primary_suuid.

Revision ID: 100022
Revises: 100021
"""
from alembic import op, context
import sqlalchemy as sa

revision = '100022'
down_revision = '100021'


def _tables():
    if context.is_offline_mode():
        return set()
    return set(sa.inspect(op.get_bind()).get_table_names())


def upgrade():
    if 'mp_software_task_pkg_assignment' in _tables():
        return
    op.create_table('mp_software_task_pkg_assignment',
        sa.Column('rid', sa.BigInteger(), nullable=False, autoincrement=True),
        sa.Column('tuuid', sa.String(length=50), nullable=False),
        sa.Column('suuid', sa.String(length=50), nullable=False),
        sa.Column('sort_order', sa.Integer(), server_default='0', nullable=False),
        sa.PrimaryKeyConstraint('rid'))
    op.create_index(op.f('ix_mp_software_task_pkg_assignment_tuuid'),
                    'mp_software_task_pkg_assignment', ['tuuid'], unique=False)


def downgrade():
    op.drop_index(op.f('ix_mp_software_task_pkg_assignment_tuuid'),
                  table_name='mp_software_task_pkg_assignment')
    op.drop_table('mp_software_task_pkg_assignment')
