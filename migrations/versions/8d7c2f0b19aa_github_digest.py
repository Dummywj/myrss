"""Persist GitHub digest slot idempotency and repository feature history."""

import sqlalchemy as sa
from alembic import op

revision = "8d7c2f0b19aa"
down_revision = "ef7a2c1d8b30"
branch_labels = None
depends_on = None


def upgrade():
    op.create_table(
        "github_digest_slots",
        sa.Column("id", sa.String(32), primary_key=True),
        sa.Column("slot_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("article_id", sa.String(32), nullable=True),
        sa.Column("status", sa.String(24), nullable=False, server_default="queued"),
        sa.Column("attempts", sa.Integer(), nullable=False, server_default="0"),
        sa.Column("next_attempt_at", sa.DateTime(timezone=True), nullable=True),
        sa.Column("error", sa.JSON(), nullable=True),
        sa.Column("created_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("updated_at", sa.DateTime(timezone=True), nullable=False),
        sa.ForeignKeyConstraint(["article_id"], ["articles.id"]),
        sa.UniqueConstraint("slot_at"),
    )
    op.create_index("ix_github_digest_slots_slot_at", "github_digest_slots", ["slot_at"])
    op.create_index("ix_github_digest_slots_status", "github_digest_slots", ["status"])
    op.create_table(
        "github_digest_repos",
        sa.Column("id", sa.String(32), primary_key=True),
        sa.Column("repo_full_name", sa.String(255), nullable=False),
        sa.Column("featured_at", sa.DateTime(timezone=True), nullable=False),
        sa.Column("article_id", sa.String(32), nullable=True),
        sa.ForeignKeyConstraint(["article_id"], ["articles.id"]),
        sa.UniqueConstraint("repo_full_name"),
    )
    op.create_index("ix_github_digest_repos_featured_at", "github_digest_repos", ["featured_at"])


def downgrade():
    op.drop_index("ix_github_digest_repos_featured_at", table_name="github_digest_repos")
    op.drop_table("github_digest_repos")
    op.drop_index("ix_github_digest_slots_status", table_name="github_digest_slots")
    op.drop_index("ix_github_digest_slots_slot_at", table_name="github_digest_slots")
    op.drop_table("github_digest_slots")
