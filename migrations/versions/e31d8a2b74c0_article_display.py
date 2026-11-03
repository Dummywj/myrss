"""Optional platform display metadata; old rows remain explicitly unknown."""

import sqlalchemy as sa
from alembic import op

revision = "e31d8a2b74c0"
down_revision = "d90e27503a11"
branch_labels = None
depends_on = None


def upgrade():
    for name, kind in (
        ("cover_image_url", sa.Text()),
        ("media_kind", sa.String(16)),
        ("platform", sa.String(64)),
        ("content_type", sa.String(64)),
        ("content_extent", sa.String(16)),
    ):
        op.add_column("articles", sa.Column(name, kind, nullable=True))


def downgrade():
    for name in ("content_extent", "content_type", "platform", "media_kind", "cover_image_url"):
        op.drop_column("articles", name)
