"""Store optional Haiku article summaries without backfilling."""
import sqlalchemy as sa
from alembic import op

revision = "d132e9a10001"
down_revision = "ca72b6d3e901"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("articles", sa.Column("ai_summary_html", sa.Text(), nullable=True))


def downgrade():
    op.drop_column("articles", "ai_summary_html")
