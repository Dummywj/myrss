"""Persist fixed Beijing schedule cursor and explicit administrator tokens."""

import sqlalchemy as sa
from alembic import op

revision = "d90e27503a11"
down_revision = "c28f961d4a10"
branch_labels = None
depends_on = None


def upgrade():
    op.create_table(
        "collection_schedule",
        sa.Column("id", sa.String(32), primary_key=True),
        sa.Column("last_slot_at", sa.DateTime(timezone=True), nullable=False),
    )
    op.add_column(
        "api_tokens", sa.Column("is_admin", sa.Boolean(), server_default=sa.false(), nullable=False)
    )


def downgrade():
    op.drop_column("api_tokens", "is_admin")
    op.drop_table("collection_schedule")
