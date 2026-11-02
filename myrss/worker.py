import logging
import signal
import threading
import uuid

from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session

from myrss.config import settings
from myrss.db import engine
from myrss.models import WorkerHeartbeat, now

log = logging.getLogger("myrss.worker")


def heartbeat(worker_id):
    with Session(engine()) as db:
        stmt = insert(WorkerHeartbeat).values(id=worker_id, seen_at=now())
        db.execute(stmt.on_conflict_do_update(index_elements=["id"], set_={"seen_at": now()}))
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
        except Exception:
            log.error("worker_tick_failed worker_id=%s", worker_id)
        stopped.wait(settings().worker_poll_seconds)
    log.info("worker_stopped worker_id=%s", worker_id)
