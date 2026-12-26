"""Store optional generation model name for manually published articles."""

import sqlalchemy as sa
from alembic import op

revision = "8a4c2d9e1f03"
down_revision = "71bb099720d1"
branch_labels = None
depends_on = None


def upgrade():
    op.add_column("articles", sa.Column("generation_model", sa.String(length=128), nullable=True))


def downgrade():
    op.drop_column("articles", "generation_model")
