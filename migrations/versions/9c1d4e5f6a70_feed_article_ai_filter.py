"""Add optional feed filters and filtered article state."""

import sqlalchemy as sa
from alembic import op

revision = "9c1d4e5f6a70"
down_revision = "8a4c2d9e1f03"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("feeds", sa.Column("filter_prompt", sa.Text(), nullable=True))
    op.add_column("articles", sa.Column("filter_reason", sa.Text(), nullable=True))
    op.drop_constraint("articles_stage_valid", "articles", type_="check")
    op.create_check_constraint(
        "articles_stage_valid",
        "articles",
        "stage IN ('discovered','body_ready','assets_ready','processed','published',"
        "'filtered','failed_retryable','failed_permanent')",
    )


def downgrade():
    op.drop_constraint("articles_stage_valid", "articles", type_="check")
    op.create_check_constraint(
        "articles_stage_valid",
        "articles",
        "stage IN ('discovered','body_ready','assets_ready','processed','published',"
        "'failed_retryable','failed_permanent')",
    )
    op.drop_column("articles", "filter_reason")
    op.drop_column("feeds", "filter_prompt")
