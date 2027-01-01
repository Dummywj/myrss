"""Complete-before-publish article pipeline.

discovered -> body_ready -> assets_ready -> processed -> published, plus failed_retryable and
failed_permanent. Every step is idempotent and re-derives its inputs from the database, so a
crashed or restarted worker simply claims the article again and repeats the cheap checks.
"""

import logging
import re
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta

from sqlalchemy import or_, select, update
from sqlalchemy.orm import Session

from myrss.aggregator import SHORT_FORM_PLATFORMS, teaser
from myrss.config import settings
from myrss.db import engine
from myrss.models import Article, now

log = logging.getLogger("myrss.pipeline")

ACTIVE = ("discovered", "body_ready", "assets_ready", "processed", "failed_retryable")
TERMINAL = ("published", "filtered", "failed_permanent")
# From assets_ready on, the stored body is the localized one; collection must not overwrite it.
LOCKED = ("assets_ready", "processed", "published")
CONTENT_FIELDS = (
    "content_html", "content_text", "content_source", "content_extent", "cover_image_url",
    "fulltext_error", "summary",
)
RETRY_HOURS = (6, 12, 24, 48)
TRANSLATION_RETRY_HOURS = (0.25, 1, 3, 6, 12, 24)
LEASE = timedelta(minutes=30)


class StageFailure(Exception):
    """The article cannot advance yet; counts toward the give-up window."""

    def __init__(self, error, schedule=RETRY_HOURS):
        super().__init__(error.get("code", "failed"))
        self.error, self.schedule = error, schedule


class Deferred(Exception):
    """Waiting on something transient (image backoff, budget fuse); not a failure."""

    def __init__(self, seconds, reason):
        super().__init__(reason)
        self.seconds, self.reason = seconds, reason


def record_failure(ident, error, schedule=RETRY_HOURS):
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if article is None or article.stage in TERMINAL:
            return None
        stamp = now()
        article.first_failed_at = article.first_failed_at or stamp
        article.stage_attempts += 1
        article.stage_error = error
        article.stage_lease_until = None
        deadline = article.first_failed_at + timedelta(hours=settings().pipeline_give_up_hours)
        if stamp >= deadline:
            article.stage, article.next_attempt_at = "failed_permanent", None
        else:
            hours = schedule[min(article.stage_attempts - 1, len(schedule) - 1)]
            article.stage = "failed_retryable"
            article.next_attempt_at = min(stamp + timedelta(hours=hours), deadline)
        db.commit()
        return article.stage


def defer(ident, seconds, reason):
    with Session(engine()) as db:
        db.execute(
            update(Article).where(Article.id == ident, Article.stage.not_in(TERMINAL)).values(
                next_attempt_at=now() + timedelta(seconds=seconds),
                stage_lease_until=None,
                stage_error={"code": "waiting", "message": reason},
            )
        )
        db.commit()


def touch(ident):
    with Session(engine()) as db:
        db.execute(update(Article).where(Article.id == ident).values(
            stage_lease_until=now() + LEASE))
        db.commit()


def claim(limit):
    """Lease up to `limit` due articles; skip rows another worker holds."""
    with Session(engine()) as db:
        stamp = now()
        rows = list(db.scalars(
            select(Article).where(
                Article.stage.in_(ACTIVE),
                or_(Article.next_attempt_at.is_(None), Article.next_attempt_at <= stamp),
                or_(Article.stage_lease_until.is_(None), Article.stage_lease_until < stamp),
            ).order_by(Article.first_seen_at.desc(), Article.id).limit(limit)
            .with_for_update(skip_locked=True)
        ))
        for article in rows:
            article.stage_lease_until = stamp + LEASE
        db.commit()
        return [a.id for a in rows]


def set_stage(ident, expected, stage):
    """Compare-and-set transition; a duplicate worker loses harmlessly."""
    with Session(engine()) as db:
        done = db.execute(
            update(Article).where(Article.id == ident, Article.stage == expected).values(
                stage=stage, next_attempt_at=None, stage_lease_until=now() + LEASE,
                stage_error=None,
                published_to_clients_at=now() if stage == "published" else None,
            )
        ).rowcount
        db.commit()
        return bool(done)


def entry_of(article):
    return {c.name: getattr(article, c.name) for c in Article.__table__.columns
            if c.name not in {"id", "feed_id", "first_seen_at"}}


PAYWALL = re.compile(
    r"continue reading this post for free|paid subscri|subscribe to (?:continue|read|keep)|"
    r"this post is for (?:paid )?subscribers|to keep reading|upgrade to paid|"
    r"already a (?:paid )?subscriber|付费(?:订阅|阅读)|订阅后(?:继续)?阅读", re.I)


def paywalled(text):
    """A short body that is mostly a subscription prompt is a stub, not the article."""
    text = text or ""
    return len(text) < 1200 and bool(PAYWALL.search(text))


MIN_BODY_CHARS = 200


def short_form(article):
    """Forum posts, social posts and video descriptions are short by nature."""
    return (article.media_kind == "video"
            or article.platform in SHORT_FORM_PLATFORMS)


def too_short(article):
    """Tiny or explicitly truncated feed prose needs confirmation from the web page."""
    if short_form(article) or article.content_source == "web":
        return False
    return (len((article.content_text or "").strip()) < MIN_BODY_CHARS
            or (article.content_source == "feed" and teaser(article.content_html)))


def body_complete(article):
    if article.media_kind == "video":
        return bool((article.title or "").strip())
    return (article.content_extent == "full" and not paywalled(article.content_text)
            and not too_short(article)
            and bool((article.content_html or "").strip())
            and bool((article.content_text or "").strip()))


def enrich(entry):
    from myrss.fulltext import extractor

    return extractor.enrich(entry)


def step_body(ident):
    with Session(engine()) as db:
        article = db.get(Article, ident)
        entry = entry_of(article)
        complete = body_complete(article)
    if not complete:
        # Page requests, robots checks and pacing happen outside any transaction.
        result = enrich({**entry, "content_extent": "summary",
                         "content_source": entry.get("content_source") or "feed"})
        if result.get("content_extent") == "full" and paywalled(result.get("content_text")):
            result = {**result, "content_extent": "summary", "fulltext_error": {
                "code": "paywalled", "message": "原文需要订阅才能阅读"}}
        if result.get("content_extent") != "full":
            raise StageFailure(result.get("fulltext_error") or {
                "code": "body_incomplete", "message": "未获取到完整正文"})
        with Session(engine()) as db:
            article = db.get(Article, ident)
            if article.stage in LOCKED:
                return
            for name in CONTENT_FIELDS:
                if name in result:
                    setattr(article, name, result[name])
            db.commit()
    set_stage(ident, "discovered", "body_ready")


LOCAL_PREFIX = "/api/v1/images/"


def parse(value):
    from lxml import html

    return html.fragment_fromstring(value or "", create_parent="div")


def image_sources(content, base):
    """Absolute http(s) image URLs in document order; already-localized ones are skipped."""
    from myrss.display import image_url

    found = []
    for img in parse(content).iter("img"):
        src = (img.get("src") or "").strip()
        if src.startswith(LOCAL_PREFIX):
            continue
        url = image_url(src, base or "")
        if url and url not in found:
            found.append(url)
    return found


def drop_keep_tail(element):
    parent, tail = element.getparent(), element.tail or ""
    previous = element.getprevious()
    if previous is not None:
        previous.tail = (previous.tail or "") + tail
    else:
        parent.text = (parent.text or "") + tail
    parent.remove(element)


def rewrite_images(content, base, mapping):
    """Point stored images at local URLs; remove images that are gone or unresolvable."""
    from myrss.display import image_url
    from myrss.imagestore import fill_dimensions
    from myrss.translation_dom import serialize

    if not content:
        return content
    root = parse(content)
    for img in list(root.iter("img")):
        src = (img.get("src") or "").strip()
        local = src if src.startswith(LOCAL_PREFIX) else mapping.get(image_url(src, base or ""))
        if local:
            img.set("src", local)
            fill_dimensions(img)
        else:
            drop_keep_tail(img)
    return serialize(root)


IMAGE_BACKOFF = (60, 300, 1800, 7200, 21600)


def fetch_image(row_id, source, article_url):
    """Download one image outside any transaction and record the outcome."""
    from myrss.imagestore import ImageFailure, download, store
    from myrss.models import ArticleImage

    try:
        data, content_type = download(source, article_url)
        sha, ext = store(data, content_type)
        outcome = {"status": "stored", "sha256": sha, "ext": ext,
                   "content_type": content_type, "size": len(data), "last_error": None,
                   "next_attempt_at": None}
    except ImageFailure as failure:
        outcome = {"status": "failed", "permanent": failure.permanent, "last_error": failure.error}
    with Session(engine()) as db:
        row = db.get(ArticleImage, row_id)
        if outcome["status"] == "stored":
            for name, value in outcome.items():
                setattr(row, name, value)
        else:
            row.attempts += 1
            row.last_error = outcome["last_error"]
            row.first_failed_at = row.first_failed_at or now()
            if outcome["permanent"] or row.attempts > len(IMAGE_BACKOFF):
                row.status, row.next_attempt_at = "removed", None
            else:
                row.next_attempt_at = now() + timedelta(seconds=IMAGE_BACKOFF[row.attempts - 1])
        db.commit()


def retarget_translation(article, old_html, new_html):
    """Keep a finished translation valid after the source body's image URLs changed."""
    from myrss.translation_dom import fingerprint, prepare, render

    cached = article.translation
    if not cached or cached.get("fingerprint") != fingerprint(old_html):
        return
    _, rows, _ = prepare(new_html)
    blocks = cached.get("blocks") or []
    same = len(rows) == len(blocks) and all(
        r["marked_source"] == b.get("marked_source") for r, b in zip(rows, blocks, strict=True))
    if not same:
        article.translation, article.content_html_zh = None, None
        return
    article.translation = {**cached, "fingerprint": fingerprint(new_html)}
    if article.content_html_zh and cached.get("status") == "done":
        article.content_html_zh = render(new_html, blocks)


def step_assets(ident):
    from myrss.cover_thumbnails import prewarm_cover
    from myrss.imagestore import RASTER_EXTENSIONS
    from myrss.models import ArticleImage

    with Session(engine()) as db:
        article = db.get(Article, ident)
        base = article.url
        sources = image_sources(article.content_html, base)
        cover = article.cover_image_url
        cover_source = None
        if cover and not cover.startswith(LOCAL_PREFIX):
            from myrss.display import image_url

            cover_source = image_url(cover, base or "")
        wanted = list(sources)
        if cover_source and cover_source not in wanted:
            wanted.append(cover_source)
        known = {r.source_url: r for r in db.scalars(
            select(ArticleImage).where(ArticleImage.article_id == ident))}
        for source in wanted:
            row = known.get(source)
            if row is None:
                db.add(ArticleImage(article_id=ident, source_url=source,
                                    is_cover=source == cover_source))
            elif source == cover_source and not row.is_cover:
                row.is_cover = True
        db.commit()
        rows = list(db.scalars(select(ArticleImage).where(ArticleImage.article_id == ident)))
        due = [(r.id, r.source_url) for r in rows if r.status == "pending"
               and (r.next_attempt_at is None or r.next_attempt_at <= now())]
    for row_id, source in due:
        fetch_image(row_id, source, base)
        touch(ident)
    with Session(engine()) as db:
        rows = list(db.scalars(select(ArticleImage).where(ArticleImage.article_id == ident)))
        waiting = [r for r in rows if r.status == "pending"]
        if waiting:
            soonest = min((r.next_attempt_at for r in waiting if r.next_attempt_at),
                          default=now() + timedelta(seconds=60))
            raise Deferred(max(30, (soonest - now()).total_seconds()), "images_pending")
        stored_by_source = {r.source_url: r for r in rows if r.status == "stored"}
        mapping = {source: local_of(r) for source, r in stored_by_source.items()}
        article = db.get(Article, ident)
        old_html = article.content_html
        new_html = rewrite_images(old_html, base, mapping)
        article.content_html = new_html
        if article.content_type == "github-digest":
            article.content_html_zh = rewrite_images(article.content_html_zh, base, mapping)
        chosen_cover_source = None
        if cover_source:
            cover_row = stored_by_source.get(cover_source)
            if cover_row and cover_row.ext in RASTER_EXTENSIONS:
                article.cover_image_url = mapping[cover_source]
                chosen_cover_source = cover_source
            else:
                article.cover_image_url = None
        if not article.cover_image_url:
            first_raster = next(
                (s for s in sources
                 if (row := stored_by_source.get(s)) is not None
                 and row.ext in RASTER_EXTENSIONS),
                None,
            )
            if first_raster:
                article.cover_image_url = mapping[first_raster]
                chosen_cover_source = first_raster
        if chosen_cover_source is not None or (cover_source and not article.cover_image_url):
            for r in rows:
                want_cover = r.source_url == chosen_cover_source
                if r.is_cover != want_cover:
                    r.is_cover = want_cover
        cover_args = (article.cover_image_url, article.media_kind, article.platform,
                      article.content_type, article.url)
        retarget_translation(article, old_html, new_html)
        db.commit()
    prewarm_cover(*cover_args)
    set_stage(ident, "body_ready", "assets_ready")


def local_of(row):
    from myrss.imagestore import local_url

    return local_url(row.sha256, row.ext)


def api_key():
    from myrss.translation import credentials

    return credentials()


def translator(ident, key):
    from myrss.translation import translate_one

    return translate_one(ident, key)


def step_process(ident):
    from myrss.translation import english, english_title, needs_summary
    from myrss.translation_dom import prepare
    from myrss.typography import normalize, normalize_structure
    from myrss.zh_spacing import space_zh_html

    with Session(engine()) as db:
        article = db.get(Article, ident)
        _, blocks, _ = prepare(article.content_html)
        if article.content_type == "github-digest":
            # The digest is written in Chinese by its editorial pass. Keep the
            # pre-rendered Chinese body through the normal asset/publish gate.
            article.content_html = normalize_structure(article.content_html)
            article.content_html_zh = article.content_html
            from myrss.html_lint import repair_html

            article.content_html = repair_html(article.content_html, article.url or "")
            article.content_html_zh = repair_html(article.content_html_zh, article.url or "")
            db.commit()
            set_stage(ident, "assets_ready", "processed")
            return
        needs_translation = bool(blocks) and english(blocks)
        needs_title = english_title(article.title) and not article.title_zh
        translate_summary = needs_summary(article) and not article.summary_zh
        if not needs_translation:
            article.content_html = normalize(article.content_html)
            article.content_html_zh = None
            article.translation = None
            from myrss.html_lint import repair_html

            article.content_html = repair_html(article.content_html, article.url or "")
            db.commit()
    if needs_translation:
        with Session(engine()) as db:
            article = db.get(Article, ident)
            old_html = article.content_html
            new_html = normalize_structure(old_html)
            # Repair the source before translating it so the translation
            # fingerprint is calculated over the final deterministic DOM.
            # A cached completed translation is immutable here.  If its source
            # is malformed, the publish gate must reject it rather than change
            # the source underneath its cache.
            if not (article.translation and article.translation.get("status") == "done"):
                from myrss.html_lint import repair_html

                new_html = repair_html(new_html, article.url or "")
            if new_html != old_html:
                article.content_html = new_html
                retarget_translation(article, old_html, new_html)
                db.commit()
        key = api_key()
        if not key:
            raise Deferred(3600, "translation_unavailable")
        state = translator(ident, key)
        if state == "pending":
            raise Deferred(3600, "translation_budget_fuse")
        if state != "done":
            raise StageFailure({"code": "translation_" + state,
                                "message": "翻译未完成"}, TRANSLATION_RETRY_HOURS)
        with Session(engine()) as db:
            article = db.get(Article, ident)
            article.content_html_zh = space_zh_html(article.content_html_zh)
            db.commit()
    if needs_title:
        from myrss.translation import ensure_title

        key = api_key()
        if not key:
            raise Deferred(3600, "translation_unavailable")
        state = ensure_title(ident, key)
        if state == "pending":
            raise Deferred(3600, "translation_budget_fuse")
        if state != "done":
            raise StageFailure({"code": "translation_" + state,
                                "message": "标题翻译未完成"}, TRANSLATION_RETRY_HOURS)
    if translate_summary:
        from myrss.translation import ensure_summary

        key = api_key()
        if not key:
            raise Deferred(3600, "translation_unavailable")
        state = ensure_summary(ident, key)
        if state == "pending":
            raise Deferred(3600, "translation_budget_fuse")
        if state != "done":
            raise StageFailure({"code": "translation_" + state,
                                "message": "摘要翻译未完成"}, TRANSLATION_RETRY_HOURS)
    if needs_translation:
        from myrss.ai_summary import ensure_ai_summary

        state = ensure_ai_summary(ident)
        if state == "pending":
            raise Deferred(3600, "translation_budget_fuse")
        if state != "done":
            raise StageFailure({"code": "ai_summary_" + state,
                                "message": "AI 总结未完成"}, TRANSLATION_RETRY_HOURS)
    # The translation and summary passes are complete.  Repair both sides once
    # before entering the publish gate, keeping this deterministic and bounded.
    with Session(engine()) as db:
        article = db.get(Article, ident)
        from myrss.html_lint import repair_html

        old_html = article.content_html
        cached = article.translation or {}
        new_html = old_html if cached.get("status") == "done" else repair_html(old_html, article.url or "")
        if new_html != old_html:
            retarget_translation(article, old_html, new_html)
        article.content_html = new_html
        article.content_html_zh = repair_html(article.content_html_zh, article.url or "")
        db.commit()
    set_stage(ident, "assets_ready", "processed")


def publish_violations(article, pending_images):
    import re

    from myrss.html_lint import lint_article
    from myrss.translation import english, english_title, needs_summary
    from myrss.translation_dom import fingerprint, prepare

    problems = []
    if pending_images:
        problems.append("images_pending")
    for html in (article.content_html, article.content_html_zh):
        for src in re.findall(r"<img\b[^>]*?\bsrc=\"([^\"]*)\"", html or "", re.I):
            if not src.startswith(LOCAL_PREFIX):
                problems.append("remote_image")
    cover = article.cover_image_url
    if cover and not cover.startswith(LOCAL_PREFIX):
        problems.append("remote_cover")
    _, blocks, _ = prepare(article.content_html)
    if blocks and english(blocks):
        cached = article.translation or {}
        if (cached.get("fingerprint") != fingerprint(article.content_html)
                or cached.get("status") != "done" or not article.content_html_zh):
            problems.append("untranslated")
        if not article.ai_summary_html:
            problems.append("ai_summary_missing")
    if english_title(article.title) and not article.title_zh:
        problems.append("untranslated_title")
    if needs_summary(article) and not article.summary_zh:
        problems.append("untranslated_summary")
    if not body_complete(article):
        problems.append("body_incomplete")
    for violation in lint_article(article):
        problems.append("html_lint:" + violation["code"])
    return problems


def step_publish(ident):
    from myrss.models import ArticleImage

    with Session(engine()) as db:
        article = db.get(Article, ident)
        pending = db.scalar(select(ArticleImage.id).where(
            ArticleImage.article_id == ident, ArticleImage.status == "pending").limit(1))
        problems = publish_violations(article, pending)
    if problems:
        # The gate failed: re-run earlier steps rather than publish something incomplete.
        with Session(engine()) as db:
            db.execute(update(Article).where(Article.id == ident, Article.stage == "processed")
                       .values(stage="discovered"))
            db.commit()
        raise StageFailure({"code": "publish_gate", "message": ",".join(sorted(set(problems)))})
    set_stage(ident, "processed", "published")


STEPS = {
    "discovered": step_body,
    "body_ready": step_assets,
    "assets_ready": step_process,
    "processed": step_publish,
}


def advance(ident):
    """Run the article forward as far as it can go. Safe to call repeatedly or concurrently."""
    try:
        for _ in range(len(STEPS) + 1):
            with Session(engine()) as db:
                article = db.get(Article, ident)
                if article is None or article.stage in TERMINAL:
                    return
                if article.stage == "failed_retryable":
                    article.stage = "discovered"
                    db.commit()
                    continue
                step = STEPS[article.stage]
            step(ident)
    except Deferred as wait:
        defer(ident, wait.seconds, wait.reason)
    except StageFailure as failure:
        record_failure(ident, failure.error, failure.schedule)
    except Exception:
        log.exception("pipeline_step_failed article_id=%s", ident)
        record_failure(ident, {"code": "internal_error", "message": "处理步骤异常"})
    else:
        with Session(engine()) as db:
            db.execute(update(Article).where(Article.id == ident).values(stage_lease_until=None))
            db.commit()


class Runner:
    """Continuous loop owner: keeps up to `pipeline_workers` articles in flight."""

    def __init__(self):
        self.pool = ThreadPoolExecutor(max_workers=settings().pipeline_workers,
                                       thread_name_prefix="pipeline")
        self.futures = set()
        self.lock = threading.Lock()

    def tick(self):
        with self.lock:
            self.futures = {f for f in self.futures if not f.done()}
            room = settings().pipeline_workers - len(self.futures)
        if room <= 0:
            return 0
        ids = claim(room)
        with self.lock:
            for ident in ids:
                self.futures.add(self.pool.submit(advance, ident))
        return len(ids)

    def shutdown(self):
        self.pool.shutdown(wait=True)


def drain(limit=1000, timeout=3600):
    """Synchronous helper for the CLI and tests: advance everything that is due."""
    runner, started = Runner(), time.monotonic()
    try:
        while time.monotonic() - started < timeout:
            if not runner.tick() and not runner.futures:
                break
            time.sleep(0.2)
    finally:
        runner.shutdown()


def requeue_failed(article_ids=None, *, error_code=None, dry_run=False, run=False):
    """Reset matching failed pipeline articles so the worker or --run can finish and publish them."""
    ids = list(dict.fromkeys(article_ids or []))
    if not ids and not error_code:
        raise ValueError("provide at least one --article-id or --error-code")
    with Session(engine()) as db:
        query = select(Article).where(Article.stage.in_(("failed_permanent", "failed_retryable")))
        if ids:
            query = query.where(Article.id.in_(ids))
        rows = list(db.scalars(query.order_by(Article.first_seen_at.desc(), Article.id)))
        matched = [
            article for article in rows
            if not error_code or (isinstance(article.stage_error, dict)
                                  and article.stage_error.get("code") == error_code)
        ]
        matched_ids = [article.id for article in matched]
        if not dry_run:
            for article in matched:
                article.stage = "discovered"
                article.first_failed_at = None
                article.stage_attempts = 0
                article.stage_error = None
                article.next_attempt_at = None
                article.stage_lease_until = None
            db.commit()
    result = {
        "dry_run": dry_run,
        "matched": matched_ids,
        "requeued": [] if dry_run else matched_ids,
    }
    if run and not dry_run and matched_ids:
        for ident in matched_ids:
            advance(ident)
        with Session(engine()) as db:
            result["stages"] = {
                ident: (article.stage if (article := db.get(Article, ident)) else None)
                for ident in matched_ids
            }
    return result


def report():
    """Counts by group and stage, failure reasons, image totals and translation spend."""
    from sqlalchemy import func

    from myrss.models import ArticleImage, Group, Subscription, TranslationBudget

    with Session(engine()) as db:
        group = func.coalesce(Group.name, "-")
        rows = db.execute(
            select(group, Article.stage, func.count())
            .select_from(Article)
            .outerjoin(Subscription, Subscription.feed_id == Article.feed_id)
            .outerjoin(Group, Group.id == Subscription.group_id)
            .group_by(group, Article.stage)
        )
        groups = {}
        for name, stage, count in rows:
            groups.setdefault(name, {})[stage] = count
        reasons = [
            {"article_id": a.id, "title": a.title[:60], "stage": a.stage,
             "attempts": a.stage_attempts, "error": a.stage_error}
            for a in db.scalars(select(Article).where(
                Article.stage.in_(("failed_permanent", "failed_retryable"))))
        ]
        images = dict(db.execute(
            select(ArticleImage.status, func.count()).group_by(ArticleImage.status)).all())
        spend = {b.day: round(b.reserved_usd, 4) for b in db.scalars(select(TranslationBudget))}
    return {"groups": groups, "failures": reasons, "images": images, "translation_usd": spend}
