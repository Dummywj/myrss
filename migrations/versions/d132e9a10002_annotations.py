"""Owner-scoped article annotations."""
import sqlalchemy as sa
from alembic import op

revision = "d132e9a10002"
down_revision = "d132e9a10001"
branch_labels = None
depends_on = None


def upgrade():
    op.create_table(
        "annotations",
        sa.Column("id", sa.String(32), primary_key=True),
        sa.Column("owner_id", sa.String(32), sa.ForeignKey("users.id"), nullable=False),
        sa.Column("article_id", sa.String(32), sa.ForeignKey("articles.id", ondelete="CASCADE"), nullable=False),
        sa.Column("style", sa.String(16), nullable=False),
        sa.Column("note", sa.Text(), nullable=True),
        sa.Column("anchor", sa.JSON(), nullable=False),
        sa.Column("created_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("updated_at", sa.DateTime(timezone=True), nullable=False),
        sa.CheckConstraint("style IN ('underline', 'highlight')", name="annotations_style_valid"),
    )
    op.create_index("annotations_owner_created", "annotations", ["owner_id", "created_at"])
    op.create_index("annotations_owner_article", "annotations", ["owner_id", "article_id"])


def downgrade():
    op.drop_table("annotations")
