"""Public response contracts shared by OpenAPI and runtime validation."""

from datetime import datetime
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, model_validator


class Page[T](BaseModel):
    items: list[T]
    next_cursor: str | None


class GroupOut(BaseModel):
    id: str
    name: str
    parent_id: str | None
    managed: bool = False


class ErrorInfo(BaseModel):
    code: str
    message: str


class SubscriptionOut(BaseModel):
    id: str
    feed_id: str
    feed_url: str
    filter_prompt: str | None
    display_title: str
    group_id: str | None
    managed: bool = False
    paused: bool
    unread_count: int
    refresh_status: str
    last_attempt_at: datetime | None
    last_success_at: datetime | None
    next_refresh_at: datetime
    last_error: ErrorInfo | None


class SubscriptionCreated(SubscriptionOut):
    initial_refresh_job_id: str | None


class JobRef(BaseModel):
    id: str
    type: Literal["opml_import", "refresh"]
    status: str
    poll_after_seconds: int


class Progress(BaseModel):
    total: int
    completed: int
    succeeded: int
    failed: int


class JobOut(BaseModel):
    id: str
    type: Literal["opml_import", "refresh"]
    trigger: Literal["manual", "scheduled", "import"]
    status: Literal["queued", "running", "succeeded", "partial_failed", "failed"]
    progress: Progress
    result: dict
    error: ErrorInfo | None
    created_at: datetime
    started_at: datetime | None
    finished_at: datetime | None
    poll_after_seconds: int | None


class JobItemOut(BaseModel):
    id: str
    subscription_id: str | None
    source_index: int | None
    status: Literal["queued", "running", "succeeded", "failed"]
    outcome: str | None
    new_articles: int
    error: ErrorInfo | None


class ReadingPositionOut(BaseModel):
    fraction: float = Field(allow_inf_nan=False, ge=0.0, le=1.0)
    block_index: int = Field(ge=0)
    block_offset: float = Field(allow_inf_nan=False)
    block_count: int = Field(ge=0)
    content_length: int = Field(ge=0)
    saved_at: datetime

    model_config = ConfigDict(from_attributes=True)

    @model_validator(mode="after")
    def validate_saved_at(self):
        if self.saved_at.tzinfo is None or self.saved_at.utcoffset() is None:
            raise ValueError("saved_at 必须包含时区")
        return self


class ReadingPositionPut(ReadingPositionOut):
    model_config = ConfigDict(extra="forbid", from_attributes=True)


class SettingsOut(BaseModel):
    refresh_enabled: bool
    daily_refresh_time: str
    timezone: str


class ArticleOut(BaseModel):
    title_zh: str | None = None
    summary_zh: str | None = None
    fulltext_error: ErrorInfo | None = None
    cover_image_url: str | None = None
    media_kind: Literal["video", "text"] | None = None
    platform: str | None = None
    content_type: str | None = None
    content_type_label: str | None = None
    content_extent: Literal["full", "summary", "none", "unknown"] | None = None
    id: str
    feed_id: str
    subscription_id: str | None
    title: str
    url: str | None
    author: str | None
    published_at: datetime | None
    first_seen_at: datetime
    summary: str
    is_read: bool
    is_starred: bool
    reading_position: ReadingPositionOut | None = None


class ArticleSearchItem(BaseModel):
    article: ArticleOut
    snippet: str
    highlights: list[str]
    match_source: Literal["title", "summary", "body"]
    score: float


class ArticleSearchOut(BaseModel):
    query: str
    mode: Literal["hybrid", "lexical"]
    total: int
    has_more: bool
    items: list[ArticleSearchItem]


class TranslationBlock(BaseModel):
    index: int
    source_text: str
    translated_text: str | None


class TranslationOut(BaseModel):
    lang: Literal["zh-CN"]
    status: Literal["done", "partial", "failed", "pending"]
    model: str | None = None
    blocks: list[TranslationBlock]


class ArticleDetail(ArticleOut):
    ai_summary_html: str | None = None
    content_html_zh: str | None = None
    translation: TranslationOut | None = None
    generation_model: str | None = None
    content_html: str | None
    content_text: str | None
    content_source: Literal["feed", "web", "none"]


class StateOut(BaseModel):
    article_id: str
    is_read: bool
    is_starred: bool
    updated_at: datetime


class ProblemOut(BaseModel):
    type: str
    title: str
    status: int
    detail: str
    instance: str
    code: str
    request_id: str
