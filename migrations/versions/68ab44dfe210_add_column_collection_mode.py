"""Allow manually published teaching column feeds."""

from alembic import op

revision = "68ab44dfe210"
down_revision = "f0a1b2c3d4e5"
branch_labels = None
depends_on = None


def upgrade():
    op.drop_constraint("feeds_collection_mode_valid", "feeds", type_="check")
    op.create_check_constraint(
        "feeds_collection_mode_valid", "feeds", "collection_mode IN ('rss', 'digest', 'column')"
    )


def downgrade():
    # PostgreSQL rejects the downgrade if column feeds still exist, preserving their data.
    op.drop_constraint("feeds_collection_mode_valid", "feeds", type_="check")
    op.create_check_constraint(
        "feeds_collection_mode_valid", "feeds", "collection_mode IN ('rss', 'digest')"
    )
