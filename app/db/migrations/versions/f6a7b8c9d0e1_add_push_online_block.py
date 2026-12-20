"""add the online block options to push schedulers

`notification_schedulers` gains `include_online`, `include_online_keys` and
`online_interval`. Both flags default to off, so schedulers that already exist
keep sending exactly the payload they sent before.

Revision ID: f6a7b8c9d0e1
Revises: e5f6a7b8c9d0
Create Date: 2026-12-20 16:30:00.000000

"""
from alembic import op
import sqlalchemy as sa


# revision identifiers, used by Alembic.
revision = 'f6a7b8c9d0e1'
down_revision = 'e5f6a7b8c9d0'
branch_labels = None
depends_on = None


def _columns(inspector):
    if 'notification_schedulers' not in inspector.get_table_names():
        return None
    return {column['name'] for column in inspector.get_columns('notification_schedulers')}


def upgrade():
    existing = _columns(sa.inspect(op.get_bind()))
    if existing is None:
        return

    # sa.false() renders as `false` on Postgres and `0` on SQLite/MySQL; a bare
    # integer default is rejected by a Postgres boolean column
    if 'include_online' not in existing:
        op.add_column('notification_schedulers', sa.Column(
            'include_online', sa.Boolean(), server_default=sa.false(),
            nullable=False,
        ))
    if 'include_online_keys' not in existing:
        op.add_column('notification_schedulers', sa.Column(
            'include_online_keys', sa.Boolean(), server_default=sa.false(),
            nullable=False,
        ))
    if 'online_interval' not in existing:
        op.add_column('notification_schedulers', sa.Column(
            'online_interval', sa.Integer(), server_default=sa.text('600'),
            nullable=False,
        ))


def downgrade():
    existing = _columns(sa.inspect(op.get_bind()))
    if existing is None:
        return
    for column in ('online_interval', 'include_online_keys', 'include_online'):
        if column in existing:
            op.drop_column('notification_schedulers', column)
