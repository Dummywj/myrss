from datetime import datetime

from fastapi import APIRouter
from pydantic import StrictBool, model_validator
from sqlalchemy import and_, func, or_, select, tuple_
from sqlalchemy.dialects.postgresql import insert

from myrss.auth import DB, Owner
from myrss.errors import Problem
from myrss.models import Article, ArticleState, Group, Subscription, now, uid
from myrss.routes import Limit, Write
from myrss.schemas import ArticleDetail, ArticleOut, Page, StateOut
from myrss.service import cursor_decode, cursor_encode, lock_owner, owned

router = APIRouter(prefix="/api/v1")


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


def article_query(owner):
    return (
        select(Article, ArticleState, Subscription)
        .outerjoin(
            ArticleState,
            and_(ArticleState.article_id == Article.id, ArticleState.owner_id == owner),
        )
        .outerjoin(
            Subscription,
            and_(Subscription.feed_id == Article.feed_id, Subscription.owner_id == owner),
        )
    )


def article_json(row, detail=False):
    article, state, subscription = row
    value = {
        k: getattr(article, k)
        for k in (
            "id",
            "feed_id",
            "title",
            "url",
            "author",
            "published_at",
            "first_seen_at",
            "summary",
        )
    }
    value.update(
        subscription_id=subscription.id if subscription else None,
        is_read=state.is_read if state else False,
        is_starred=state.is_starred if state else False,
    )
    if detail:
        value.update(
            {k: getattr(article, k) for k in ("content_html", "content_text", "content_source")}
        )
    return value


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
    stmt = article_query(owner)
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
        stmt = stmt.where(Subscription.id == subscription_id)
    if group_id:
        owned(db, Group, group_id, owner)
        groups = list(db.scalars(select(Group).where(Group.owner_id == owner)))
        descendants = {group_id}
        while True:
            expanded = descendants | {g.id for g in groups if g.parent_id in descendants}
            if expanded == descendants:
                break
            descendants = expanded
        stmt = stmt.where(Subscription.group_id.in_(descendants))
    binding = [owner, "articles", subscription_id, group_id, is_read, is_starred]
    last = cursor_decode(cursor, binding)
    upper = now()
    if last is not None:
        try:
            upper = datetime.fromisoformat(last["upper"])
            time = datetime.fromisoformat(last["time"])
            if not upper.tzinfo or not time.tzinfo or not isinstance(last["id"], str):
                raise ValueError()
        except (KeyError, ValueError, TypeError):
            raise Problem(400, "invalid_cursor", "分页游标无效") from None
        stmt = stmt.where(tuple_(Article.first_seen_at, Article.id) < tuple_(time, last["id"]))
    stmt = (
        stmt.where(Article.first_seen_at <= upper)
        .order_by(Article.first_seen_at.desc(), Article.id.desc())
        .limit(limit + 1)
    )
    rows = list(db.execute(stmt))
    next_cursor = None
    if len(rows) > limit:
        tail = rows[limit - 1][0]
        next_cursor = cursor_encode(
            binding,
            {"upper": upper.isoformat(), "time": tail.first_seen_at.isoformat(), "id": tail.id},
        )
    return {"items": [article_json(row) for row in rows[:limit]], "next_cursor": next_cursor}


@router.get("/articles/{article_id}", response_model=ArticleDetail)
def article_detail(article_id: str, db: DB, owner: Owner):
    return article_json(visible_article(db, owner, article_id), detail=True)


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
