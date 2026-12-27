import uuid
from datetime import UTC, datetime

from sqlalchemy import (
    JSON,
    CheckConstraint,
    DateTime,
    Float,
    ForeignKey,
    Index,
    Integer,
    LargeBinary,
    String,
    Text,
    UniqueConstraint,
    text,
)
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column

COLUMN_LESSON_CONTENT_TYPE = "column-lesson"


def uid():
    return uuid.uuid4().hex


def now():
    return datetime.now(UTC)


class Base(DeclarativeBase):
    pass


class User(Base):
    __tablename__ = "users"
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    name: Mapped[str] = mapped_column(String(200), unique=True)


class ApiToken(Base):
    __tablename__ = "api_tokens"
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    digest: Mapped[str] = mapped_column(String(64), unique=True)
    name: Mapped[str] = mapped_column(String(200))
    is_admin: Mapped[bool] = mapped_column(default=False, server_default=text("false"))
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)
    revoked_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))


class WorkerHeartbeat(Base):
    __tablename__ = "worker_heartbeats"
    id: Mapped[str] = mapped_column(String(100), primary_key=True)
    seen_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)


class CollectionSchedule(Base):
    __tablename__ = "collection_schedule"
    id: Mapped[str] = mapped_column(String(32), primary_key=True)
    last_slot_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))


class RateLimit(Base):
    __tablename__ = "rate_limits"
    __table_args__ = (UniqueConstraint("owner_id", "bucket", "window"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    bucket: Mapped[str] = mapped_column(String(30))
    window: Mapped[int]
    count: Mapped[int] = mapped_column(default=0)


class Group(Base):
    __tablename__ = "groups"
    __table_args__ = (
        Index(
            "groups_path_unique", "owner_id", text("coalesce(parent_id, '')"), "name", unique=True
        ),
    )
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    parent_id: Mapped[str | None] = mapped_column(ForeignKey("groups.id"))
    name: Mapped[str] = mapped_column(String(200))


class Feed(Base):
    __tablename__ = "feeds"
    __table_args__ = (
        CheckConstraint(
            "collection_mode IN ('rss', 'digest', 'column')", name="feeds_collection_mode_valid"
        ),
    )
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    feed_url: Mapped[str] = mapped_column(Text, unique=True)
    collection_mode: Mapped[str] = mapped_column(String(16), default="rss", server_default="rss")
    collect_since: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    # Optional operator-authored instruction for pre-translation article filtering.
    # NULL and an empty value both disable the extra model call.
    filter_prompt: Mapped[str | None] = mapped_column(Text)
    title: Mapped[str | None] = mapped_column(Text)
    etag: Mapped[str | None] = mapped_column(Text)
    last_modified: Mapped[str | None] = mapped_column(Text)
    refresh_status: Mapped[str] = mapped_column(default="never_fetched")
    last_attempt_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    last_success_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    last_error: Mapped[dict | None] = mapped_column(JSON)
    cooldown_until: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))


class Subscription(Base):
    __tablename__ = "subscriptions"
    __table_args__ = (UniqueConstraint("owner_id", "feed_id"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    feed_id: Mapped[str] = mapped_column(ForeignKey("feeds.id"), index=True)
    group_id: Mapped[str | None] = mapped_column(ForeignKey("groups.id"))
    display_title: Mapped[str] = mapped_column(Text)
    paused: Mapped[bool] = mapped_column(default=False)
    next_refresh_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)


class UserSettings(Base):
    __tablename__ = "settings"
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"), primary_key=True)
    refresh_enabled: Mapped[bool] = mapped_column(default=True)
    daily_refresh_time: Mapped[str] = mapped_column(default="03:00")
    timezone: Mapped[str] = mapped_column(default="UTC")


class Job(Base):
    __tablename__ = "jobs"
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    type: Mapped[str]
    trigger: Mapped[str]
    status: Mapped[str] = mapped_column(default="queued", index=True)
    payload: Mapped[list | None] = mapped_column(JSON)
    result: Mapped[dict] = mapped_column(JSON, default=dict)
    error: Mapped[dict | None] = mapped_column(JSON)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)
    started_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    finished_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))


class FeedTask(Base):
    __tablename__ = "feed_tasks"
    __table_args__ = (
        Index(
            "one_active_task_per_feed",
            "feed_id",
            unique=True,
            postgresql_where=text("status IN ('queued', 'running')"),
        ),
    )
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    feed_id: Mapped[str] = mapped_column(ForeignKey("feeds.id"), index=True)
    status: Mapped[str] = mapped_column(default="queued", index=True)
    generation: Mapped[int] = mapped_column(default=0)
    attempts: Mapped[int] = mapped_column(default=0)
    available_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)
    lease_until: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    new_articles: Mapped[int] = mapped_column(default=0)
    error: Mapped[dict | None] = mapped_column(JSON)


class JobItem(Base):
    __tablename__ = "job_items"
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    job_id: Mapped[str] = mapped_column(ForeignKey("jobs.id", ondelete="CASCADE"), index=True)
    subscription_id: Mapped[str | None] = mapped_column(String(32))
    source_index: Mapped[int | None]
    task_id: Mapped[str | None] = mapped_column(ForeignKey("feed_tasks.id"), index=True)
    status: Mapped[str] = mapped_column(default="queued")
    outcome: Mapped[str | None]
    error: Mapped[dict | None] = mapped_column(JSON)


class Idempotency(Base):
    __tablename__ = "idempotency"
    __table_args__ = (UniqueConstraint("owner_id", "path", "key"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    path: Mapped[str]
    key: Mapped[str] = mapped_column(String(128))
    fingerprint: Mapped[str] = mapped_column(String(64))
    response: Mapped[dict] = mapped_column(JSON)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)


class Article(Base):
    __tablename__ = "articles"
    __table_args__ = (
        UniqueConstraint("feed_id", "dedupe_key"),
        Index("articles_read_order", "first_seen_at", "id"),
        Index("articles_stage", "stage", "next_attempt_at"),
        CheckConstraint(
            "stage IN ('discovered','body_ready','assets_ready','processed','published',"
            "'filtered','failed_retryable','failed_permanent')",
            name="articles_stage_valid",
        ),
    )
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    feed_id: Mapped[str] = mapped_column(ForeignKey("feeds.id"), index=True)
    # The first feed that observed the article is retained for backwards
    # compatibility.  ArticleFeed contains the complete set of feeds.
    canonical_url: Mapped[str | None] = mapped_column(Text, index=True)
    dedupe_key: Mapped[str] = mapped_column(String(64))
    title: Mapped[str] = mapped_column(Text)
    url: Mapped[str | None] = mapped_column(Text)
    author: Mapped[str | None] = mapped_column(Text)
    published_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    first_seen_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)
    summary: Mapped[str] = mapped_column(Text)
    content_html: Mapped[str | None] = mapped_column(Text)
    content_text: Mapped[str | None] = mapped_column(Text)
    content_source: Mapped[str] = mapped_column(default="none")
    cover_image_url: Mapped[str | None] = mapped_column(Text)
    media_kind: Mapped[str | None] = mapped_column(String(16))
    platform: Mapped[str | None] = mapped_column(String(64))
    content_type: Mapped[str | None] = mapped_column(String(64))
    content_html_zh: Mapped[str | None] = mapped_column(Text)
    ai_summary_html: Mapped[str | None] = mapped_column(Text)
    title_zh: Mapped[str | None] = mapped_column(Text)
    summary_zh: Mapped[str | None] = mapped_column(Text)
    translation: Mapped[dict | None] = mapped_column(JSON)
    generation_model: Mapped[str | None] = mapped_column(String(128))
    fulltext_error: Mapped[dict | None] = mapped_column(JSON)
    filter_reason: Mapped[str | None] = mapped_column(Text)
    content_extent: Mapped[str | None] = mapped_column(String(16))
    stage: Mapped[str] = mapped_column(String(24), server_default="discovered")
    stage_attempts: Mapped[int] = mapped_column(default=0, server_default=text("0"))
    stage_error: Mapped[dict | None] = mapped_column(JSON)
    next_attempt_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    first_failed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    stage_lease_until: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    published_to_clients_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    search_chunks_current: Mapped[bool] = mapped_column(server_default=text("false"))


class ArticleSearchChunk(Base):
    __tablename__ = "article_search_chunks"
    __table_args__ = (
        UniqueConstraint("article_id", "chunk_index"),
        CheckConstraint("kind IN ('summary', 'body')", name="article_search_chunks_kind_valid"),
        Index(
            "article_search_chunks_embedding_profile",
            "embedding_model",
            "embedding_dim",
            "updated_at",
            postgresql_where=text("embedding IS NOT NULL"),
        ),
    )
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    article_id: Mapped[str] = mapped_column(
        ForeignKey("articles.id", ondelete="CASCADE"), index=True
    )
    chunk_index: Mapped[int]
    kind: Mapped[str] = mapped_column(String(7))
    content: Mapped[str] = mapped_column(Text)
    content_fingerprint: Mapped[str] = mapped_column(String(64))
    embedding_model: Mapped[str | None] = mapped_column(String(128))
    embedding_dim: Mapped[int | None] = mapped_column(Integer)
    embedding: Mapped[bytes | None] = mapped_column(LargeBinary)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now, index=True)


class ArticleFeed(Base):
    """Associates one globally deduplicated article with every observing feed."""

    __tablename__ = "article_feeds"
    __table_args__ = (UniqueConstraint("article_id", "feed_id"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    article_id: Mapped[str] = mapped_column(
        ForeignKey("articles.id", ondelete="CASCADE"), index=True
    )
    feed_id: Mapped[str] = mapped_column(ForeignKey("feeds.id", ondelete="CASCADE"), index=True)


class ArticleImage(Base):
    __tablename__ = "article_images"
    __table_args__ = (UniqueConstraint("article_id", "source_url"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    article_id: Mapped[str] = mapped_column(
        ForeignKey("articles.id", ondelete="CASCADE"), index=True
    )
    source_url: Mapped[str] = mapped_column(Text)
    is_cover: Mapped[bool] = mapped_column(default=False, server_default=text("false"))
    # pending | stored | removed
    status: Mapped[str] = mapped_column(String(16), default="pending", server_default="pending")
    sha256: Mapped[str | None] = mapped_column(String(64), index=True)
    ext: Mapped[str | None] = mapped_column(String(8))
    content_type: Mapped[str | None] = mapped_column(String(32))
    size: Mapped[int | None]
    attempts: Mapped[int] = mapped_column(default=0, server_default=text("0"))
    next_attempt_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    first_failed_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    last_error: Mapped[dict | None] = mapped_column(JSON)


class ArticleState(Base):
    __tablename__ = "article_states"
    __table_args__ = (UniqueConstraint("owner_id", "article_id"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    article_id: Mapped[str] = mapped_column(ForeignKey("articles.id"), index=True)
    is_read: Mapped[bool] = mapped_column(default=False)
    is_starred: Mapped[bool] = mapped_column(default=False)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)


class ArticleReadingPosition(Base):
    __tablename__ = "article_reading_positions"
    __table_args__ = (UniqueConstraint("owner_id", "article_id"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"), index=True)
    article_id: Mapped[str] = mapped_column(
        ForeignKey("articles.id", ondelete="CASCADE"), index=True
    )
    fraction: Mapped[float] = mapped_column(Float)
    block_index: Mapped[int] = mapped_column(Integer)
    block_offset: Mapped[float] = mapped_column(Float)
    block_count: Mapped[int] = mapped_column(Integer)
    content_length: Mapped[int] = mapped_column(Integer)
    saved_at: Mapped[datetime] = mapped_column(DateTime(timezone=True))
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)


class TranslationRun(Base):
    __tablename__ = "translation_runs"
    id: Mapped[str] = mapped_column(String(80), primary_key=True)
    articles: Mapped[int] = mapped_column(default=0)


class TranslationBudget(Base):
    __tablename__ = "translation_budgets"
    day: Mapped[str] = mapped_column(String(10), primary_key=True)
    reserved_usd: Mapped[float] = mapped_column(default=0.0)


class GithubDigestSlot(Base):
    """One scheduled GitHub digest run; the slot key makes retries idempotent."""

    __tablename__ = "github_digest_slots"
    __table_args__ = (UniqueConstraint("slot_at"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    slot_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    article_id: Mapped[str | None] = mapped_column(ForeignKey("articles.id"))
    status: Mapped[str] = mapped_column(String(24), default="queued", index=True)
    attempts: Mapped[int] = mapped_column(default=0, server_default=text("0"))
    next_attempt_at: Mapped[datetime | None] = mapped_column(DateTime(timezone=True))
    error: Mapped[dict | None] = mapped_column(JSON)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)


class GithubDigestRepo(Base):
    """Repository history used to prioritize projects absent from recent digests."""

    __tablename__ = "github_digest_repos"
    __table_args__ = (
        Index("ix_github_digest_repos_repo_full_name", "repo_full_name"),
        Index("ix_github_digest_repos_featured_at", "featured_at"),
    )
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    repo_full_name: Mapped[str] = mapped_column(String(255))
    featured_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), index=True)
    article_id: Mapped[str | None] = mapped_column(ForeignKey("articles.id"))


class Annotation(Base):
    """Archival metadata only: retain existing rows and Alembic schema parity.

    The annotation feature has been removed; no live API uses this mapping.
    Keep its table and migration history so feature removal never drops user data.
    """

    __tablename__ = "annotations"
    __table_args__ = (
        Index("annotations_owner_created", "owner_id", "created_at"),
        Index("annotations_owner_article", "owner_id", "article_id"),
        CheckConstraint("style IN ('underline', 'highlight')", name="annotations_style_valid"),
    )
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    article_id: Mapped[str] = mapped_column(ForeignKey("articles.id", ondelete="CASCADE"))
    style: Mapped[str] = mapped_column(String(16))
    note: Mapped[str | None] = mapped_column(Text)
    anchor: Mapped[dict] = mapped_column(JSON)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)
    updated_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)


class ChatConversation(Base):
    __tablename__ = "chat_conversations"
    __table_args__ = (UniqueConstraint("owner_id", "article_id"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    owner_id: Mapped[str] = mapped_column(ForeignKey("users.id"))
    article_id: Mapped[str] = mapped_column(ForeignKey("articles.id", ondelete="CASCADE"))
    session_id: Mapped[str | None] = mapped_column(String(36))


class ChatMessage(Base):
    __tablename__ = "chat_messages"
    __table_args__ = (Index("chat_messages_order", "conversation_id", "created_at", "id"),)
    id: Mapped[str] = mapped_column(String(32), primary_key=True, default=uid)
    conversation_id: Mapped[str] = mapped_column(ForeignKey("chat_conversations.id", ondelete="CASCADE"))
    role: Mapped[str] = mapped_column(String(16))
    content: Mapped[str] = mapped_column(Text)
    created_at: Mapped[datetime] = mapped_column(DateTime(timezone=True), default=now)


class ChatBudget(Base):
    __tablename__ = "chat_budgets"
    day: Mapped[str] = mapped_column(String(10), primary_key=True)
    spent_usd: Mapped[float] = mapped_column(default=0.0)
