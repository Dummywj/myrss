from datetime import timedelta

from sqlalchemy import delete, func, select
from sqlalchemy.orm import Session

from myrss.db import engine
from myrss.models import FeedTask, Idempotency, Job, JobItem, RateLimit, WorkerHeartbeat, now


def cleanup():
    with Session(engine()) as db:
        db.execute(
            delete(Job).where(
                Job.created_at < now() - timedelta(days=30),
                Job.status.in_(["succeeded", "partial_failed", "failed"]),
            )
        )
        referenced = select(JobItem.task_id).where(JobItem.task_id.is_not(None))
        db.execute(
            delete(FeedTask).where(
                FeedTask.status.in_(["succeeded", "failed"]), FeedTask.id.not_in(referenced)
            )
        )
        db.execute(delete(Idempotency).where(Idempotency.created_at < now() - timedelta(hours=24)))
        db.execute(delete(RateLimit).where(RateLimit.window < int(now().timestamp() // 60) - 2))
        db.execute(
            delete(WorkerHeartbeat).where(WorkerHeartbeat.seen_at < now() - timedelta(days=1))
        )
        db.commit()


def status():
    with Session(engine()) as db:
        browser_role = WorkerHeartbeat.id.startswith("browser_", autoescape=True)
        latest = db.scalar(select(func.max(WorkerHeartbeat.seen_at)).where(~browser_role))
        browser_latest = db.scalar(select(func.max(WorkerHeartbeat.seen_at)).where(browser_role))
        pending = db.scalar(
            select(func.count()).select_from(FeedTask).where(FeedTask.status == "queued")
        )
        running = db.scalar(
            select(func.count()).select_from(FeedTask).where(FeedTask.status == "running")
        )
        alive = bool(latest and latest > now() - timedelta(seconds=60))
        return {
            "worker_alive": alive,
            "worker_last_seen_at": latest.isoformat() if latest else None,
            "browser_worker_alive": bool(browser_latest and browser_latest > now() - timedelta(seconds=60)),
            "browser_worker_last_seen_at": browser_latest.isoformat() if browser_latest else None,
            "queued_feed_tasks": pending,
            "running_feed_tasks": running,
        }
