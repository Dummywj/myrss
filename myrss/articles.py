from datetime import datetime

from fastapi import APIRouter
from pydantic import StrictBool, model_validator
from sqlalchemy import and_, func, or_, select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import load_only

from myrss.auth import DB, Owner
from myrss.display import CONTENT_LABELS
from myrss.errors import Problem
from myrss.models import (
    COLUMN_LESSON_CONTENT_TYPE,
    Article,
    ArticleFeed,
    ArticleReadingPosition,
    ArticleState,
    Group,
    Subscription,
    now,
    uid,
)
from myrss.routes import Limit, Write
from myrss.schemas import (
    ArticleDetail,
    ArticleOut,
    Page,
    ReadingPositionOut,
    ReadingPositionPut,
    StateOut,
)
from myrss.service import cursor_decode, cursor_encode, lock_owner, owned

router = APIRouter(prefix="/api/v1")
ARTICLE_JSON_FIELDS = (
    "id",
    "feed_id",
    "title",
    "title_zh",
    "summary_zh",
    "url",
    "author",
    "published_at",
    "first_seen_at",
    "cover_image_url",
    "media_kind",
    "platform",
    "content_type",
    "content_extent",
    "fulltext_error",
)
SUMMARY_BODY_LIMIT = 2000


class StatePatch(Write):
    is_read: StrictBool | None = None
    is_starred: StrictBool | None = None

    @model_validator(mode="after")
    def validate_state(self):
        if not self.model_fields_set or any(
            getattr(self, k) is None for k in self.model_fields_set
        ):
            raise ValueError("需要至少一个布尔状态字段")
        return self


def article_query(owner, *, subscription_id=None, group_ids=None):
    # Clients only ever see articles that completed the whole pipeline.
    chosen_subscription = (
        select(func.min(Subscription.id))
        .select_from(Subscription)
        .where(
            Subscription.owner_id == owner,
            or_(
                Subscription.feed_id == Article.feed_id,
                Subscription.feed_id.in_(
                    # Must correlate to the outer article; otherwise this adds
                    # its own articles table and every subscription matches.
                    select(ArticleFeed.feed_id)
                    .where(ArticleFeed.article_id == Article.id)
                    .correlate(Article)
                ),
            ),
        )
        .correlate(Article)
    )
    if subscription_id:
        chosen_subscription = chosen_subscription.where(Subscription.id == subscription_id)
    if group_ids is not None:
        chosen_subscription = chosen_subscription.where(Subscription.group_id.in_(group_ids))
    chosen_subscription = chosen_subscription.scalar_subquery()
    query = (
        select(Article, ArticleState, Subscription, ArticleReadingPosition)
        .outerjoin(
            ArticleState,
            and_(ArticleState.article_id == Article.id, ArticleState.owner_id == owner),
        )
        .outerjoin(
            ArticleReadingPosition,
            and_(
                ArticleReadingPosition.article_id == Article.id,
                ArticleReadingPosition.owner_id == owner,
            ),
        )
        .outerjoin(
            Subscription,
            Subscription.id == chosen_subscription,
        )
        .where(Article.stage == "published")
    )
    if subscription_id or group_ids is not None:
        query = query.where(Subscription.id.is_not(None))
    return query


def summary_uses_body(article):
    from myrss.aggregator import stub

    return (
        article.content_source == "web" and article.content_extent == "full" and stub(article.summary)
    )


def list_summary(article):
    """The source summary shared by list serialization and translation."""
    if summary_uses_body(article):
        return (article.content_text or "")[:SUMMARY_BODY_LIMIT]
    return article.summary


def article_json(row, detail=False, *, summary=None):
    article, state, subscription, reading_position = row
    value = {k: getattr(article, k) for k in ARTICLE_JSON_FIELDS}
    from myrss.zh_spacing import space_zh_text

    if article.content_type != COLUMN_LESSON_CONTENT_TYPE:
        value["title_zh"] = space_zh_text(value["title_zh"])
        value["summary_zh"] = space_zh_text(value["summary_zh"])
    value["summary"] = list_summary(article) if summary is None else summary
    value.update(
        content_type_label=CONTENT_LABELS.get(article.content_type, article.content_type),
        subscription_id=subscription.id if subscription else None,
        is_read=state.is_read if state else False,
        is_starred=state.is_starred if state else False,
        reading_position=reading_position,
    )
    if detail:
        from myrss.translation import detail_translation

        value.update(
            {k: getattr(article, k) for k in ("content_html", "content_text", "content_source")}
        )
        value.update(detail_translation(article))
        value["ai_summary_html"] = article.ai_summary_html
        if value.get("content_html_zh") and article.ai_summary_html:
            value["content_html_zh"] += ('<section data-ai-summary="1"><h2>Haiku 总结</h2>'
                                         + article.ai_summary_html + "</section>")
    return value


def list_article_json(db, rows):
    fallback_ids = [article.id for article, _, _, _ in rows if summary_uses_body(article)]
    body_summaries = {}
    if fallback_ids:
        # Fetch bounded excerpts only for stubs on the returned page.
        excerpts = db.execute(
            select(Article.id, func.substr(Article.content_text, 1, SUMMARY_BODY_LIMIT)).where(
                Article.id.in_(fallback_ids)
            )
        )
        body_summaries = {article_id: excerpt or "" for article_id, excerpt in excerpts}
    return [
        article_json(row, summary=body_summaries.get(row[0].id, row[0].summary)) for row in rows
    ]


def visible_article(db, owner, ident):
    value = db.execute(
        article_query(owner).where(
            Article.id == ident,
            or_(Subscription.id.is_not(None), ArticleState.is_starred.is_(True)),
        )
    ).first()
    if not value:
        raise Problem(404, "not_found", "文章不存在")
    return value


@router.get("/articles", response_model=Page[ArticleOut])
def articles(
    db: DB,
    owner: Owner,
    limit: Limit = 50,
    cursor: str | None = None,
    subscription_id: str | None = None,
    group_id: str | None = None,
    is_read: bool | None = None,
    is_starred: bool | None = None,
):
    if subscription_id and group_id:
        raise Problem(422, "conflicting_filters", "订阅与分组筛选不能同时使用")
    descendants = None
    if group_id:
        owned(db, Group, group_id, owner)
        groups = list(db.scalars(select(Group).where(Group.owner_id == owner)))
        descendants = {group_id}
        while True:
            expanded = descendants | {g.id for g in groups if g.parent_id in descendants}
            if expanded == descendants:
                break
            descendants = expanded
    stmt = article_query(owner, subscription_id=subscription_id, group_ids=descendants).options(
        load_only(
            *(getattr(Article, field) for field in ARTICLE_JSON_FIELDS),
            Article.summary,
            Article.content_source,
            raiseload=True,
        )
    )
    if is_starred is True:
        stmt = stmt.where(ArticleState.is_starred.is_(True))
    else:
        stmt = stmt.where(Subscription.id.is_not(None))
        if is_starred is False:
            stmt = stmt.where(func.coalesce(ArticleState.is_starred, False).is_(False))
    if is_read is not None:
        stmt = stmt.where(func.coalesce(ArticleState.is_read, False) == is_read)
    if subscription_id:
        owned(db, Subscription, subscription_id, owner)
    binding = [owner, "articles", subscription_id, group_id, is_read, is_starred]
    upper = now()
    if cursor is not None:
        last = cursor_decode(cursor, binding)
        try:
            if last["v"] != 3:
                raise ValueError()
            upper = datetime.fromisoformat(last["upper"])
            published = last["published"]
            time = datetime.fromisoformat(published) if published is not None else None
            if not upper.tzinfo or (time and not time.tzinfo) or not isinstance(last["id"], str):
                raise ValueError()
        except (KeyError, ValueError, TypeError):
            raise Problem(400, "invalid_cursor", "分页游标无效，请刷新列表") from None
        later_time = (
            or_(
                Article.published_at < time,
                Article.published_at.is_(None),
                and_(Article.published_at == time, Article.id > last["id"]),
            )
            if time
            else and_(Article.published_at.is_(None), Article.id > last["id"])
        )
        stmt = stmt.where(later_time)
    stmt = (
        stmt.where(Article.first_seen_at <= upper)
        .order_by(Article.published_at.desc().nulls_last(), Article.id.asc())
        .limit(limit + 1)
    )
    rows = list(db.execute(stmt))
    next_cursor = None
    if len(rows) > limit:
        tail = rows[limit - 1][0]
        next_cursor = cursor_encode(
            binding,
            {
                "v": 3,
                "upper": upper.isoformat(),
                "published": tail.published_at.isoformat() if tail.published_at else None,
                "id": tail.id,
            },
        )
    return {"items": list_article_json(db, rows[:limit]), "next_cursor": next_cursor}


@router.get("/articles/{article_id}", response_model=ArticleDetail)
def article_detail(article_id: str, db: DB, owner: Owner):
    return article_json(visible_article(db, owner, article_id), detail=True)


@router.put(
    "/articles/{article_id}/reading-position",
    response_model=ReadingPositionOut,
)
def put_reading_position(
    article_id: str, body: ReadingPositionPut, db: DB, owner: Owner
):
    lock_owner(db, owner)
    visible_article(db, owner, article_id)
    values = body.model_dump()
    values.update(owner_id=owner, article_id=article_id, id=uid(), updated_at=now())
    stmt = insert(ArticleReadingPosition).values(**values)
    db.execute(
        stmt.on_conflict_do_update(
            index_elements=["owner_id", "article_id"],
            set_={
                key: getattr(stmt.excluded, key)
                for key in (
                    "fraction",
                    "block_index",
                    "block_offset",
                    "block_count",
                    "content_length",
                    "saved_at",
                    "updated_at",
                )
            },
            where=ArticleReadingPosition.saved_at <= stmt.excluded.saved_at,
        )
    )
    db.commit()
    position = db.scalar(
        select(ArticleReadingPosition).where(
            ArticleReadingPosition.owner_id == owner,
            ArticleReadingPosition.article_id == article_id,
        )
    )
    return position


@router.patch("/articles/{article_id}/state", response_model=StateOut)
def patch_state(article_id: str, body: StatePatch, db: DB, owner: Owner):
    lock_owner(db, owner)
    visible_article(db, owner, article_id)
    values = body.model_dump(exclude_unset=True)
    stamp = now()
    stmt = insert(ArticleState).values(
        id=uid(), owner_id=owner, article_id=article_id, updated_at=stamp, **values
    )
    db.execute(
        stmt.on_conflict_do_update(
            index_elements=["owner_id", "article_id"], set_={**values, "updated_at": stamp}
        )
    )
    db.commit()
    state = db.scalar(
        select(ArticleState).where(
            ArticleState.owner_id == owner, ArticleState.article_id == article_id
        )
    )
    return {
        "article_id": article_id,
        "is_read": state.is_read,
        "is_starred": state.is_starred,
        "updated_at": state.updated_at,
    }
