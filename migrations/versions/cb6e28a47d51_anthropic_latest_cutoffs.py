"""Advance only historical Anthropic latest-only collection cutoffs."""

from datetime import timedelta

from alembic import op
from sqlalchemy import text

revision = "cb6e28a47d51"
down_revision = "68ab44dfe210"
branch_labels = None
depends_on = None


LATEST_ONLY_TARGETS = {
    "https://rsshub.app/anthropic-sources/research?limit=100": (
        "https://www.anthropic.com/research/acceleration-in-ai-capabilities"
    ),
    "https://rsshub.app/anthropic-sources/features-institute?limit=100": (
        "https://institute.anthropic.com/your-thoughts-on-ai"
    ),
    "https://rsshub.app/anthropic-sources/alignment?limit=100": (
        "https://alignment.anthropic.com/2026/pretraining-misalignment"
    ),
    "https://transformer-circuits.pub/feed.xml": (
        "https://transformer-circuits.pub/2026/december-update/index.html"
    ),
    "https://claude.com/resources/articles/rss.xml": (
        "https://claude.com/resources/articles/giving-defenders-the-advantage-in-the-ai-transition"
    ),
    "https://rsshub.app/claude/blog?limit=100": (
        "https://claude.com/resources/articles/giving-defenders-the-advantage-in-the-ai-transition"
    ),
}


def upgrade():
    connection = op.get_bind()

    # Reuse the legacy feed row when safe. If both URLs exist, retain both rows
    # and their subscriptions; the worker fetches the legacy row from the new URL.
    connection.execute(text("""
        UPDATE feeds
        SET feed_url = :official_url, etag = NULL, last_modified = NULL
        WHERE feed_url = :legacy_url
          AND NOT EXISTS (SELECT 1 FROM feeds WHERE feed_url = :official_url)
    """), {
        "legacy_url": "https://rsshub.app/claude/blog?limit=100",
        "official_url": "https://claude.com/resources/articles/rss.xml",
    })
    connection.execute(text("""
        UPDATE feeds
        SET etag = NULL, last_modified = NULL
        WHERE feed_url = :legacy_url
    """), {"legacy_url": "https://rsshub.app/claude/blog?limit=100"})

    for feed_url, target_url in LATEST_ONLY_TARGETS.items():
        matches = connection.execute(text("""
            SELECT feeds.id, articles.published_at
            FROM feeds
            JOIN article_feeds ON article_feeds.feed_id = feeds.id
            JOIN articles ON articles.id = article_feeds.article_id
            WHERE feeds.feed_url = :feed_url
              AND articles.canonical_url = :target_url
              AND feeds.collect_since = articles.published_at
        """), {"feed_url": feed_url, "target_url": target_url})
        for feed_id, published_at in matches:
            connection.execute(text("""
                UPDATE feeds
                SET collect_since = :new_cutoff
                WHERE id = :feed_id AND collect_since = :old_cutoff
            """), {
                "feed_id": feed_id,
                "old_cutoff": published_at,
                "new_cutoff": published_at + timedelta(microseconds=1),
            })


def downgrade():
    # A matching cutoff may have already been advanced by an operator before
    # this migration. Reversing by timestamp alone could undo that adjustment.
    pass
