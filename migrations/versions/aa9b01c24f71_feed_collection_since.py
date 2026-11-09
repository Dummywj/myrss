"""Persist an optional publication boundary for collection."""

import sqlalchemy as sa
from alembic import op

revision = "aa9b01c24f71"
down_revision = "f826a15c903d"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("feeds", sa.Column("collect_since", sa.DateTime(timezone=True), nullable=True))


def downgrade():
    op.drop_column("feeds", "collect_since")
