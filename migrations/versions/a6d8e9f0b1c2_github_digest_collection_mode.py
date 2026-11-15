"""Use a dedicated non-collecting mode for the GitHub digest feed."""

import sqlalchemy as sa
from alembic import op

revision = "a6d8e9f0b1c2"
down_revision = "9b1e6d7c3a20"
branch_labels = None
depends_on = None


LEGACY_FEED_URL = "http://rsshub:1200/github/trending/weekly/any"
FEED_URL = "https://rsshub.app/github/trending/weekly/any"


def upgrade():
    op.drop_constraint("feeds_browser_target_required", "feeds", type_="check")
    op.drop_constraint("feeds_collection_mode_valid", "feeds", type_="check")
    op.create_check_constraint(
        "feeds_collection_mode_valid", "feeds", "collection_mode IN ('rss', 'browser', 'digest')"
    )
    op.create_check_constraint(
        "feeds_browser_target_required",
        "feeds",
        "collection_mode != 'browser' OR browser_target_url IS NOT NULL",
    )
    op.execute(
        sa.text(
            "UPDATE feeds SET feed_url = :feed_url, collection_mode = 'digest', "
            "browser_target_url = NULL WHERE feed_url = :legacy_url"
        ).bindparams(feed_url=FEED_URL, legacy_url=LEGACY_FEED_URL)
    )


def downgrade():
    op.execute(
        sa.text(
            "UPDATE feeds SET feed_url = :legacy_url, collection_mode = 'rss' "
            "WHERE feed_url = :feed_url AND collection_mode = 'digest'"
        ).bindparams(feed_url=FEED_URL, legacy_url=LEGACY_FEED_URL)
    )
    op.drop_constraint("feeds_browser_target_required", "feeds", type_="check")
    op.drop_constraint("feeds_collection_mode_valid", "feeds", type_="check")
    op.create_check_constraint(
        "feeds_collection_mode_valid", "feeds", "collection_mode IN ('rss', 'browser')"
    )
    op.create_check_constraint(
        "feeds_browser_target_required",
        "feeds",
        "collection_mode = 'rss' OR browser_target_url IS NOT NULL",
    )
