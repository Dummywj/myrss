"""Durable resident chat sessions, messages and a separate daily cost fuse."""
import sqlalchemy as sa
from alembic import op

revision = "d132e9a10003"
down_revision = "d132e9a10002"
branch_labels = None
depends_on = None


def upgrade():
    op.create_table("chat_conversations",
        sa.Column("id", sa.String(32), primary_key=True),
        sa.Column("owner_id", sa.String(32), sa.ForeignKey("users.id"), nullable=False),
        sa.Column("article_id", sa.String(32), sa.ForeignKey("articles.id", ondelete="CASCADE"), nullable=False),
        sa.Column("session_id", sa.String(36)),
        sa.UniqueConstraint("owner_id", "article_id"))
    op.create_table("chat_messages",
        sa.Column("id", sa.String(32), primary_key=True),
        sa.Column("conversation_id", sa.String(32), sa.ForeignKey("chat_conversations.id", ondelete="CASCADE"), nullable=False),
        sa.Column("role", sa.String(16), nullable=False),
        sa.Column("content", sa.Text(), nullable=False),
        sa.Column("created_at", sa.DateTime(timezone=True), nullable=False))
    op.create_index("chat_messages_order", "chat_messages", ["conversation_id", "created_at", "id"])
    op.create_table("chat_budgets",
        sa.Column("day", sa.String(10), primary_key=True),
        sa.Column("spent_usd", sa.Float(), nullable=False))


def downgrade():
    op.drop_table("chat_budgets")
    op.drop_table("chat_messages")
    op.drop_table("chat_conversations")
