"""Add Chinese list summary cache."""

import sqlalchemy as sa
from alembic import op

revision = "ca72b6d3e901"
down_revision = "b7d41c9e5a02"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("articles", sa.Column("summary_zh", sa.Text(), nullable=True))


def downgrade():
    op.drop_column("articles", "summary_zh")
