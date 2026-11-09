"""Record article page extraction failures without replacing the feed summary."""

import sqlalchemy as sa
from alembic import op

revision = "f1842a907cde"
down_revision = "e31d8a2b74c0"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("articles", sa.Column("fulltext_error", sa.JSON(), nullable=True))


def downgrade():
    op.drop_column("articles", "fulltext_error")
