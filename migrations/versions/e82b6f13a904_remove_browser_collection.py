"""Remove retired collection columns after an operator has cleared legacy data."""

import sqlalchemy as sa
from alembic import op

revision = "e82b6f13a904"
down_revision = "a6d8e9f0b1c2"
branch_labels = None
depends_on = None


def upgrade():
    connection = op.get_bind()
    # Keep the guard and DDL atomic even if an old worker is still connected.
    connection.execute(sa.text("LOCK TABLE feeds, articles IN ACCESS EXCLUSIVE MODE"))
    feeds = connection.scalar(sa.text("SELECT count(*) FROM feeds WHERE collection_mode = 'browser'"))
    articles = connection.scalar(sa.text("SELECT count(*) FROM articles WHERE platform = 'uestc'"))
    if feeds or articles:
        raise RuntimeError(
            "Cannot remove browser collection: "
            f"{feeds} browser feed(s) and {articles} uestc article(s) remain; "
            "back up and explicitly remove or migrate these rows before retrying. "
            "This migration does not delete user data."
        )
    op.drop_constraint("feeds_browser_target_required", "feeds", type_="check")
    op.drop_constraint("feeds_collection_mode_valid", "feeds", type_="check")
    op.create_check_constraint(
        "feeds_collection_mode_valid", "feeds", "collection_mode IN ('rss', 'digest')"
    )
    op.drop_column("feeds", "browser_target_url")
    op.drop_column("articles", "browser_metadata")


def downgrade():
    op.add_column("feeds", sa.Column("browser_target_url", sa.Text(), nullable=True))
    op.add_column("articles", sa.Column("browser_metadata", sa.JSON(), nullable=True))
    op.drop_constraint("feeds_collection_mode_valid", "feeds", type_="check")
    op.create_check_constraint(
        "feeds_collection_mode_valid", "feeds", "collection_mode IN ('rss', 'browser', 'digest')"
    )
    op.create_check_constraint(
        "feeds_browser_target_required", "feeds",
        "collection_mode != 'browser' OR browser_target_url IS NOT NULL",
    )
