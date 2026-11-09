"""Add shared-feed collection mode and public browser target."""

import sqlalchemy as sa
from alembic import op

revision = "b6ac904fb173"
down_revision = "4fb0826bd568"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column(
        "feeds",
        sa.Column("collection_mode", sa.String(length=16), nullable=False, server_default="rss"),
    )
    op.add_column("feeds", sa.Column("browser_target_url", sa.Text(), nullable=True))
    op.create_check_constraint(
        "feeds_collection_mode_valid", "feeds", "collection_mode IN ('rss', 'browser')"
    )
    op.create_check_constraint(
        "feeds_browser_target_required",
        "feeds",
        "collection_mode = 'rss' OR browser_target_url IS NOT NULL",
    )


def downgrade():
    op.drop_constraint("feeds_browser_target_required", "feeds", type_="check")
    op.drop_constraint("feeds_collection_mode_valid", "feeds", type_="check")
    op.drop_column("feeds", "browser_target_url")
    op.drop_column("feeds", "collection_mode")
