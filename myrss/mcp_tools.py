"""Validated tools. The same models supply MCP input schemas."""

from datetime import UTC, datetime
from typing import Annotated, ClassVar, Literal

from pydantic import BaseModel, ConfigDict, Field, StringConstraints, model_validator
from sqlalchemy import func, select

from myrss.articles import (
    StatePatch,
    article_json,
    article_page,
    filtered_article_query,
    list_article_fields,
    patch_article_states,
    search_page,
    visible_article,
)
from myrss.errors import Problem
from myrss.markdown_export import to_markdown
from myrss.models import Article, ArticleState, Feed, Group, Subscription
from myrss.routes import groups
from myrss.translation import detail_translation

Name = Annotated[str, StringConstraints(strip_whitespace=True, min_length=1)]
METADATA = ("id", "title", "title_zh", "author", "url", "published_at", "is_read", "is_starred")


def subscriptions(db, owner):
    unread = (
        select(func.count())
        .select_from(Article)
        .outerjoin(
            ArticleState, (ArticleState.article_id == Article.id) & (ArticleState.owner_id == owner)
        )
        .where(
            Article.feed_id == Subscription.feed_id,
            Article.stage == "published",
            ArticleState.is_read.is_not(True),
        )
        .scalar_subquery()
    )
    return (
        select(
            Subscription.id,
            Subscription.feed_id,
            Subscription.display_title,
            Feed.feed_url,
            Subscription.group_id,
            Group.name.label("group_name"),
            Subscription.paused,
            unread.label("unread_count"),
            Feed.refresh_status,
            Feed.last_success_at,
        )
        .select_from(Subscription)
        .join(Feed, Feed.id == Subscription.feed_id)
        .outerjoin(Group, (Group.id == Subscription.group_id) & (Group.owner_id == owner))
        .where(Subscription.owner_id == owner)
        .order_by(Subscription.id)
    )


class Tool(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    read_only: ClassVar[bool] = True


class ListGroups(Tool):
    """List subscription groups with direct subscription and unread counts."""

    def run(self, db, owner):
        items = groups(db, owner)["items"]
        by_id = {item["id"]: item for item in items}
        for item in items:
            item.update(subscription_count=0, unread_count=0)
        for sub in db.execute(subscriptions(db, owner)):
            if group := by_id.get(sub.group_id):
                group["subscription_count"] += 1
                group["unread_count"] += sub.unread_count
        return {"items": items}


class GroupFilter(Tool):
    group_id: Name | None = None
    group_name: Name | None = None


class ListSubscriptions(GroupFilter):
    """List subscriptions. Group names match exactly, ignoring case."""

    paused: bool | None = None
    only_with_unread: bool = False

    def run(self, db, owner):
        stmt = subscriptions(db, owner)
        if self.group_id:
            stmt = stmt.where(Subscription.group_id == self.group_id)
        if self.group_name:
            stmt = stmt.where(func.lower(Group.name) == self.group_name.lower())
        if self.paused is not None:
            stmt = stmt.where(Subscription.paused == self.paused)
        return {
            "items": [
                dict(r)
                for r in db.execute(stmt).mappings()
                if not self.only_with_unread or r["unread_count"]
            ]
        }


def resolve(db, owner, model, column, ident, name):
    if not name:
        return ident
    stmt = select(model.id).where(model.owner_id == owner, func.lower(column) == name.lower())
    if ident:
        stmt = stmt.where(model.id == ident)
    ids = list(db.scalars(stmt.limit(2)))
    if len(ids) != 1:
        raise Problem(400, "invalid_filter", "No unique match. Check the name or use an ID.")
    return ids[0]


def sources(db, owner, items):
    ids = {item["subscription_id"] for item in items} - {None}
    if not ids:
        return {}
    stmt = (
        select(Subscription.id, Subscription.display_title, Group.name)
        .outerjoin(Group, (Group.id == Subscription.group_id) & (Group.owner_id == owner))
        .where(Subscription.owner_id == owner, Subscription.id.in_(ids))
    )
    return {ident: (title, group) for ident, title, group in db.execute(stmt)}


class ArticleFilter(GroupFilter):
    subscription_id: Name | None = None
    feed_name: Name | None = None
    is_read: bool | None = None
    is_starred: bool | None = None

    def candidates(self, db, owner, *, search=False):
        group = resolve(db, owner, Group, Group.name, self.group_id, self.group_name)
        sub = resolve(
            db,
            owner,
            Subscription,
            Subscription.display_title,
            self.subscription_id,
            self.feed_name,
        )
        return filtered_article_query(
            db,
            owner,
            subscription_id=sub,
            group_id=group,
            is_read=self.is_read,
            is_starred=self.is_starred,
            include_unsubscribed_stars=search,
        )


class ListArticles(ArticleFilter):
    """List published summaries, newest first. Use since (ISO 8601, UTC default) or days."""

    since: str | None = Field(None, json_schema_extra={"format": "date-time"})
    days: int | None = Field(None, ge=1, le=365000)
    limit: int = Field(20, ge=1, le=50)
    cursor: Name | None = None

    @model_validator(mode="after")
    def check_date(self):
        if self.since is not None:
            datetime.fromisoformat(self.since)
            if self.days:
                raise ValueError("Specify since or days")
        return self

    def run(self, db, owner):
        since = datetime.fromisoformat(self.since) if self.since else None
        if since and not since.tzinfo:
            since = since.replace(tzinfo=UTC)
        stmt = list_article_fields(self.candidates(db, owner))
        binding = [owner, "mcp", self.model_dump(exclude={"cursor", "limit"})]
        page = article_page(db, stmt, binding, self.limit, self.cursor, since=since, days=self.days)
        names = sources(db, owner, page["items"])
        fields = (*METADATA, "subscription_id", "summary_zh", "summary", "content_type_label")
        items = []
        for item in page["items"]:
            title, group = names.get(item["subscription_id"], (None, None))
            value = {key: item[key] for key in fields}
            for key in ("summary", "summary_zh"):
                if value[key]:
                    value[key] = value[key][:2000]
            items.append(dict(value, subscription_title=title, group_name=group))
        return {"items": items, "total_returned": len(items), "next_cursor": page["next_cursor"]}


class SearchArticles(ArticleFilter):
    """Rank published articles using hybrid search with lexical fallback."""

    query: Name = Field(max_length=200)
    limit: int = Field(10, ge=1, le=30)

    def run(self, db, owner):
        page = search_page(db, self.candidates(db, owner, search=True), self.query, self.limit)
        names = sources(db, owner, [hit["article"] for hit in page["items"]])
        items = []
        for hit in page["items"]:
            item = hit["article"]
            title, _ = names.get(item["subscription_id"], (None, None))
            value = {key: item[key] for key in METADATA}
            items.append(
                dict(
                    value,
                    subscription_title=title,
                    snippet=hit["snippet"],
                    summary_zh=(item["summary_zh"] or "")[:2000] or None,
                    score=hit["score"],
                    search_mode=page["mode"],
                )
            )
        return {"items": items, "search_mode": page["mode"], "total": page["total"]}


class GetArticle(Tool):
    """Read Markdown with Chinese fallback to original. Continue at next_offset if truncated."""

    article_id: Name
    language: Literal["zh", "original", "both"] = "zh"
    include_ai_summary: bool = True
    offset: int = Field(0, ge=0)
    max_chars: int = Field(20000, description="Clamped to 1000–50000 characters")

    def run(self, db, owner):
        row = visible_article(db, owner, self.article_id)
        article = row[0]
        item = article_json(row)
        title, group = sources(db, owner, [item]).get(item["subscription_id"], (None, None))
        zh = to_markdown(detail_translation(article)["content_html_zh"])
        language = self.language if zh else "original"
        if language == "zh":
            body = zh
        else:
            body = to_markdown(article.content_html, article.content_text)
            if language == "both":
                body = f"## 中文\n\n{zh}\n\n## Original\n\n{body}"
        end = self.offset + min(50000, max(1000, self.max_chars))
        summary = to_markdown(article.ai_summary_html) if self.include_ai_summary else None
        return {
            **{key: item[key] for key in METADATA},
            "subscription_title": title,
            "group_name": group,
            "language_returned": language,
            "has_translation": bool(zh),
            "ai_summary_markdown": summary or None,
            "content_markdown": body[self.offset : end],
            "total_chars": len(body),
            "offset": self.offset,
            "truncated": end < len(body),
            "next_offset": end if end < len(body) else None,
        }


class MarkArticlesRead(Tool):
    """Mark visible articles read (or unread with is_read=false), preserving stars atomically."""

    read_only = False
    article_ids: Annotated[list[Name], Field(min_length=1, max_length=50)]
    is_read: bool = True

    def run(self, db, owner):
        items = patch_article_states(db, owner, self.article_ids, StatePatch(is_read=self.is_read))
        return {"updated_count": len(items), "is_read": self.is_read, "items": items}


TOOLS = {
    "list_groups": ListGroups,
    "list_subscriptions": ListSubscriptions,
    "list_articles": ListArticles,
    "search_articles": SearchArticles,
    "get_article": GetArticle,
    "mark_articles_read": MarkArticlesRead,
}
