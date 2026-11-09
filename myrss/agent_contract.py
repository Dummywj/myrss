"""Versioned browser-agent messages; this module does not execute or sandbox an agent."""

import ipaddress
import json
from datetime import datetime
from typing import Annotated, Literal
from urllib.parse import urlsplit

from pydantic import BaseModel, ConfigDict, Field, StrictInt, field_validator, model_validator


def http_url(value: str) -> str:
    """Syntactic and literal-address checks only. DNS / network enforcement is separate."""
    try:
        parts = urlsplit(value)
        if (
            parts.scheme not in {"http", "https"}
            or not parts.hostname
            or parts.username is not None
            or parts.password is not None
            or parts.port not in {None, 80, 443}
            or any(c.isspace() or ord(c) < 32 for c in value)
        ):
            raise ValueError()
        try:
            address = ipaddress.ip_address(parts.hostname)
        except ValueError:
            address = None
        if address and (not address.is_global or address.is_multicast):
            raise ValueError()
    except ValueError:
        raise ValueError(
            "Expected an absolute HTTP(S) URL without credentials or private IP"
        ) from None
    return value


class Contract(BaseModel):
    model_config = ConfigDict(extra="forbid", str_max_length=100_000)


class Policy(Contract):
    scope: Literal["single_page"] = "single_page"
    max_items: Annotated[StrictInt, Field(ge=1, le=100)] = 50
    max_actions: Annotated[StrictInt, Field(ge=1, le=100)] = 40
    max_scrolls: Annotated[StrictInt, Field(ge=0, le=10)] = 5
    max_duration_seconds: Annotated[StrictInt, Field(ge=10, le=600)] = 180
    max_output_bytes: Annotated[StrictInt, Field(ge=1024, le=2_097_152)] = 2_097_152


class BrowserTask(Contract):
    schema_version: Literal["1.0"]
    task_id: Annotated[str, Field(min_length=1, max_length=100)]
    target_url: Annotated[str, Field(max_length=4096)]
    tool_instructions: Annotated[str, Field(min_length=1, max_length=30_000)]
    policy: Policy
    watermark: datetime | None = None
    known_urls: Annotated[list[str], Field(max_length=2000)] = []
    backfill_urls: Annotated[list[str], Field(max_length=100)] = []

    _url = field_validator("target_url")(http_url)


class TextBlock(Contract):
    type: Literal["text"]
    text: Annotated[str, Field(min_length=1)]


class MediaBlock(Contract):
    type: Literal["media"]
    asset_id: Annotated[str, Field(min_length=1, max_length=100)]
    alt: str | None
    caption: str | None


Block = Annotated[TextBlock | MediaBlock, Field(discriminator="type")]


class Asset(Contract):
    id: Annotated[str, Field(min_length=1, max_length=100)]
    kind: Literal["image", "video", "audio", "file"]
    url: Annotated[str, Field(max_length=8192)]
    mime_type: Annotated[str, Field(max_length=200)] | None
    width: Annotated[StrictInt, Field(gt=0, le=100_000)] | None
    height: Annotated[StrictInt, Field(gt=0, le=100_000)] | None
    access: Literal["public", "session_required", "signed", "unknown"]
    evidence_ids: Annotated[list[str], Field(min_length=1, max_length=20)]

    _url = field_validator("url")(http_url)


class ContentItem(Contract):
    id: Annotated[str, Field(min_length=1, max_length=100)]
    url: Annotated[str, Field(max_length=4096)]
    title: str | None
    author: str | None
    published_at: datetime | None
    introduction: Annotated[str, Field(max_length=4000)] | None = None
    introduction_kind: Literal["generated", "video_description"] | None = None
    published_evidence: Annotated[str, Field(max_length=200)] | None = None
    cover_image_url: Annotated[str, Field(max_length=8192)] | None = None
    activity_label: Annotated[str, Field(max_length=200)] | None = None
    content_type: Annotated[str, Field(max_length=64)] | None = None
    content_extent: Literal["full", "summary", "none"]
    blocks: Annotated[list[Block], Field(max_length=1000)]
    evidence_ids: Annotated[list[str], Field(min_length=1, max_length=20)]

    _url = field_validator("url")(http_url)

    @field_validator("cover_image_url")
    @classmethod
    def cover_url(cls, value):
        return http_url(value) if value is not None else None

    @field_validator("published_at", mode="before")
    @classmethod
    def explicit_date(cls, value):
        if value is not None and not isinstance(value, str | datetime):
            raise ValueError("Use an explicit timestamp string, or null when unknown")
        return value

    @field_validator("published_at")
    @classmethod
    def aware_date(cls, value):
        if value is not None and value.tzinfo is None:
            raise ValueError("Published time needs an explicit timezone; use null if unknown")
        return value

    @model_validator(mode="after")
    def content_matches_extent(self):
        if (self.content_extent == "none") != (not self.blocks):
            raise ValueError("none means link only; full / summary require content blocks")
        return self

    def plain_text(self):
        return "\n\n".join(block.text for block in self.blocks if isinstance(block, TextBlock))


class AgentIssue(Contract):
    code: Literal[
        "login_required",
        "challenge",
        "navigation_blocked",
        "budget_exceeded",
        "extraction_incomplete",
        "unsupported_media",
        "browser_unavailable",
        "tool_error",
    ]
    message: Annotated[str, Field(min_length=1, max_length=1000)]
    item_id: str | None


class BrowserResult(Contract):
    schema_version: Literal["1.0"]
    task_id: Annotated[str, Field(min_length=1, max_length=100)]
    target_url: Annotated[str, Field(max_length=4096)]
    final_url: Annotated[str, Field(max_length=4096)] | None
    page_title: str | None
    source_author: Annotated[str, Field(max_length=200)] | None = None
    page_type: Literal["detail", "list", "unknown"]
    page_evidence_ids: Annotated[list[str], Field(max_length=20)]
    status: Literal["succeeded", "partial", "requires_login", "requires_attention", "failed"]
    stop_reason: Literal[
        "completed",
        "budget_exceeded",
        "login_required",
        "challenge",
        "navigation_blocked",
        "tool_error",
    ]
    items: Annotated[list[ContentItem], Field(max_length=100)]
    assets: Annotated[list[Asset], Field(max_length=500)]
    issues: Annotated[list[AgentIssue], Field(max_length=100)]

    _target = field_validator("target_url")(http_url)

    @field_validator("final_url")
    @classmethod
    def final_http_url(cls, value):
        return http_url(value) if value is not None else value

    @model_validator(mode="after")
    def coherent_result(self):
        item_ids, asset_ids = [i.id for i in self.items], [a.id for a in self.assets]
        if len(set(item_ids)) != len(item_ids) or len(set(asset_ids)) != len(asset_ids):
            raise ValueError("Item / asset IDs must be unique within the result")
        referenced = {b.asset_id for i in self.items for b in i.blocks if isinstance(b, MediaBlock)}
        if referenced != set(asset_ids):
            raise ValueError("Every media reference must resolve; every asset must be used")
        if any(
            issue.item_id is not None and issue.item_id not in item_ids for issue in self.issues
        ):
            raise ValueError("Issue refers to an unknown item")
        if self.status == "succeeded":
            if self.stop_reason != "completed" or self.issues:
                raise ValueError("Success requires completed extraction without issues")
            if self.page_type == "detail" and any(
                item.content_extent != "full" for item in self.items
            ):
                raise ValueError("Detail extraction with incomplete content must not claim success")
        else:
            if not self.issues:
                raise ValueError("Incomplete results must explain the failure")
            if self.status == "partial" and not self.items:
                raise ValueError("Partial means some usable items were collected")
            if self.status == "requires_login" and self.stop_reason != "login_required":
                raise ValueError("Login state requires login_required stop reason")
            if self.status == "requires_attention" and self.stop_reason not in {
                "challenge",
                "navigation_blocked",
            }:
                raise ValueError("Attention state requires a challenge or blocked navigation")
            if self.status == "failed" and (
                self.items or self.assets or self.stop_reason == "completed"
            ):
                raise ValueError("Failure has no usable content and cannot mean completed")
        if (self.items or self.assets or self.status == "succeeded") and self.final_url is None:
            raise ValueError("Observed content requires a final page URL")
        if (self.items or self.status == "succeeded") and not self.page_evidence_ids:
            raise ValueError("Observed content requires page evidence")
        return self


class ContractViolation(ValueError):
    def __init__(self, code: str, path: str, message: str):
        super().__init__(message)
        self.code, self.path = code, path


class FeedTarget(Contract):
    platform: Annotated[str, Field(min_length=1, max_length=80)]
    creator_id: Annotated[str, Field(min_length=1, max_length=200)]
    url: Annotated[str, Field(max_length=4096)]

    _url = field_validator("url")(http_url)


class FeedLimits(Contract):
    max_items: Annotated[StrictInt, Field(ge=1, le=100)]
    max_pages: Annotated[StrictInt, Field(ge=1, le=100)]
    timeout_seconds: Annotated[StrictInt, Field(ge=10, le=3600)]


class FeedTask(Contract):
    schema_version: Literal["1.0"]
    task_id: Annotated[str, Field(min_length=1, max_length=100)]
    target: FeedTarget
    since: datetime | None
    known_urls: Annotated[list[str], Field(max_length=10000)] = []
    known_item_ids: Annotated[list[str], Field(max_length=10000)] = []
    content_types: Annotated[list[Literal["article", "video", "post", "audio", "other", "activity", "pin", "answer", "column", "upvote"]], Field(min_length=1)]
    limits: FeedLimits

    @field_validator("since")
    @classmethod
    def since_aware(cls, value):
        if value is not None and value.tzinfo is None:
            raise ValueError("since must include timezone")
        return value


class FeedItem(Contract):
    title: Annotated[str, Field(min_length=1, max_length=1000)]
    published_at: datetime
    author: Annotated[str, Field(min_length=1, max_length=300)]
    summary: Annotated[str, Field(max_length=10000)]
    url: Annotated[str, Field(max_length=4096)]
    platform_item_id: Annotated[str, Field(min_length=1, max_length=300)]
    content_type: Literal["article", "video", "post", "audio", "other", "activity", "pin", "answer", "column", "upvote"]
    cover_image_url: Annotated[str, Field(max_length=8192)] | None = None
    content_html: Annotated[str, Field(max_length=100_000)] | None = None
    content_extent: Literal["full", "summary", "none", "unknown"] | None = None

    _url = field_validator("url")(http_url)

    @field_validator("cover_image_url")
    @classmethod
    def cover_url(cls, value):
        return http_url(value) if value is not None else None

    @field_validator("published_at")
    @classmethod
    def published_aware(cls, value):
        if value.tzinfo is None:
            raise ValueError("published_at must include timezone")
        return value


class FeedResult(Contract):
    schema_version: Literal["1.0"]
    task_id: Annotated[str, Field(min_length=1, max_length=100)]
    status: Literal["ok", "partial", "blocked_login", "blocked_captcha", "failed"]
    reason: Annotated[str, Field(max_length=2000)]
    stop_reason: Literal["since_boundary", "limit", "end_of_list"]
    pages_visited: Annotated[StrictInt, Field(ge=0, le=10000)]
    items: Annotated[list[FeedItem], Field(max_length=100)]


def build_feed_tasks(task_id: str, creators: list[FeedTarget], *, since=None, known_urls=(), known_item_ids=(), content_types=("article", "video", "post"), limits=None):
    """Split a multi-creator feed into independently bounded single-target tasks."""
    from uuid import uuid4
    if not creators:
        raise ValueError("At least one creator is required")
    if len({(c.platform, c.creator_id) for c in creators}) != len(creators):
        raise ValueError("Creator targets must be unique")
    limits = limits or FeedLimits(max_items=50, max_pages=10, timeout_seconds=180)
    return [FeedTask(schema_version="1.0", task_id=f"{task_id}_{i}_{uuid4().hex[:8]}", target=creator, since=since, known_urls=list(known_urls), known_item_ids=list(known_item_ids), content_types=list(content_types), limits=limits) for i, creator in enumerate(creators)]


def validate_feed_result(raw: bytes, task: FeedTask) -> FeedResult:
    """Parse the strict agent response and independently enforce boundary/dedup/limits."""
    if len(raw) > 2_097_152:
        raise ContractViolation("output_too_large", "$", "Output exceeds byte budget")
    result = FeedResult.model_validate_json(raw)
    if result.task_id != task.task_id:
        raise ContractViolation("task_mismatch", "$.task_id", "Task id mismatch")
    if len(result.items) > task.limits.max_items or result.pages_visited > task.limits.max_pages:
        raise ContractViolation("limit_exceeded", "$", "Task limits exceeded")
    urls, ids = set(task.known_urls), set(task.known_item_ids)
    seen_urls, seen_ids = set(), set()
    for index, item in enumerate(result.items):
        if task.since and item.published_at <= task.since:
            raise ContractViolation("since_boundary", f"$.items[{index}].published_at", "Item is not newer than since")
        if item.url in urls or item.platform_item_id in ids or item.url in seen_urls or item.platform_item_id in seen_ids:
            raise ContractViolation("duplicate_item", f"$.items[{index}]", "Item is already known or duplicated")
        if item.content_type not in task.content_types:
            raise ContractViolation("content_type", f"$.items[{index}].content_type", "Content type not requested")
        urls.add(item.url)
        ids.add(item.platform_item_id)
        seen_urls.add(item.url)
        seen_ids.add(item.platform_item_id)
    return result


def validate_result(raw: bytes, task: BrowserTask, observed_ids: set[str]) -> BrowserResult:
    """Validate the envelope against the caller's task and recorded tool observations.

    Evidence IDs establish trace references, not that the model copied content faithfully.
    The runner still needs DOM / network reconciliation before publication.
    """
    if len(raw) > task.policy.max_output_bytes:
        raise ContractViolation("output_too_large", "$", "Agent output exceeds the byte budget")

    def unique_object(pairs):
        value = {}
        for key, item in pairs:
            if key in value:
                raise ContractViolation("duplicate_json_key", "$", "Duplicate JSON object key")
            value[key] = item
        return value

    def reject_constant(_):
        raise ContractViolation("invalid_json", "$", "JSON cannot contain NaN or Infinity")

    result = BrowserResult.model_validate(
        json.loads(
            raw.decode("utf-8"), object_pairs_hook=unique_object, parse_constant=reject_constant
        )
    )
    for field in ("task_id", "target_url"):
        if getattr(result, field) != getattr(task, field):
            raise ContractViolation(
                "task_mismatch", f"$.{field}", "Agent response does not match the assigned task"
            )
    if len(result.items) > task.policy.max_items:
        raise ContractViolation("item_limit", "$.items", "Agent exceeded the item limit")

    def origin(url):
        parts = urlsplit(url)
        return (
            parts.scheme,
            parts.hostname.lower(),
            parts.port or (443 if parts.scheme == "https" else 80),
        )

    if result.final_url and origin(result.final_url) != origin(task.target_url):
        raise ContractViolation(
            "origin_mismatch", "$.final_url", "Final page left the assigned origin"
        )
    if not set(result.page_evidence_ids).issubset(observed_ids):
        raise ContractViolation(
            "unknown_evidence",
            "$.page_evidence_ids",
            "Page evidence was not recorded by the runner",
        )
    for collection in ("items", "assets"):
        for index, value in enumerate(getattr(result, collection)):
            if not set(value.evidence_ids).issubset(observed_ids):
                raise ContractViolation(
                    "unknown_evidence",
                    f"$.{collection}[{index}].evidence_ids",
                    "Agent cited an observation that the runner did not record",
                )
    return result
