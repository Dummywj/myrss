import logging
import signal
import threading
import uuid

from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session

from myrss.config import settings
from myrss.db import engine
from myrss.models import Job, Subscription, User, WorkerHeartbeat, now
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
                job = db.get(Job, ident)
                job.status = "failed"
                job.error = {"code": "import_failed", "message": "导入未完成，事务已回滚"}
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
                    .where(
                        Subscription.owner_id == user.id,
                        Subscription.paused.is_(False),
                        Subscription.next_refresh_at <= now(),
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
    stopped = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stopped.set())
    worker_id = uuid.uuid4().hex
    log.info("worker_started worker_id=%s", worker_id)
    while not stopped.is_set():
        try:
            heartbeat(worker_id)
            process_import()
            schedule()
        except Exception:
            log.error("worker_tick_failed worker_id=%s", worker_id)
        stopped.wait(settings().worker_poll_seconds)
    log.info("worker_stopped worker_id=%s", worker_id)
