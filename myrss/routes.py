import json
from datetime import timedelta
from typing import Annotated
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from fastapi import APIRouter, File, Header, Query, Response, UploadFile
from pydantic import BaseModel, ConfigDict, Field, StrictBool, model_validator
from sqlalchemy import func, select

from myrss.auth import DB, Admin, Owner
from myrss.errors import Problem
from myrss.models import (
    Article,
    ArticleState,
    Feed,
    FeedTask,
    Group,
    Job,
    JobItem,
    Subscription,
    now,
)
from myrss.schemas import (
    GroupOut,
    JobItemOut,
    JobOut,
    JobRef,
    Page,
    SettingsOut,
    SubscriptionCreated,
    SubscriptionOut,
)
from myrss.service import (
    TERMINAL,
    add_subscription,
    idempotent,
    lock_owner,
    next_refresh,
    owned,
    page,
    parse_opml,
    preferences,
    refresh_job,
)

router = APIRouter(prefix="/api/v1")
Limit = Annotated[int, Query(ge=1, le=200)]
Name = Annotated[str, Field(min_length=1, max_length=200, pattern=r"\S")]


class Write(BaseModel):
    model_config = ConfigDict(extra="forbid")


class GroupCreate(Write):
    name: Name
    parent_id: str | None = None


class GroupPatch(Write):
    name: Name | None = None
    parent_id: str | None = None

    @model_validator(mode="after")
    def validate_patch(self):
        if not self.model_fields_set or ("name" in self.model_fields_set and self.name is None):
            raise ValueError("需要非空的更新字段")
        return self


class SubscriptionCreate(Write):
    feed_url: str
    display_title: Name | None = None
    group_id: str | None = None
    filter_prompt: str | None = None


class SubscriptionPatch(Write):
    display_title: Name | None = None
    group_id: str | None = None
    paused: StrictBool | None = None
    filter_prompt: str | None = None

    @model_validator(mode="after")
    def validate_patch(self):
        if not self.model_fields_set or any(
            getattr(self, k) is None
            for k in self.model_fields_set - {"group_id", "filter_prompt"}
        ):
            raise ValueError("需要有效的更新字段")
        return self


class RefreshRequest(Write):
    subscription_ids: list[str] | None = Field(default=None, min_length=1, max_length=1000)

    @model_validator(mode="after")
    def validate_ids(self):
        if "subscription_ids" in self.model_fields_set and self.subscription_ids is None:
            raise ValueError("subscription_ids 不能为 null")
        return self


class SettingsPatch(Write):
    refresh_enabled: StrictBool | None = None
    daily_refresh_time: str | None = Field(default=None, pattern=r"^([01]\d|2[0-3]):[0-5]\d$")
    timezone: str | None = None

    @model_validator(mode="after")
    def validate_settings(self):
        if not self.model_fields_set or any(
            getattr(self, k) is None for k in self.model_fields_set
        ):
            raise ValueError("需要有效的更新字段")
        if self.timezone is not None:
            try:
                ZoneInfo(self.timezone)
            except (ZoneInfoNotFoundError, ValueError):
                raise ValueError("无效的 IANA 时区") from None
        return self


MANAGED_GROUP_DETAIL = "系统托管分组不支持修改或删除。"
MANAGED_GROUP_CREATE_DETAIL = "系统托管分组不支持新建子分组。"
MANAGED_SUBSCRIPTION_DETAIL = "系统托管的专栏或汇总订阅固定在默认分组，不能移动。"
MANAGED_GROUP_SUBSCRIPTION_DETAIL = "不能将普通订阅放入系统托管分组。"


def is_managed_group(db, owner_id, group_id):
    return db.scalar(select(managed_group_exists(owner_id, group_id)))


def managed_group_exists(owner_id, group_id):
    return (
        select(Subscription.id)
        .join(Feed, Feed.id == Subscription.feed_id)
        .where(
            Subscription.owner_id == owner_id,
            Subscription.group_id == group_id,
            Feed.collection_mode != "rss",
        )
        .exists()
    )


def group_json(group, managed):
    return {
        "id": group.id,
        "name": group.name,
        "parent_id": group.parent_id,
        "managed": managed,
    }


def check_group_parent(db, owner, group_id, parent_id):
    depth, current = 0, parent_id
    while current:
        if current == group_id:
            raise Problem(409, "group_cycle", "分组不能形成循环")
        current = owned(db, Group, current, owner).parent_id
        depth += 1
        if depth >= 10:
            raise Problem(422, "groups_too_deep", "分组最多 10 层")
    return depth


@router.get("/groups", response_model=Page[GroupOut])
def groups(db: DB, owner: Owner):
    rows = db.execute(
        select(Group, managed_group_exists(owner, Group.id))
        .where(Group.owner_id == owner)
        .order_by(Group.id)
    )
    return {
        "items": [group_json(group, managed) for group, managed in rows],
        "next_cursor": None,
    }


@router.post("/groups", status_code=201, response_model=GroupOut)
def create_group(body: GroupCreate, db: DB, owner: Owner):
    lock_owner(db, owner)
    check_group_parent(db, owner, None, body.parent_id)
    if body.parent_id and is_managed_group(db, owner, body.parent_id):
        raise Problem(409, "managed_group", MANAGED_GROUP_CREATE_DETAIL)
    if db.scalar(select(func.count()).select_from(Group).where(Group.owner_id == owner)) >= 1000:
        raise Problem(422, "too_many_groups", "最多 1,000 个分组")
    group = Group(owner_id=owner, **body.model_dump())
    db.add(group)
    db.commit()
    return group_json(group, managed=False)


@router.patch("/groups/{group_id}", response_model=GroupOut)
def patch_group(group_id: str, body: GroupPatch, db: DB, owner: Owner):
    lock_owner(db, owner)
    group = owned(db, Group, group_id, owner)
    if is_managed_group(db, owner, group.id):
        raise Problem(409, "managed_group", MANAGED_GROUP_DETAIL)
    if "parent_id" in body.model_fields_set:
        depth = check_group_parent(db, owner, group_id, body.parent_id)
        # Moving a subtree must also keep the deepest descendant within the limit.
        children = list(db.scalars(select(Group).where(Group.owner_id == owner)))

        def height(ident):
            return 1 + max((height(g.id) for g in children if g.parent_id == ident), default=0)

        if depth + height(group_id) > 10:
            raise Problem(422, "groups_too_deep", "分组最多 10 层")
    for key, value in body.model_dump(exclude_unset=True).items():
        setattr(group, key, value)
    db.commit()
    return group_json(group, managed=False)


@router.delete("/groups/{group_id}", status_code=204)
def delete_group(group_id: str, db: DB, owner: Owner):
    lock_owner(db, owner)
    group = owned(db, Group, group_id, owner)
    if is_managed_group(db, owner, group.id):
        raise Problem(409, "managed_group", MANAGED_GROUP_DETAIL)
    if db.scalar(select(Group.id).where(Group.parent_id == group_id).limit(1)) or db.scalar(
        select(Subscription.id).where(Subscription.group_id == group_id).limit(1)
    ):
        raise Problem(409, "group_not_empty", "只能删除空分组")
    db.delete(group)
    db.commit()


def subscription_json(db, sub):
    feed = db.get(Feed, sub.feed_id)
    unread = db.scalar(
        select(func.count())
        .select_from(Article)
        .outerjoin(
            ArticleState,
            (ArticleState.article_id == Article.id) & (ArticleState.owner_id == sub.owner_id),
        )
        .where(
            Article.feed_id == sub.feed_id,
            Article.stage == "published",
            func.coalesce(ArticleState.is_read, False).is_(False),
        )
    )
    return {
        "id": sub.id,
        "feed_id": feed.id,
        "feed_url": feed.feed_url,
        "filter_prompt": feed.filter_prompt,
        "display_title": sub.display_title,
        "group_id": sub.group_id,
        "managed": feed.collection_mode != "rss",
        "paused": sub.paused,
        "unread_count": unread,
        "refresh_status": feed.refresh_status,
        "last_attempt_at": feed.last_attempt_at,
        "last_success_at": feed.last_success_at,
        "next_refresh_at": next_refresh(),
        "last_error": feed.last_error,
    }


@router.get("/subscriptions", response_model=Page[SubscriptionOut])
def subscriptions(
    db: DB,
    owner: Owner,
    limit: Limit = 50,
    cursor: str | None = None,
    group_id: str | None = None,
    paused: bool | None = None,
):
    stmt = select(Subscription).where(Subscription.owner_id == owner)
    if group_id:
        owned(db, Group, group_id, owner)
        stmt = stmt.where(Subscription.group_id == group_id)
    if paused is not None:
        stmt = stmt.where(Subscription.paused == paused)
    return page(
        db,
        stmt,
        Subscription,
        limit,
        cursor,
        [owner, "subscriptions", group_id, paused],
        lambda s: subscription_json(db, s),
    )


@router.post("/subscriptions", status_code=201, response_model=SubscriptionCreated)
def create_subscription(body: SubscriptionCreate, db: DB, owner: Owner):
    lock_owner(db, owner)
    if body.group_id:
        owned(db, Group, body.group_id, owner)
    sub, created = add_subscription(db, owner, body.feed_url, body.display_title, body.group_id)
    if (
        body.group_id
        and db.get(Feed, sub.feed_id).collection_mode == "rss"
        and is_managed_group(db, owner, body.group_id)
    ):
        raise Problem(409, "managed_group", MANAGED_GROUP_SUBSCRIPTION_DETAIL)
    if not created:
        raise Problem(409, "subscription_exists", "该订阅已存在", subscription_id=sub.id)
    if "filter_prompt" in body.model_fields_set:
        db.get(Feed, sub.feed_id).filter_prompt = (body.filter_prompt or "").strip() or None
    db.commit()
    return {**subscription_json(db, sub), "initial_refresh_job_id": None}


@router.patch("/subscriptions/{subscription_id}", response_model=SubscriptionOut)
def patch_subscription(subscription_id: str, body: SubscriptionPatch, db: DB, owner: Owner):
    lock_owner(db, owner)
    sub = owned(db, Subscription, subscription_id, owner)
    if "group_id" in body.model_fields_set:
        managed = db.get(Feed, sub.feed_id).collection_mode != "rss"
        if managed and body.group_id != sub.group_id:
            raise Problem(409, "managed_subscription", MANAGED_SUBSCRIPTION_DETAIL)
        if body.group_id:
            owned(db, Group, body.group_id, owner)
            if not managed and is_managed_group(db, owner, body.group_id):
                raise Problem(409, "managed_group", MANAGED_GROUP_SUBSCRIPTION_DETAIL)
    for key, value in body.model_dump(exclude_unset=True).items():
        if key == "filter_prompt":
            db.get(Feed, sub.feed_id).filter_prompt = (value or "").strip() or None
        else:
            setattr(sub, key, value)
    if body.paused is False:
        sub.next_refresh_at = next_refresh(preferences(db, owner))
    db.commit()
    return subscription_json(db, sub)


@router.delete("/subscriptions/{subscription_id}", status_code=204)
def delete_subscription(subscription_id: str, db: DB, owner: Owner):
    lock_owner(db, owner)
    db.delete(owned(db, Subscription, subscription_id, owner))
    db.commit()


@router.post("/imports/opml", status_code=202, response_model=JobRef)
def import_opml(
    db: DB,
    owner: Owner,
    response: Response,
    file: Annotated[UploadFile, File()],
    idempotency_key: Annotated[str | None, Header()] = None,
):
    content = file.file.read(5 * 1024 * 1024 + 1)
    entries = parse_opml(content)

    def create():
        job = Job(owner_id=owner, type="opml_import", trigger="manual", payload=entries)
        db.add(job)
        db.flush()
        return job

    result = idempotent(db, owner, "imports/opml", idempotency_key, content, create)
    db.commit()
    response.headers["Location"] = "/api/v1/jobs/" + result["id"]
    return result


@router.post("/refresh-jobs", status_code=202, response_model=JobRef)
def create_refresh(
    body: RefreshRequest,
    response: Response,
    db: DB,
    owner: Admin,
    idempotency_key: Annotated[str | None, Header()] = None,
):
    def create():
        stmt = select(Subscription).where(Subscription.owner_id == owner)
        if body.subscription_ids is None:
            stmt = stmt.where(Subscription.paused.is_(False))
        else:
            stmt = stmt.where(Subscription.id.in_(body.subscription_ids))
        subs = list(db.scalars(stmt.order_by(Subscription.feed_id)))
        if body.subscription_ids is not None and len(subs) != len(set(body.subscription_ids)):
            raise Problem(404, "not_found", "订阅不存在")
        if not subs:
            raise Problem(409, "no_subscriptions", "没有可刷新的订阅")
        return refresh_job(db, owner, subs)

    result = idempotent(
        db,
        owner,
        "refresh-jobs",
        idempotency_key,
        json.dumps(body.model_dump(), sort_keys=True).encode(),
        create,
    )
    db.commit()
    response.headers["Location"] = "/api/v1/jobs/" + result["id"]
    return result


def visible_job(db, ident, owner):
    job = owned(db, Job, ident, owner)
    if job.created_at < now() - timedelta(days=30):
        raise Problem(404, "not_found", "任务已过期")
    return job


def item_json(db, item):
    task = db.get(FeedTask, item.task_id) if item.task_id else None
    return {
        "id": item.id,
        "subscription_id": item.subscription_id,
        "source_index": item.source_index,
        "status": task.status if task else item.status,
        "outcome": item.outcome,
        "new_articles": task.new_articles if task else 0,
        "error": task.error if task else item.error,
    }


@router.get("/jobs/{job_id}", response_model=JobOut)
def get_job(job_id: str, db: DB, owner: Owner):
    job = visible_job(db, job_id, owner)
    items = [item_json(db, i) for i in db.scalars(select(JobItem).where(JobItem.job_id == job.id))]
    succeeded = sum(i["status"] == "succeeded" for i in items)
    failed = sum(i["status"] == "failed" for i in items)
    return {
        "id": job.id,
        "type": job.type,
        "trigger": job.trigger,
        "status": job.status,
        "progress": {
            "total": len(job.payload) if job.payload is not None else len(items),
            "completed": succeeded + failed,
            "succeeded": succeeded,
            "failed": failed,
        },
        "result": job.result,
        "error": job.error,
        "created_at": job.created_at,
        "started_at": job.started_at,
        "finished_at": job.finished_at,
        "poll_after_seconds": None if job.status in TERMINAL else 2,
    }


@router.get("/jobs/{job_id}/items", response_model=Page[JobItemOut])
def get_items(job_id: str, db: DB, owner: Owner, limit: Limit = 50, cursor: str | None = None):
    visible_job(db, job_id, owner)
    return page(
        db,
        select(JobItem).where(JobItem.job_id == job_id),
        JobItem,
        limit,
        cursor,
        [owner, "job-items", job_id],
        lambda i: item_json(db, i),
    )


@router.get("/settings", response_model=SettingsOut)
def get_settings(db: DB, owner: Owner):
    lock_owner(db, owner)
    value = preferences(db, owner)
    db.commit()
    return {k: getattr(value, k) for k in ("refresh_enabled", "daily_refresh_time", "timezone")}


@router.patch("/settings", response_model=SettingsOut)
def patch_settings(body: SettingsPatch, db: DB, owner: Owner):
    lock_owner(db, owner)
    value = preferences(db, owner)
    for key, field in body.model_dump(exclude_unset=True).items():
        setattr(value, key, field)
    for sub in db.scalars(select(Subscription).where(Subscription.owner_id == owner)):
        sub.next_refresh_at = next_refresh(value)
    db.commit()
    return {k: getattr(value, k) for k in ("refresh_enabled", "daily_refresh_time", "timezone")}
