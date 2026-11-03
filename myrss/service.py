import base64
import hashlib
import json
from datetime import UTC, datetime, timedelta
from urllib.parse import urlsplit, urlunsplit
from zoneinfo import ZoneInfo

from defusedxml.ElementTree import fromstring
from sqlalchemy import func, select
from sqlalchemy.dialects.postgresql import insert

from myrss.config import settings
from myrss.errors import Problem
from myrss.models import (
    Feed,
    FeedTask,
    Group,
    Idempotency,
    Job,
    JobItem,
    Subscription,
    User,
    UserSettings,
    now,
    uid,
)

TERMINAL = {"succeeded", "partial_failed", "failed"}


def normalize_url(value):
    try:
        p = urlsplit(value.strip())
        if p.scheme not in {"http", "https"} or not p.hostname or p.username or p.password:
            raise ValueError()
        host = p.hostname.encode("idna").decode().lower()
        if any(c.isspace() or ord(c) < 32 for c in value) or len(value) > 4096:
            raise ValueError()
        port = p.port
        if port is not None and port not in {80, 443}:
            raise ValueError()
        host = f"[{host}]" if ":" in host else host
        if port and (p.scheme, port) not in {("http", 80), ("https", 443)}:
            host += f":{port}"
        return urlunsplit((p.scheme, host, p.path or "/", p.query, ""))
    except (ValueError, UnicodeError):
        raise Problem(
            422, "invalid_feed_url", "需要有效的 HTTP(S) 订阅地址，端口限 80 / 443"
        ) from None


def lock_owner(db, owner):
    db.scalar(select(User).where(User.id == owner).with_for_update())


def owned(db, model, ident, owner):
    value = db.get(model, ident)
    if not value or value.owner_id != owner:
        raise Problem(404, "not_found", "资源不存在")
    return value


def preferences(db, owner):
    value = db.get(UserSettings, owner)
    if not value:
        value = UserSettings(owner_id=owner)
        db.add(value)
        db.flush()
    return value


def next_refresh(config, after=None):
    after = after or now()
    zone = ZoneInfo(config.timezone)
    local = after.astimezone(zone)
    hour, minute = map(int, config.daily_refresh_time.split(":"))
    date = local.date()
    if (local.hour, local.minute) >= (hour, minute):
        date += timedelta(days=1)
    while True:
        candidate = datetime(date.year, date.month, date.day, hour, minute, tzinfo=zone)
        result = candidate.astimezone(UTC)
        # If wall time does not exist, select the first valid minute after the gap.
        if result.astimezone(zone).replace(tzinfo=None) != candidate.replace(tzinfo=None):
            while (result - timedelta(minutes=1)).astimezone(zone).replace(
                tzinfo=None
            ) >= candidate.replace(tzinfo=None):
                result -= timedelta(minutes=1)
        if result > after:
            return result
        date += timedelta(days=1)


def parse_opml(content):
    if len(content) > 5 * 1024 * 1024:
        raise Problem(413, "file_too_large", "OPML 文件不能超过 5 MiB")
    try:
        root = fromstring(content, forbid_dtd=True)
    except Exception:
        raise Problem(422, "invalid_opml", "OPML XML 无效或包含不允许的实体") from None
    if root.tag != "opml" or root.find("body") is None:
        raise Problem(422, "invalid_opml", "缺少 opml / body 元素")
    entries = []

    def walk(node, path):
        for child in node.findall("outline"):
            name = (child.get("text") or child.get("title") or "未命名").strip()[:200] or "未命名"
            if child.get("xmlUrl") is not None:
                entries.append({"url": child.get("xmlUrl"), "title": name, "groups": path})
                if len(entries) > 1000:
                    raise Problem(422, "too_many_feeds", "最多接受 1,000 个订阅条目")
            else:
                if len(path) >= 10:
                    raise Problem(422, "groups_too_deep", "分组最多 10 层")
                walk(child, path + [name])

    walk(root.find("body"), [])
    if not entries:
        raise Problem(422, "empty_opml", "没有订阅条目")
    return entries


def add_subscription(db, owner, url, title, group_id):
    url = normalize_url(url)
    stmt = insert(Feed).values(id=uid(), feed_url=url, refresh_status="never_fetched")
    db.execute(stmt.on_conflict_do_nothing(index_elements=["feed_url"]))
    feed = db.scalar(select(Feed).where(Feed.feed_url == url))
    existing = db.scalar(
        select(Subscription).where(Subscription.owner_id == owner, Subscription.feed_id == feed.id)
    )
    if existing:
        return existing, False
    config = preferences(db, owner)
    value = Subscription(
        owner_id=owner,
        feed_id=feed.id,
        group_id=group_id,
        display_title=title or (feed.title if feed.collection_mode == "browser" else None) or url,
        next_refresh_at=next_refresh(config),
    )
    db.add(value)
    db.flush()
    return value, True


def refresh_job(db, owner, subscriptions, trigger="manual"):
    job = Job(owner_id=owner, type="refresh", trigger=trigger)
    db.add(job)
    db.flush()
    for sub in subscriptions:
        # Serialize shared feed task creation, including different owners.
        feed = db.scalar(select(Feed).where(Feed.id == sub.feed_id).with_for_update())
        if feed.collection_mode == "browser" and not settings().browser_worker_enabled:
            db.add(
                JobItem(
                    job_id=job.id,
                    subscription_id=sub.id,
                    status="failed",
                    error={
                        "code": "browser_worker_unavailable",
                        "message": "浏览器采集服务尚未启用",
                    },
                )
            )
            continue
        task = db.scalar(
            select(FeedTask).where(
                FeedTask.feed_id == sub.feed_id, FeedTask.status.in_(["queued", "running"])
            )
        )
        if not task:
            task = FeedTask(
                feed_id=sub.feed_id, available_at=max(now(), feed.cooldown_until or now())
            )
            db.add(task)
            db.flush()
        db.add(JobItem(job_id=job.id, subscription_id=sub.id, task_id=task.id))
    db.flush()
    return job


def import_job(db, job):
    lock_owner(db, job.owner_id)
    result = {"created": 0, "existing": 0, "duplicates": 0, "invalid": 0}
    seen = set()
    new_subs = []
    group_count = db.scalar(
        select(func.count()).select_from(Group).where(Group.owner_id == job.owner_id)
    )
    for index, entry in enumerate(job.payload):
        item = JobItem(job_id=job.id, source_index=index, status="succeeded")
        db.add(item)
        try:
            url = normalize_url(entry["url"])
        except Problem as exc:
            result["invalid"] += 1
            item.status, item.outcome = "failed", "invalid"
            item.error = {"code": exc.code, "message": exc.detail}
            continue
        if url in seen:
            result["duplicates"] += 1
            item.outcome = "duplicate"
            continue
        seen.add(url)
        parent = None
        for name in entry["groups"]:
            group = db.scalar(
                select(Group).where(
                    Group.owner_id == job.owner_id, Group.parent_id == parent, Group.name == name
                )
            )
            if not group:
                group_count += 1
                if group_count > 1000:
                    raise Problem(422, "too_many_groups", "导入后分组不能超过 1,000 个")
                group = Group(owner_id=job.owner_id, parent_id=parent, name=name)
                db.add(group)
                db.flush()
            parent = group.id
        sub, created = add_subscription(db, job.owner_id, url, entry["title"], parent)
        item.subscription_id = sub.id
        item.outcome = "created" if created else "existing"
        result[item.outcome] += 1
        if created:
            new_subs.append(sub)
    result["refresh_job_id"] = (
        refresh_job(db, job.owner_id, sorted(new_subs, key=lambda s: s.feed_id), "import").id
        if new_subs
        else None
    )
    job.result = result
    job.status = (
        "failed"
        if result["invalid"] == len(job.payload)
        else "partial_failed"
        if result["invalid"]
        else "succeeded"
    )
    job.started_at = job.finished_at = now()
    job.payload = None


def job_ref(job):
    return {"id": job.id, "type": job.type, "status": job.status, "poll_after_seconds": 2}


def idempotent(db, owner, path, key, content, create):
    lock_owner(db, owner)
    fingerprint = hashlib.sha256(content).hexdigest()
    if key is not None:
        if not 1 <= len(key) <= 128:
            raise Problem(422, "invalid_idempotency_key", "幂等键长度必须为 1–128")
        saved = db.scalar(
            select(Idempotency).where(
                Idempotency.owner_id == owner, Idempotency.path == path, Idempotency.key == key
            )
        )
        if saved and saved.created_at < now() - timedelta(hours=24):
            db.delete(saved)
            db.flush()
            saved = None
        if saved:
            if saved.fingerprint != fingerprint:
                raise Problem(409, "idempotency_conflict", "同一幂等键不能用于不同请求")
            return saved.response
    result = job_ref(create())
    if key is not None:
        db.add(
            Idempotency(
                owner_id=owner, path=path, key=key, fingerprint=fingerprint, response=result
            )
        )
    return result


def cursor_encode(binding, last):
    return base64.urlsafe_b64encode(
        json.dumps({"binding": binding, "last": last}, sort_keys=True).encode()
    ).decode()


def cursor_decode(value, binding):
    if value is None:
        return None
    try:
        if len(value) > 8192:
            raise ValueError()
        payload = json.loads(base64.b64decode(value, altchars=b"-_", validate=True))
        if payload["binding"] != binding:
            raise ValueError()
        return payload["last"]
    except (ValueError, KeyError, TypeError):
        raise Problem(400, "invalid_cursor", "分页游标无效，修改筛选条件后请重新查询") from None


def page(db, stmt, model, limit, cursor, binding, serialize):
    last = cursor_decode(cursor, binding)
    if last is not None:
        if not isinstance(last, str):
            raise Problem(400, "invalid_cursor", "分页游标无效")
        stmt = stmt.where(model.id > last)
    values = list(db.scalars(stmt.order_by(model.id).limit(limit + 1)))
    return {
        "items": [serialize(v) for v in values[:limit]],
        "next_cursor": cursor_encode(binding, values[limit - 1].id)
        if len(values) > limit
        else None,
    }
