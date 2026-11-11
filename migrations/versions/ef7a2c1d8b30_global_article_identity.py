"""Add global article identity and feed associations.

The canonical URL index is deliberately non-unique during rollout.  Existing
databases can contain duplicates; the ``article-dedupe`` maintenance command
merges them transactionally before an operator elects to add a unique index.
"""

import sqlalchemy as sa
from alembic import op

revision = "ef7a2c1d8b30"
down_revision = "d132e9a10003"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("articles", sa.Column("canonical_url", sa.Text(), nullable=True))
    op.create_index("ix_articles_canonical_url", "articles", ["canonical_url"])
    op.create_table(
        "article_feeds",
        sa.Column("id", sa.String(length=32), nullable=False),
        sa.Column("article_id", sa.String(length=32), nullable=False),
        sa.Column("feed_id", sa.String(length=32), nullable=False),
        sa.ForeignKeyConstraint(["article_id"], ["articles.id"], ondelete="CASCADE"),
        sa.ForeignKeyConstraint(["feed_id"], ["feeds.id"], ondelete="CASCADE"),
        sa.PrimaryKeyConstraint("id"),
        sa.UniqueConstraint("article_id", "feed_id"),
    )
    op.create_index("ix_article_feeds_article_id", "article_feeds", ["article_id"])
    op.create_index("ix_article_feeds_feed_id", "article_feeds", ["feed_id"])
    # Backfill the association for every legacy article.  URL canonicalization
    # is performed in Python by the maintenance command so it remains portable.
    op.execute(
        "INSERT INTO article_feeds (id, article_id, feed_id) "
        "SELECT md5(id || chr(58) || 'legacy-feed'), id, feed_id FROM articles"
    )
    op.execute("UPDATE articles SET canonical_url = url WHERE url IS NOT NULL")


def downgrade():
    op.drop_index("ix_article_feeds_feed_id", table_name="article_feeds")
    op.drop_index("ix_article_feeds_article_id", table_name="article_feeds")
    op.drop_table("article_feeds")
    op.drop_index("ix_articles_canonical_url", table_name="articles")
    op.drop_column("articles", "canonical_url")
