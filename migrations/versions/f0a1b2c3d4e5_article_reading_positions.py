"""Store per-owner article reading positions."""

import sqlalchemy as sa
from alembic import op

revision = "f0a1b2c3d4e5"
down_revision = "e82b6f13a904"
branch_labels = None
depends_on = None


def upgrade():
    op.create_table(
        "article_reading_positions",
        sa.Column("id", sa.String(length=32), nullable=False),
        sa.Column("owner_id", sa.String(length=32), nullable=False),
        sa.Column("article_id", sa.String(length=32), nullable=False),
        sa.Column("fraction", sa.Float(), nullable=False),
        sa.Column("block_index", sa.Integer(), nullable=False),
        sa.Column("block_offset", sa.Float(), nullable=False),
        sa.Column("block_count", sa.Integer(), nullable=False),
        sa.Column("content_length", sa.Integer(), nullable=False),
        sa.Column("saved_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("updated_at", sa.DateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(["article_id"], ["articles.id"], ondelete="CASCADE"),
        sa.ForeignKeyConstraint(["owner_id"], ["users.id"]),
        sa.PrimaryKeyConstraint("id"),
        sa.UniqueConstraint("owner_id", "article_id"),
    )
    op.create_index(
        "ix_article_reading_positions_owner_id",
        "article_reading_positions",
        ["owner_id"],
    )
    op.create_index(
        "ix_article_reading_positions_article_id",
        "article_reading_positions",
        ["article_id"],
    )


def downgrade():
    op.drop_index(
        "ix_article_reading_positions_article_id", table_name="article_reading_positions"
    )
    op.drop_index(
        "ix_article_reading_positions_owner_id", table_name="article_reading_positions"
    )
    op.drop_table("article_reading_positions")
