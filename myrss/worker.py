import logging
import signal
import threading
import time
import uuid

from sqlalchemy import select, text
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session

from myrss.config import settings
from myrss.db import engine
from myrss.models import CollectionSchedule, Feed, Job, Subscription, User, WorkerHeartbeat, now
from myrss.pipeline import CONTENT_FIELDS
from myrss.pipeline import LOCKED as LOCKED_STAGES
from myrss.schedule import latest_slot
from myrss.service import import_job, next_refresh, refresh_job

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
    # Cursor and enqueue commit together: a crash rolls both back or preserves both.
    with Session(engine()) as db:
        if not db.scalar(text("SELECT pg_try_advisory_xact_lock(726202612)")):
            return
        slot = latest_slot(now())
        cursor = db.get(CollectionSchedule, "beijing")
        if cursor and cursor.last_slot_at >= slot:
            return
        # Never skip locked owners: the global cursor covers every owner atomically.
        owners = list(db.scalars(select(User).order_by(User.id).with_for_update()))
        for user in owners:
            due = list(
                db.scalars(
                    select(Subscription)
                    .join(Feed)
                    .where(
                        Subscription.owner_id == user.id,
                        Subscription.paused.is_(False),
                        # GitHub trending is consumed by the digest scheduler as one
                        # composed article, never as individual RSS entries.
                        Feed.feed_url != "http://rsshub:1200/github/trending/weekly/any",
                        Feed.collection_mode.in_(["rss", "browser"])
                        if settings().browser_worker_enabled
                        else Feed.collection_mode == "rss",
                    )
                    .order_by(Subscription.feed_id)
                )
            )
            if due:
                refresh_job(db, user.id, due, "scheduled")
                for sub in due:
                    sub.next_refresh_at = next_refresh()
        if cursor:
            cursor.last_slot_at = slot
        else:
            db.add(CollectionSchedule(id="beijing", last_slot_at=slot))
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
    from myrss.pipeline import Runner

    runner = Runner()
    last_cleanup = 0
    while not stopped.is_set():
        try:
            heartbeat(worker_id)
            process_import()
            schedule()
            try:
                from myrss.github_digest import schedule_due as schedule_github_digest

                schedule_github_digest()
            except Exception:
                log.exception("github_digest_tick_failed")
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
            runner.tick()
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
    runner.shutdown()


def claim_task(mode="rss"):
    from datetime import timedelta
    from urllib.parse import urlsplit

    from sqlalchemy import text

    from myrss.models import FeedTask

    if mode not in {"rss", "browser"}:
        raise ValueError("Unsupported worker mode")
    if mode == "browser" and not settings().browser_worker_enabled:
        return None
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
            feed = db.get(Feed, task.feed_id)
            # A crashed browser run cannot restore its in-memory validation budget.
            # Fail this task; only an explicit new refresh may start another run.
            task.status = (
                "failed" if task.attempts >= 3 or feed.collection_mode == "browser" else "queued"
            )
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
        active = list(
            db.scalars(
                select(Feed)
                .join(FeedTask)
                .where(
                    FeedTask.status == "running",
                    Feed.collection_mode == mode,
                )
            )
        )
        if len(active) >= (1 if mode == "browser" else 5):
            db.commit()
            return None
        hosts = {urlsplit(feed.feed_url).hostname for feed in active}
        candidates = db.scalars(
            select(FeedTask)
            .join(Feed)
            .where(
                FeedTask.status == "queued",
                FeedTask.available_at <= now(),
                Feed.collection_mode == mode,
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
            task.lease_until = now() + timedelta(
                seconds=max(660, settings().lease_seconds)
                if mode == "browser"
                else settings().lease_seconds,
            )
            feed.last_attempt_at = now()
            claimed = (
                task.id,
                task.generation,
                feed.browser_target_url if mode == "browser" else feed.feed_url,
                feed.etag,
                feed.last_modified,
            )
            break
        db.commit()
        return claimed


def execute_task(claimed, fetcher=None):
    from myrss.collector import FetchError, fetch, parse_feed

    task_id, generation, url, etag, modified = claimed
    error, response, parsed = None, None, None
    try:
        response = (fetcher or fetch)(url, etag, modified)
        if not response["unchanged"]:
            parsed = parse_feed(response["content"], response["url"])
        parsed = extract_scheduled_articles(claimed, parsed)
    except FetchError as exc:
        error = exc
    except Exception:
        error = FetchError("collector_error", "采集器异常", True)
    complete_task(claimed, error, response, parsed)


def extract_scheduled_articles(claimed, parsed):
    """Only scheduled jobs authorize network enrichment; manual refresh stays feed-only."""
    from datetime import timedelta

    from myrss.fulltext import extractor, summary_candidate
    from myrss.models import Article, FeedTask, JobItem

    task_id, generation, *_ = claimed
    with Session(engine()) as db:
        scheduled = db.scalar(
            select(Job.id).join(JobItem, JobItem.job_id == Job.id).where(
                JobItem.task_id == task_id, Job.trigger == "scheduled"
            ).limit(1)
        )
        task = db.get(FeedTask, task_id)
        if not scheduled or not task or task.generation != generation or task.status != "running":
            return parsed
        feed_id = task.feed_id
        existing = {a.dedupe_key: a for a in db.scalars(
            select(Article).where(Article.feed_id == feed_id)
        )}
        if parsed is None:
            parsed = {"title": db.get(Feed, feed_id).title, "entries": [
                {column.name: getattr(article, column.name) for column in Article.__table__.columns
                 if column.name not in {"id", "feed_id", "first_seen_at"}}
                for article in existing.values() if summary_candidate(article.__dict__)
            ]}
        since = db.scalar(select(Feed.collect_since).where(Feed.id == feed_id))
        if since is not None:
            parsed["entries"] = [entry for entry in parsed["entries"]
                                 if entry.get("published_at") is not None
                                 and entry["published_at"] >= since]
        full_keys = {key for key, old in existing.items()
                     if old.content_extent == "full" and old.content_source == "web"}
        db.rollback()
        for index, entry in enumerate(parsed["entries"]):
            if (entry["dedupe_key"] in full_keys
                    or not summary_candidate(entry)):
                continue
            # Page requests, robots checks and pacing occur outside a DB transaction.
            db.rollback()
            task = db.scalar(select(FeedTask).where(FeedTask.id == task_id).with_for_update())
            if task.generation != generation or task.status != "running":
                return None
            task.lease_until = now() + timedelta(seconds=180)
            db.commit()
            parsed["entries"][index] = extractor.enrich(entry)
        return parsed


def preserve_extracted_body(db, feed_id, entry):
    """A feed summary cannot downgrade an already extracted full article."""
    from myrss.models import Article

    existing = db.scalar(select(Article).where(
        Article.feed_id == feed_id, Article.dedupe_key == entry["dedupe_key"]
    ))
    if existing and existing.stage in LOCKED_STAGES:
        # The stored body is already localized and translated; collection must not undo it.
        return {k: v for k, v in entry.items() if k not in CONTENT_FIELDS}
    if (existing and existing.content_source == "web" and existing.content_extent == "full"
            and entry.get("content_extent") != "full"):
        from myrss.aggregator import stub

        if stub(entry.get("content_html")):
            entry = {**entry, "summary": (existing.content_text or "")[:2000]}
        return {k: v for k, v in entry.items() if k not in {
            "content_html", "content_text", "content_source", "content_extent", "cover_image_url",
            "fulltext_error",
        }}
    if entry.get("content_extent") == "full":
        return {**entry, "fulltext_error": None}
    return entry


def complete_task(claimed, error, response, parsed, *, mode="rss"):
    from datetime import timedelta

    from sqlalchemy import text, update

    from myrss.models import FeedTask

    task_id, generation, url, _, _ = claimed
    with Session(engine()) as db:
        db.execute(text("SELECT pg_advisory_xact_lock(726202611)"))
        # Use the same feed-then-task lock order as refresh_job and feed-mode.
        feed_id = db.scalar(select(FeedTask.feed_id).where(FeedTask.id == task_id))
        feed = db.scalar(select(Feed).where(Feed.id == feed_id).with_for_update())
        task = db.scalar(select(FeedTask).where(FeedTask.id == task_id).with_for_update())
        if task.generation != generation or task.status != "running":
            return  # A newer lease holder owns the result.
        if feed.collection_mode != mode:
            return  # The administrator switched transports while collection was in flight.
        if mode == "browser" and (
            feed.browser_target_url != url or not task.lease_until or task.lease_until <= now()
        ):
            return
        if parsed:
            task.new_articles = store_entries(
                db, feed.id, parsed["entries"], match_url=mode == "browser"
            )
            feed.title = (parsed["title"] or feed.title) if mode == "browser" else parsed["title"]
            if mode == "browser" and parsed["title"]:
                # Only the unmistakable URL default is automatic. Legacy five titles use
                # an explicit reviewed compare-and-set backfill plan.
                db.execute(
                    update(Subscription)
                    .where(
                        Subscription.feed_id == feed.id,
                        Subscription.display_title == feed.feed_url,
                    )
                    .values(display_title=parsed["title"])
                    .execution_options(synchronize_session=False)
                )
            if mode == "browser" and parsed.get("scan_completed"):
                promote_browser_watermark(db, feed.id)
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
            if parsed and not response.get("unchanged"):
                feed.etag, feed.last_modified = response["etag"], response["last_modified"]
            task.status, task.error = "succeeded", None
            feed.refresh_status, feed.last_error, feed.last_success_at = "ok", None, now()
        task.lease_until = None
        db.commit()
    log.info("fetch_finished task_id=%s code=%s", task_id, error.code if error else "ok")


def promote_browser_watermark(db, feed_id):
    from myrss.models import Article

    for article in db.scalars(select(Article).where(Article.feed_id == feed_id)):
        metadata = article.browser_metadata or {}
        if metadata.get("publication_verified") and not metadata.get("watermark_eligible"):
            article.browser_metadata = {**metadata, "watermark_eligible": True}


def browser_watermark(db, feed_id):
    return collection_watermark(db, feed_id, browser=True)


def collection_watermark(db, feed_id, *, browser=False):
    from myrss.browser_dates import valid_publication
    from myrss.models import Article

    since = db.scalar(select(Feed.collect_since).where(Feed.id == feed_id))
    # Unbounded RSS feeds retain their existing backfill behavior.
    if not browser and since is None:
        return None
    rows = db.execute(
        select(Article.published_at, Article.browser_metadata).where(
            Article.feed_id == feed_id,
            Article.published_at.is_not(None),
        )
    )
    dates = [
        date
        for date, metadata in rows
        if (not browser or (
            (metadata or {}).get("publication_verified")
            and (metadata or {}).get("watermark_eligible", True)
        ))
        and valid_publication(date, now())
    ]
    if since is not None:
        dates.append(since)
    return max(dates, default=None)


def store_entries(db, feed_id, entries, *, match_url=False):
    from sqlalchemy import update

    from myrss.article_identity import canonical_url
    from myrss.browser_dates import valid_publication
    from myrss.models import Article, ArticleFeed, uid

    # Collection workers lock individual feeds; this lock serializes the
    # cross-feed identity check so two feeds cannot create the same URL at once.
    db.execute(text("SELECT pg_advisory_xact_lock(726202611)"))

    watermark = collection_watermark(db, feed_id, browser=match_url)
    since = db.scalar(select(Feed.collect_since).where(Feed.id == feed_id))
    # URL identity is global.  The association row below keeps an article
    # visible in every board that observed it while Article.feed_id remains the
    # legacy primary feed column.
    known_articles = {
        canonical_url(a.url): a
        for a in db.scalars(select(Article).where(Article.url.is_not(None)))
        if canonical_url(a.url)
    }

    def attach(article):
        db.execute(
            insert(ArticleFeed).values(id=uid(), article_id=article.id, feed_id=feed_id)
            .on_conflict_do_nothing(index_elements=["article_id", "feed_id"])
        )

    new_count = 0
    for entry in entries:
        date = entry.get("published_at")
        # An explicit source boundary also fences repairs and undated entries.
        if since is not None and (date is None or date < since):
            continue
        if entry.get("platform") == "zhihu" and entry.get("content_type") == "upvote":
            continue
        if match_url:
            date = entry.get("published_at")
            if date is not None and (
                not valid_publication(date, now())
                or not (entry.get("browser_metadata") or {}).get("publication_verified")
            ):
                raise ValueError("Unverified browser publication date")
        if entry.get("url"):
            existing = known_articles.get(canonical_url(entry["url"]))
            if existing:
                attach(existing)
                if not existing.canonical_url:
                    existing.canonical_url = canonical_url(entry["url"])
                if not match_url:
                    # RSS entries may carry a different GUID in another feed;
                    # merge only safe metadata and never downgrade a full body.
                    db.execute(
                        update(Article)
                        .where(Article.id == existing.id)
                        .values(**preserve_extracted_body(db, existing.feed_id, entry))
                    )
                    continue
                # Preserve the original GUID identity, article ID and all user state.
                old_metadata = existing.browser_metadata or {}
                old_date = existing.published_at
                preserve_full_body = existing.stage in LOCKED_STAGES or (
                    existing.content_extent == "full" and entry.get("content_extent") != "full"
                )
                for name, value in entry.items():
                    if preserve_full_body and name in {
                        "content_html", "content_text", "content_source", "content_extent",
                        "cover_image_url",
                    } | (set(CONTENT_FIELDS) if existing.stage in LOCKED_STAGES else set()):
                        continue
                    if name in {"dedupe_key", "browser_metadata"}:
                        continue
                    metadata = entry.get("browser_metadata") or {}
                    if (
                        name == "published_at"
                        and value is None
                        and old_metadata.get("publication_verified")
                    ):
                        continue
                    if name == "author" and value is None and old_metadata.get("author_verified"):
                        continue
                    if (
                        name
                        in {
                            "summary",
                            "content_text",
                            "content_html",
                            "content_source",
                        }
                        and not metadata.get("introduction_verified")
                        and old_metadata.get("introduction_verified")
                        and (name == "summary" or entry.get("content_extent") != "full")
                    ):
                        continue
                    setattr(existing, name, value)
                metadata = entry.get("browser_metadata") or {}
                if old_metadata.get("author_verified") and entry.get("author") is None:
                    metadata = {**metadata, "author_verified": True}
                if (
                    old_metadata.get("publication_verified")
                    and old_metadata.get("watermark_eligible", True)
                    and metadata.get("publication_verified")
                    and entry.get("published_at") == old_date
                ):
                    # Re-reading the same trusted timestamp in a partial repair must
                    # not lower an already established incremental boundary.
                    metadata = {**metadata, "watermark_eligible": True}
                if not metadata.get("publication_verified") and old_metadata.get(
                    "publication_verified"
                ):
                    metadata = {
                        **metadata,
                        **{
                            k: old_metadata.get(k)
                            for k in (
                                "publication_verified",
                                "published_evidence",
                                "watermark_eligible",
                            )
                        },
                    }
                if not metadata.get("introduction_verified") and old_metadata.get(
                    "introduction_verified"
                ):
                    metadata = {
                        **metadata,
                        **{
                            k: old_metadata.get(k)
                            for k in ("introduction_verified", "introduction_kind")
                        },
                    }
                existing.browser_metadata = metadata
                continue
        if watermark is not None:
            date = entry.get("published_at")
            # Same-second overlap admits unseen URLs. A new unknown date cannot prove
            # it is newer than an established boundary; first collection may retain null.
            if watermark and (date is None or date < watermark):
                continue
        values = {**entry, "canonical_url": canonical_url(entry.get("url"))}
        stmt = insert(Article).values(id=uid(), feed_id=feed_id, **values)
        inserted = db.scalar(
            stmt.on_conflict_do_nothing(
                index_elements=["feed_id", "dedupe_key"],
            ).returning(Article.id)
        )
        if inserted:
            article = db.get(Article, inserted)
            attach(article)
            if article and article.canonical_url:
                known_articles[article.canonical_url] = article
            new_count += 1
        else:
            db.execute(
                update(Article)
                .where(
                    Article.feed_id == feed_id,
                    Article.dedupe_key == entry["dedupe_key"],
                )
                .values(**preserve_extracted_body(db, feed_id, entry))
            )
    return new_count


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
