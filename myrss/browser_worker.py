"""Opt-in single-task host worker; reuses FeedTask leases and existing article storage."""

import logging
import signal
import threading
import uuid
from datetime import timedelta

from sqlalchemy import select
from sqlalchemy.orm import Session

from myrss.browser_content import article_entries
from myrss.browser_diagnostics import BrowserFetchError, failure_details
from myrss.browser_runner import make_task, run_browser
from myrss.collector import FetchError
from myrss.config import settings
from myrss.db import engine
from myrss.models import Article, Feed, FeedTask, now
from myrss.worker import browser_watermark, claim_task, complete_task, heartbeat, summarize

log = logging.getLogger("myrss.browser_worker")


def execute_browser_task(claimed, runner=None):
    task_id, generation, target, _, _ = claimed
    with Session(engine()) as db:
        task = db.get(FeedTask, task_id)
        feed = db.get(Feed, task.feed_id) if task else None
        if (
            not task
            or not feed
            or task.generation != generation
            or task.status != "running"
            or feed.collection_mode != "browser"
            or feed.browser_target_url != target
            or not task.lease_until
            or task.lease_until <= now()
        ):
            return
        watermark = browser_watermark(db, feed.id)
        known = list(
            db.scalars(
                select(Article.url)
                .where(Article.feed_id == feed.id, Article.url.is_not(None))
                .limit(2000)
            )
        )
    from myrss.precheck import precheck

    decision, retry = precheck.check(target, watermark)
    log.info("precheck_task task_id=%s decision=%s", task_id, decision)
    if decision == "skip":
        complete_task(claimed, None, {"unchanged": True}, None, mode="browser")
        return
    if decision == "defer":
        with Session(engine()) as db:
            task = db.scalar(select(FeedTask).where(FeedTask.id == task_id).with_for_update())
            if task and task.generation == generation and task.status == "running":
                task.status = "queued"
                task.attempts -= 1
                task.lease_until = None
                task.available_at = now() + timedelta(seconds=retry)
                db.commit()
        return
    log.info("browser_dispatched task_id=%s reason=%s", task_id, decision)
    error = parsed = report = None
    try:
        task = make_task(
            target, task_id=f"browser_{task_id}_{generation}", watermark=watermark, known_urls=known
        )
        report = (runner or run_browser)(
            task,
            hosts=settings().browser_target_hosts,
            create_blank_group=settings().browser_create_blank_group,
            verify_content=True,
        )
        if report.execution_error:
            mismatched = any(
                entry.get("code") == "content_mismatch"
                for entry in (report.validation or {}).get("errors", [])
            )
            error = FetchError(
                "content_mismatch" if mismatched else report.execution_error, "浏览器采集未完成"
            )
        elif report.result.status in {"succeeded", "partial"}:
            if not report.content_audit or not report.content_audit.get("matched"):
                error = FetchError("content_mismatch", "结果未通过页面观察对照")
            else:
                parsed = article_entries(report.result)
                if report.result.status == "partial":
                    error = FetchError("extraction_incomplete", "已保存部分内容，采集尚不完整")
        else:
            code = report.result.issues[0].code if report.result.issues else "browser_failed"
            error = FetchError(code, "浏览器源需要人工处理或暂时不可用")
    except Exception:
        error = FetchError("browser_execution_error", "浏览器采集执行异常")
    if error and report is not None:
        try:
            error = BrowserFetchError(error, failure_details(report, generation))
        except Exception:
            # Diagnostics must not prevent the original fenced completion transaction.
            log.warning("browser_diagnostics_unavailable")
    # Browser errors never automatically retry or silently reset the validation budget.
    complete_task(claimed, error, {"etag": None, "last_modified": None}, parsed, mode="browser")


def run():
    stopped = threading.Event()
    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, lambda *_: stopped.set())
    worker_id = "browser_" + uuid.uuid4().hex

    def pulse():
        while not stopped.is_set():
            try:
                heartbeat(worker_id)
            except Exception:
                log.error("browser_heartbeat_failed worker_id=%s", worker_id)
            stopped.wait(15)

    monitor = threading.Thread(target=pulse, daemon=True)
    monitor.start()
    try:
        while not stopped.is_set():
            try:
                claimed = claim_task("browser")
                if claimed:
                    execute_browser_task(claimed)
                    summarize()
                    continue
            except Exception:
                log.error("browser_worker_tick_failed worker_id=%s", worker_id)
            stopped.wait(settings().worker_poll_seconds)
    finally:
        stopped.set()
        monitor.join(timeout=20)
