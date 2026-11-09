"""Persist browser metadata provenance without changing public HTTP fields."""

import sqlalchemy as sa
from alembic import op

revision = "c28f961d4a10"
down_revision = "b6ac904fb173"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("articles", sa.Column("browser_metadata", sa.JSON(), nullable=True))


def downgrade():
    op.drop_column("articles", "browser_metadata")
