"""Cache aligned Chinese translations and durable collection-slot budgets."""

import sqlalchemy as sa
from alembic import op

revision = "a752e19d40bc"
down_revision = "f1842a907cde"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("articles", sa.Column("translation", sa.JSON(), nullable=True))
    op.create_table(
        "translation_runs",
        sa.Column("id", sa.String(80), primary_key=True),
        sa.Column("articles", sa.Integer(), nullable=False),
    )


def downgrade():
    op.drop_table("translation_runs")
    op.drop_column("articles", "translation")
