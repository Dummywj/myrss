"""Persist complete Chinese DOM bodies and daily translation spend reservations."""

import sqlalchemy as sa
from alembic import op

revision = "f826a15c903d"
down_revision = "a752e19d40bc"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("articles", sa.Column("content_html_zh", sa.Text(), nullable=True))
    op.add_column("articles", sa.Column("title_zh", sa.Text(), nullable=True))
    op.create_table("translation_budgets",
                    sa.Column("day", sa.String(10), primary_key=True),
                    sa.Column("reserved_usd", sa.Float(), nullable=False))


def downgrade():
    op.drop_table("translation_budgets")
    op.drop_column("articles", "title_zh")
    op.drop_column("articles", "content_html_zh")
