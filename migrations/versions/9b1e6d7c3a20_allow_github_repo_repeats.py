"""Allow a repository to reappear after the 30-day digest window."""

from alembic import op

revision = "9b1e6d7c3a20"
down_revision = "8d7c2f0b19aa"
branch_labels = None
depends_on = None


def upgrade():
    op.drop_constraint("github_digest_repos_repo_full_name_key", "github_digest_repos", type_="unique")
    op.create_index("ix_github_digest_repos_repo_full_name", "github_digest_repos", ["repo_full_name"])


def downgrade():
    op.drop_index("ix_github_digest_repos_repo_full_name", table_name="github_digest_repos")
    op.create_unique_constraint("github_digest_repos_repo_full_name_key", "github_digest_repos", ["repo_full_name"])
