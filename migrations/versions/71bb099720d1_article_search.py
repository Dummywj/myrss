"""Store article search chunks and invalidate them when source content changes."""

import sqlalchemy as sa
from alembic import op

revision = "71bb099720d1"
down_revision = "cb6e28a47d51"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column(
        "articles", sa.Column("search_chunks_current", sa.Boolean(), nullable=False,
                              server_default=sa.false())
    )
    op.create_table(
        "article_search_chunks",
        sa.Column("id", sa.String(32), primary_key=True),
        sa.Column("article_id", sa.String(32), sa.ForeignKey("articles.id", ondelete="CASCADE"),
                  nullable=False),
        sa.Column("chunk_index", sa.Integer(), nullable=False),
        sa.Column("kind", sa.String(7), nullable=False),
        sa.Column("content", sa.Text(), nullable=False),
        sa.Column("content_fingerprint", sa.String(64), nullable=False),
        sa.Column("embedding_model", sa.String(128)),
        sa.Column("embedding_dim", sa.Integer()),
        sa.Column("embedding", sa.LargeBinary()),
        sa.Column("updated_at", sa.DateTime(timezone=True), nullable=False),
        sa.UniqueConstraint("article_id", "chunk_index"),
        sa.CheckConstraint("kind IN ('summary', 'body')", name="article_search_chunks_kind_valid"),
    )
    op.create_index("ix_article_search_chunks_article_id", "article_search_chunks", ["article_id"])
    op.create_index("ix_article_search_chunks_updated_at", "article_search_chunks", ["updated_at"])
    op.create_index(
        "article_search_chunks_embedding_profile",
        "article_search_chunks",
        ["embedding_model", "embedding_dim", "updated_at"],
        postgresql_where=sa.text("embedding IS NOT NULL"),
    )
    op.execute("""
        CREATE FUNCTION invalidate_article_search_chunks() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN
            NEW.search_chunks_current := false;
            RETURN NEW;
        END;
        $$
    """)
    op.execute("""
        CREATE TRIGGER article_search_content_changed
        BEFORE UPDATE OF title, title_zh, summary, summary_zh, ai_summary_html,
                         content_html_zh, content_html, content_text ON articles
        FOR EACH ROW
        WHEN (
            (OLD.title, OLD.title_zh, OLD.summary, OLD.summary_zh, OLD.ai_summary_html,
             OLD.content_html_zh, OLD.content_html, OLD.content_text)
            IS DISTINCT FROM
            (NEW.title, NEW.title_zh, NEW.summary, NEW.summary_zh, NEW.ai_summary_html,
             NEW.content_html_zh, NEW.content_html, NEW.content_text)
        )
        EXECUTE FUNCTION invalidate_article_search_chunks()
    """)


def downgrade():
    op.execute("DROP TRIGGER article_search_content_changed ON articles")
    op.execute("DROP FUNCTION invalidate_article_search_chunks()")
    op.drop_table("article_search_chunks")
    op.drop_column("articles", "search_chunks_current")
