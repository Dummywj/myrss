from datetime import datetime, timedelta
from typing import Annotated, Literal

from fastapi import APIRouter, Query
from pydantic import StrictBool, StringConstraints, model_validator
from sqlalchemy import and_, func, or_, select, true
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import aliased, load_only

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
    ArticleSearchOut,
    Page,
    ReadingPositionOut,
    ReadingPositionPut,
    StateOut,
)
from myrss.service import cursor_decode, cursor_encode, lock_owner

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
    # Express membership as one set, including older articles with only a primary feed.
    feed_ids = select(Article.feed_id).correlate(Article).union_all(
        select(ArticleFeed.feed_id).where(ArticleFeed.article_id == Article.id).correlate(Article)
    )
    chosen_subscription = (
        select(Subscription)
        .where(
            Subscription.owner_id == owner,
            Subscription.feed_id.in_(feed_ids),
        )
        .correlate(Article)
    )
    if subscription_id:
        chosen_subscription = chosen_subscription.where(Subscription.id == subscription_id)
    if group_ids is not None:
        chosen_subscription = chosen_subscription.where(Subscription.group_id.in_(group_ids))
    chosen_subscription = chosen_subscription.order_by(Subscription.id).limit(1).lateral()
    subscription = aliased(Subscription, chosen_subscription)
    query = (
        select(Article, ArticleState, subscription, ArticleReadingPosition)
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
        .outerjoin(chosen_subscription, true())
        .where(Article.stage == "published")
    )
    if subscription_id or group_ids is not None:
        query = query.where(subscription.id.is_not(None))
    return query, subscription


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
            {
                k: getattr(article, k)
                for k in ("content_html", "content_text", "content_source", "generation_model")
            }
        )
        value.update(detail_translation(article))
        value["ai_summary_html"] = article.ai_summary_html
        if value.get("content_html_zh") and article.ai_summary_html:
            value["content_html_zh"] += ('<section data-ai-summary="1"><h2>AI 总结</h2>'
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
    query, subscription = article_query(owner)
    value = db.execute(
        query.where(
            Article.id == ident,
            or_(subscription.id.is_not(None), ArticleState.is_starred.is_(True)),
        )
    ).first()
    if not value:
        raise Problem(404, "not_found", "文章不存在")
    return value


def filtered_article_query(
    db, owner, *, subscription_id, group_id, is_read, is_starred, include_unsubscribed_stars=False,
):
    descendants = None
    if group_id:
        groups = list(db.scalars(select(Group).where(Group.owner_id == owner)))
        if not any(g.id == group_id for g in groups):
            raise Problem(404, "not_found", "资源不存在")
        descendants = {group_id}
        while True:
            expanded = descendants | {g.id for g in groups if g.parent_id in descendants}
            if expanded == descendants:
                break
            descendants = expanded
    stmt, subscription = article_query(owner, subscription_id=subscription_id, group_ids=descendants)
    if is_starred is True:
        stmt = stmt.where(ArticleState.is_starred.is_(True))
    elif is_starred is None and include_unsubscribed_stars:
        stmt = stmt.where(or_(subscription.id.is_not(None), ArticleState.is_starred.is_(True)))
    else:
        stmt = stmt.where(subscription.id.is_not(None))
        if is_starred is False:
            stmt = stmt.where(func.coalesce(ArticleState.is_starred, False).is_(False))
    if is_read is not None:
        stmt = stmt.where(func.coalesce(ArticleState.is_read, False) == is_read)
    if subscription_id and not db.scalar(select(Subscription.id).where(
        Subscription.owner_id == owner, Subscription.id == subscription_id
    )):
        raise Problem(404, "not_found", "资源不存在")
    return stmt


def list_article_fields(stmt):
    return stmt.options(load_only(
        *(getattr(Article, field) for field in ARTICLE_JSON_FIELDS),
        Article.summary,
        Article.content_source,
        raiseload=True,
    ))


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
    stmt = list_article_fields(filtered_article_query(
        db, owner, subscription_id=subscription_id, group_id=group_id,
        is_read=is_read, is_starred=is_starred,
    ))
    binding = [owner, "articles", subscription_id, group_id, is_read, is_starred]
    return article_page(db, stmt, binding, limit, cursor)


def article_page(db, stmt, binding, limit, cursor, *, since=None, days=None):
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
    if days:
        try:
            since = upper - timedelta(days=days)
        except OverflowError:
            raise Problem(400, "invalid_cursor", "分页游标无效") from None
    if since:
        stmt = stmt.where(func.coalesce(Article.published_at, Article.first_seen_at) >= since)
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


@router.get("/articles/search", response_model=ArticleSearchOut)
def search_articles(
    db: DB,
    owner: Owner,
    q: Annotated[str, StringConstraints(strip_whitespace=True), Query(min_length=1, max_length=200)],
    limit: Annotated[int, Query(ge=1, le=50)] = 20,
    offset: Annotated[int, Query(ge=0)] = 0,
    subscription_id: str | None = None,
    group_id: str | None = None,
    is_read: bool | None = None,
    is_starred: bool | None = None,
    sort: Literal["relevance", "latest"] = "relevance",
):
    if subscription_id and group_id:
        raise Problem(422, "conflicting_filters", "订阅与分组筛选不能同时使用")
    candidates = filtered_article_query(
        db, owner, subscription_id=subscription_id, group_id=group_id,
        is_read=is_read, is_starred=is_starred, include_unsubscribed_stars=True,
    )
    return search_page(db, candidates, q, limit, offset, sort)


def search_page(db, candidates, q, limit, offset=0, sort="relevance"):
    from myrss.search import rank_articles

    mode, total, hits = rank_articles(db, candidates, q, limit=limit, offset=offset, sort=sort)
    rows = list(db.execute(list_article_fields(candidates).where(
        Article.id.in_([hit.article_id for hit in hits])
    ))) if hits else []
    articles_by_id = {value["id"]: value for value in list_article_json(db, rows)}
    items = [
        {
            "article": articles_by_id[hit.article_id],
            "snippet": hit.snippet,
            "highlights": hit.highlights,
            "match_source": hit.match_source,
            "score": hit.score,
        }
        for hit in hits if hit.article_id in articles_by_id
    ]
    return {"query": q, "mode": mode, "total": total, "has_more": offset + limit < total, "items": items}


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


def patch_article_states(db, owner, article_ids: list[str], body: StatePatch):
    lock_owner(db, owner)
    ids = list(dict.fromkeys(article_ids))
    for article_id in ids:
        visible_article(db, owner, article_id)

    values = body.model_dump(exclude_unset=True)
    stamp = now()
    stmt = (
        insert(ArticleState)
        .values([
            dict(id=uid(), owner_id=owner, article_id=ident, updated_at=stamp, **values)
            for ident in ids
        ])
        .on_conflict_do_update(
            index_elements=["owner_id", "article_id"], set_={**values, "updated_at": stamp}
        )
        .returning(
            ArticleState.article_id,
            ArticleState.is_read,
            ArticleState.is_starred,
            ArticleState.updated_at,
        )
    )
    states = {row["article_id"]: dict(row) for row in db.execute(stmt).mappings()}
    items = [states[ident] for ident in ids]
    db.commit()
    return items


@router.patch("/articles/{article_id}/state", response_model=StateOut)
def patch_state(article_id: str, body: StatePatch, db: DB, owner: Owner):
    return patch_article_states(db, owner, [article_id], body)[0]
