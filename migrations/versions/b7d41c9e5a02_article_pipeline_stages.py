"""article pipeline stages and localized images

Revision ID: b7d41c9e5a02
Revises: aa9b01c24f71
"""

import sqlalchemy as sa
from alembic import op

revision = "b7d41c9e5a02"
down_revision = "aa9b01c24f71"
branch_labels = None
depends_on = None

STAGES = (
    "'discovered','body_ready','assets_ready','processed','published',"
    "'failed_retryable','failed_permanent'"
)


def upgrade():
    # Existing rows start at 'discovered': they stay hidden until the pipeline completes them.
    op.add_column("articles", sa.Column("stage", sa.String(24), nullable=False,
                                        server_default="discovered"))
    op.add_column("articles", sa.Column("stage_attempts", sa.Integer(), nullable=False,
                                        server_default="0"))
    op.add_column("articles", sa.Column("stage_error", sa.JSON()))
    for name in ("next_attempt_at", "first_failed_at", "stage_lease_until",
                 "published_to_clients_at"):
        op.add_column("articles", sa.Column(name, sa.DateTime(timezone=True)))
    op.create_check_constraint("articles_stage_valid", "articles", f"stage IN ({STAGES})")
    op.create_index("articles_stage", "articles", ["stage", "next_attempt_at"])
    op.create_table(
        "article_images",
        sa.Column("id", sa.String(32), primary_key=True),
        sa.Column("article_id", sa.String(32), sa.ForeignKey("articles.id", ondelete="CASCADE"),
                  nullable=False),
        sa.Column("source_url", sa.Text(), nullable=False),
        sa.Column("is_cover", sa.Boolean(), nullable=False, server_default=sa.false()),
        sa.Column("status", sa.String(16), nullable=False, server_default="pending"),
        sa.Column("sha256", sa.String(64)),
        sa.Column("ext", sa.String(8)),
        sa.Column("content_type", sa.String(32)),
        sa.Column("size", sa.Integer()),
        sa.Column("attempts", sa.Integer(), nullable=False, server_default="0"),
        sa.Column("next_attempt_at", sa.DateTime(timezone=True)),
        sa.Column("first_failed_at", sa.DateTime(timezone=True)),
        sa.Column("last_error", sa.JSON()),
        sa.UniqueConstraint("article_id", "source_url"),
    )
    op.create_index("ix_article_images_article_id", "article_images", ["article_id"])
    op.create_index("ix_article_images_sha256", "article_images", ["sha256"])


def downgrade():
    op.drop_table("article_images")
    op.drop_index("articles_stage", table_name="articles")
    op.drop_constraint("articles_stage_valid", "articles", type_="check")
    for name in ("published_to_clients_at", "stage_lease_until", "first_failed_at",
                 "next_attempt_at", "stage_error", "stage_attempts", "stage"):
        op.drop_column("articles", name)
