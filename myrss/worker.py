import logging
import signal
import threading
import time
import uuid

from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session

from myrss.config import settings
from myrss.db import engine
from myrss.models import Feed, Job, Subscription, User, WorkerHeartbeat, now
from myrss.service import import_job, next_refresh, preferences, refresh_job

log = logging.getLogger("myrss.worker")


def heartbeat(worker_id):
    with Session(engine()) as db:
        stmt = insert(WorkerHeartbeat).values(id=worker_id, seen_at=now())
        db.execute(stmt.on_conflict_do_update(index_elements=["id"], set_={"seen_at": now()}))
        db.commit()


def process_import():
    ident = None
    try:
        with Session(engine()) as db:
            job = db.scalar(
                select(Job)
                .where(Job.type == "opml_import", Job.status == "queued")
                .order_by(Job.created_at)
                .with_for_update(skip_locked=True)
                .limit(1)
            )
            if not job:
                return False
            ident = job.id
            import_job(db, job)
            db.commit()
        return True
    except Exception:
        if ident:
            with Session(engine()) as db:
                job = db.scalar(select(Job).where(Job.id == ident).with_for_update())
                if job.status == "queued":
                    job.status = "failed"
                    job.error = {"code": "import_failed", "message": "导入未完成，事务已回滚"}
                    job.payload = None
                    job.finished_at = now()
                db.commit()
        log.error("import_failed job_id=%s", ident)
        return False


def schedule():
    # Owner lock order matches API mutations and prevents settings / schedule races.
    with Session(engine()) as db:
        owners = list(db.scalars(select(User).order_by(User.id).with_for_update(skip_locked=True)))
        for user in owners:
            config = preferences(db, user.id)
            if not config.refresh_enabled:
                continue
            due = list(
                db.scalars(
                    select(Subscription)
                    .join(Feed)
                    .where(
                        Subscription.owner_id == user.id,
                        Subscription.paused.is_(False),
                        Subscription.next_refresh_at <= now(),
                        Feed.collection_mode == "rss",
                    )
                    .order_by(Subscription.feed_id)
                )
            )
            if due:
                refresh_job(db, user.id, due, "scheduled")
                next_time = next_refresh(config)
                for sub in due:
                    sub.next_refresh_at = next_time
        db.commit()


def run():
    from concurrent.futures import ThreadPoolExecutor

    stopped = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stopped.set())
    worker_id = uuid.uuid4().hex
    log.info("worker_started worker_id=%s", worker_id)
    pool = ThreadPoolExecutor(max_workers=5, thread_name_prefix="fetch")
    futures = set()
    last_cleanup = 0
    while not stopped.is_set():
        try:
            heartbeat(worker_id)
            process_import()
            schedule()
            for future in list(futures):
                if future.done():
                    try:
                        future.result()
                    except Exception:
                        log.error("fetch_execution_failed")
                    futures.remove(future)
            while len(futures) < 5:
                task = claim_task()
                if not task:
                    break
                futures.add(pool.submit(execute_task, task))
            summarize()
            if time.monotonic() - last_cleanup > 3600:
                from myrss.maintenance import cleanup

                cleanup()
                last_cleanup = time.monotonic()
        except Exception:
            log.error("worker_tick_failed worker_id=%s", worker_id)
        stopped.wait(settings().worker_poll_seconds)
    log.info("worker_stopped worker_id=%s", worker_id)
    pool.shutdown(wait=True)


def claim_task():
    from datetime import timedelta
    from urllib.parse import urlsplit

    from sqlalchemy import text

    from myrss.models import FeedTask

    with Session(engine(), expire_on_commit=False) as db:
        # Serialize the brief claim decision across workers, not network operations.
        db.execute(text("SELECT pg_advisory_xact_lock(726202611)"))
        expired = list(
            db.scalars(
                select(FeedTask)
                .where(FeedTask.status == "running", FeedTask.lease_until < now())
                .with_for_update()
            )
        )
        for task in expired:
            task.status = "failed" if task.attempts >= 3 else "queued"
            task.error = (
                {"code": "lease_expired", "message": "执行进程中断，租约已过期"}
                if task.status == "failed"
                else None
            )
            task.lease_until = None
            task.generation += 1
            if task.status == "failed":
                feed = db.get(Feed, task.feed_id)
                feed.refresh_status, feed.last_error = "error", task.error
        db.flush()
        active = list(db.scalars(select(Feed).join(FeedTask).where(FeedTask.status == "running")))
        if len(active) >= 5:
            db.commit()
            return None
        hosts = {urlsplit(feed.feed_url).hostname for feed in active}
        candidates = db.scalars(
            select(FeedTask)
            .join(Feed)
            .where(
                FeedTask.status == "queued",
                FeedTask.available_at <= now(),
                Feed.collection_mode == "rss",
            )
            .order_by(FeedTask.available_at)
            .with_for_update(skip_locked=True)
        )
        claimed = None
        for task in candidates:
            feed = db.get(Feed, task.feed_id)
            if urlsplit(feed.feed_url).hostname in hosts:
                continue
            task.status = "running"
            task.generation += 1
            task.attempts += 1
            task.lease_until = now() + timedelta(seconds=settings().lease_seconds)
            feed.last_attempt_at = now()
            claimed = (task.id, task.generation, feed.feed_url, feed.etag, feed.last_modified)
            break
        db.commit()
        return claimed


def execute_task(claimed, fetcher=None):
    from datetime import timedelta

    from sqlalchemy import text

    from myrss.collector import FetchError, fetch, parse_feed
    from myrss.models import Article, Feed, FeedTask, uid

    task_id, generation, url, etag, modified = claimed
    error, response, parsed = None, None, None
    try:
        response = (fetcher or fetch)(url, etag, modified)
        if not response["unchanged"]:
            parsed = parse_feed(response["content"], response["url"])
    except FetchError as exc:
        error = exc
    except Exception:
        error = FetchError("collector_error", "采集器异常", True)
    with Session(engine()) as db:
        db.execute(text("SELECT pg_advisory_xact_lock(726202611)"))
        # Use the same feed-then-task lock order as refresh_job and feed-mode.
        feed_id = db.scalar(select(FeedTask.feed_id).where(FeedTask.id == task_id))
        feed = db.scalar(select(Feed).where(Feed.id == feed_id).with_for_update())
        task = db.scalar(select(FeedTask).where(FeedTask.id == task_id).with_for_update())
        if task.generation != generation or task.status != "running":
            return  # A newer lease holder owns the result.
        if feed.collection_mode != "rss":
            return  # The administrator switched transports while HTTP was in flight.
        if error:
            task.error = error.json()
            if error.retry_after:
                feed.cooldown_until = now() + timedelta(seconds=error.retry_after)
            if error.retryable and task.attempts < 3:
                task.status = "queued"
                task.available_at = now() + timedelta(
                    seconds=max(2**task.attempts * 5, error.retry_after)
                )
            else:
                task.status = "failed"
            feed.refresh_status, feed.last_error = "error", error.json()
        else:
            feed.cooldown_until = None
            if parsed:
                new_count = 0
                for entry in parsed["entries"]:
                    stmt = insert(Article).values(id=uid(), feed_id=feed.id, **entry)
                    inserted = db.scalar(
                        stmt.on_conflict_do_nothing(
                            index_elements=["feed_id", "dedupe_key"]
                        ).returning(Article.id)
                    )
                    if inserted:
                        new_count += 1
                    else:
                        from sqlalchemy import update

                        db.execute(
                            update(Article)
                            .where(
                                Article.feed_id == feed.id,
                                Article.dedupe_key == entry["dedupe_key"],
                            )
                            .values(**entry)
                        )
                task.new_articles = new_count
                feed.title, feed.etag, feed.last_modified = (
                    parsed["title"],
                    response["etag"],
                    response["last_modified"],
                )
            task.status, task.error = "succeeded", None
            feed.refresh_status, feed.last_error, feed.last_success_at = "ok", None, now()
        task.lease_until = None
        db.commit()
    log.info("fetch_finished task_id=%s code=%s", task_id, error.code if error else "ok")


def summarize():
    from myrss.models import FeedTask, JobItem

    with Session(engine()) as db:
        jobs = db.scalars(
            select(Job)
            .where(Job.type == "refresh", Job.status.in_(["queued", "running"]))
            .with_for_update(skip_locked=True)
        )
        for job in jobs:
            items = list(db.scalars(select(JobItem).where(JobItem.job_id == job.id)))
            if not items:
                continue
            tasks = [db.get(FeedTask, item.task_id) if item.task_id else None for item in items]
            states = [task.status if task else item.status for item, task in zip(items, tasks)]
            job.result = {"new_articles": sum(t.new_articles for t in tasks if t)}
            if any(t and t.attempts for t in tasks):
                job.status = "running"
                job.started_at = job.started_at or now()
            if all(state in {"succeeded", "failed"} for state in states):
                failures = states.count("failed")
                job.status = (
                    "failed"
                    if failures == len(states)
                    else "partial_failed"
                    if failures
                    else "succeeded"
                )
                job.started_at = job.started_at or now()
                job.finished_at = now()
        db.commit()
