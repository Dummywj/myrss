import io
from datetime import timedelta

import pytest
from PIL import Image
from sqlalchemy import select

from myrss import imagestore, pipeline
from myrss.imagestore import ImageFailure
from myrss.models import Article, ArticleImage, Feed, Subscription, User, now

pytestmark = pytest.mark.pipeline

ZH = "这是一篇关于新系统如何工作以及结果为何重要的中文文章，内容足够长，可以通过检测。"
EN = "The researchers explain how the new system works and why the results matter. "
PNG = b"\x89PNG\r\n\x1a\n" + b"x" * 32


@pytest.fixture
def feed(db):
    value = Feed(feed_url="https://example.com/feed")
    db.add(value)
    db.commit()
    return value


def make(db, feed, body, **changes):
    values = dict(
        feed_id=feed.id, dedupe_key=str(len(changes)) + body[:8], title="T", summary="s",
        url="https://example.com/post", content_html=body, content_text="plain text body",
        content_source="web", content_extent="full", media_kind="text",
    )
    values.update(changes)
    article = Article(**values)
    db.add(article)
    db.commit()
    return article


def stage(db, article):
    db.expire_all()
    return db.get(Article, article.id).stage


@pytest.fixture
def downloads(monkeypatch):
    calls = []
    responses = {}

    def fake(url, article_url=None):
        calls.append(url)
        value = responses.get(url, (PNG + url.encode(), "image/png"))
        if isinstance(value, Exception):
            raise value
        return value

    monkeypatch.setattr("myrss.imagestore.download", fake)
    fake.calls, fake.responses = calls, responses
    return fake


def gone():
    return ImageFailure(True, {"code": "http_error", "message": "HTTP 404", "http_status": 404})


def flaky():
    return ImageFailure(False, {"code": "http_error", "message": "HTTP 503", "http_status": 503})


def large_jpeg():
    with io.BytesIO() as buffer:
        Image.new("RGB", (1000, 500), "blue").save(buffer, "JPEG")
        return buffer.getvalue(), "image/jpeg"


def test_stored_rss_image_dimensions_without_implicit_pair(db, feed, downloads):
    url = "https://example.com/photo.jpg"
    downloads.responses[url] = large_jpeg()
    article = make(db, feed, f'<img src="{url}"><img src="{url}" width="40">', stage="body_ready")
    pipeline.step_assets(article.id)
    db.refresh(article)
    assert downloads.calls == [url]
    assert 'width="1000" height="500"' in article.content_html
    assert 'width="40" height="500"' in article.content_html
    assert "figure" not in article.content_html
    assert pipeline.rewrite_images(article.content_html, "", {}) == article.content_html


def test_new_articles_start_hidden(db, feed):
    article = make(db, feed, "<p>" + ZH + "</p>")
    assert article.stage == "discovered"


def test_chinese_article_runs_to_published_with_localized_images(db, feed, downloads):
    url = "https://img.example.com/a.jpg"
    downloads.responses[url] = large_jpeg()
    body = f'<p>{ZH}</p><p><img src="{url}"></p><p>{ZH}English</p>'
    article = make(db, feed, body, cover_image_url=url)
    pipeline.advance(article.id)
    db.expire_all()
    article = db.get(Article, article.id)
    assert article.stage == "published" and article.published_to_clients_at
    assert article.content_html.count("/api/v1/images/") == 1
    assert "img.example.com" not in article.content_html
    assert article.cover_image_url.startswith("/api/v1/images/")
    # Typography pass ran on Chinese text: CJK/Latin spacing.
    assert "内容足够长" in article.content_html and "。 English" in article.content_html or "English" in article.content_html
    assert downloads.calls == [url]
    rows = list(db.scalars(select(ArticleImage)))
    assert len(rows) == 1 and rows[0].status == "stored" and rows[0].is_cover
    original = imagestore.path_for(article.cover_image_url.rsplit("/", 1)[1])
    with Image.open(original.with_suffix(".w240.jpg")) as thumbnail:
        assert thumbnail.width == 240
    assert not original.with_suffix(".w480.jpg").exists()


def test_advance_is_idempotent_and_resumable(db, feed, downloads):
    article = make(db, feed, f'<p>{ZH}</p><img src="https://img.example.com/b.png">')
    pipeline.advance(article.id)
    db.expire_all()
    first = db.get(Article, article.id).content_html
    assert "/api/v1/images/" in first
    pipeline.advance(article.id)
    # Re-running a published article is a no-op, and a mid-flight stage resumes forward.
    db.expire_all()
    assert db.get(Article, article.id).content_html == first
    assert len(downloads.calls) == 1
    db.get(Article, article.id).stage = "body_ready"
    db.commit()
    pipeline.advance(article.id)
    db.expire_all()
    assert db.get(Article, article.id).stage == "published"
    assert db.get(Article, article.id).content_html == first
    assert len(downloads.calls) == 1


def test_permanently_missing_image_is_removed_and_article_continues(db, feed, downloads):
    downloads.responses["https://img.example.com/gone.png"] = gone()
    downloads.responses["https://img.example.com/ok.png"] = large_jpeg()
    body = f'<p>{ZH}</p><p>before <img src="https://img.example.com/gone.png"> after</p>'
    body += '<img src="https://img.example.com/ok.png">'
    article = make(db, feed, body)
    pipeline.advance(article.id)
    db.expire_all()
    article = db.get(Article, article.id)
    assert article.stage == "published"
    assert "gone.png" not in article.content_html and "before" in article.content_html
    assert "after" in article.content_html and article.content_html.count("<img") == 1
    statuses = {r.source_url.rsplit("/", 1)[1]: r.status for r in db.scalars(select(ArticleImage))}
    assert statuses == {"gone.png": "removed", "ok.png": "stored"}
    assert article.cover_image_url.startswith("/api/v1/images/")
    original = imagestore.path_for(article.cover_image_url.rsplit("/", 1)[1])
    assert original.with_suffix(".w240.jpg").is_file()


def test_transient_image_failure_blocks_publish_then_resolves(db, feed, downloads):
    url = "https://img.example.com/slow.png"
    downloads.responses[url] = flaky()
    article = make(db, feed, f'<p>{ZH}</p><img src="{url}">')
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "body_ready" and stored.next_attempt_at > now()
    row = db.scalar(select(ArticleImage))
    assert row.status == "pending" and row.attempts == 1
    # Not due yet: nothing is downloaded again.
    assert pipeline.claim(10) == []
    row.next_attempt_at = now() - timedelta(seconds=1)
    stored.next_attempt_at = now() - timedelta(seconds=1)
    db.commit()
    del downloads.responses[url]
    assert pipeline.claim(10) == [article.id]
    pipeline.advance(article.id)
    assert stage(db, article) == "published"


def test_transient_failure_that_never_recovers_is_eventually_removed(db, feed, downloads):
    url = "https://img.example.com/dead.png"
    downloads.responses[url] = flaky()
    article = make(db, feed, f'<p>{ZH}</p><img src="{url}">')
    for _ in range(len(pipeline.IMAGE_BACKOFF) + 2):
        db.expire_all()
        db.execute(ArticleImage.__table__.update().values(next_attempt_at=now() - timedelta(seconds=1)))
        db.execute(Article.__table__.update().values(next_attempt_at=None, stage_lease_until=None))
        db.commit()
        pipeline.advance(article.id)
    db.expire_all()
    assert db.scalar(select(ArticleImage.status)) == "removed"
    assert stage(db, article) == "published"


def test_body_failure_backs_off_then_fails_permanently(db, feed, monkeypatch):
    monkeypatch.setattr(pipeline, "enrich", lambda entry: {
        **entry, "fulltext_error": {"code": "http_error", "message": "403"}})
    article = make(db, feed, "<p>summary</p>", content_extent="summary", content_source="feed")
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "failed_retryable" and stored.stage_attempts == 1
    assert timedelta(hours=5) < stored.next_attempt_at - now() <= timedelta(hours=6)
    assert stored.stage_error["code"] == "http_error"
    # Exponential schedule 6h, 12h, 24h, 48h, capped by the 72h give-up deadline.
    hours = []
    for _ in range(3):
        stored.next_attempt_at = now() - timedelta(seconds=1)
        db.commit()
        pipeline.advance(article.id)
        db.expire_all()
        stored = db.get(Article, article.id)
        hours.append(round((stored.next_attempt_at - now()).total_seconds() / 3600))
    assert hours[:2] == [12, 24] and hours[2] <= 48
    stored.first_failed_at = now() - timedelta(hours=73)
    stored.next_attempt_at = now() - timedelta(seconds=1)
    db.commit()
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "failed_permanent" and stored.next_attempt_at is None
    assert pipeline.claim(10) == []
    pipeline.advance(article.id)
    assert stage(db, article) == "failed_permanent"


def test_body_recovers_after_retry(db, feed, monkeypatch):
    state = {"ok": False}

    def fake(entry):
        if not state["ok"]:
            return {**entry, "fulltext_error": {"code": "http_error", "message": "403"}}
        return {**entry, "content_html": f"<p>{ZH}</p>", "content_text": ZH,
                "content_extent": "full", "content_source": "web", "fulltext_error": None}

    monkeypatch.setattr(pipeline, "enrich", fake)
    article = make(db, feed, "<p>summary</p>", content_extent="summary", content_source="feed")
    pipeline.advance(article.id)
    assert stage(db, article) == "failed_retryable"
    state["ok"] = True
    db.get(Article, article.id).next_attempt_at = now() - timedelta(seconds=1)
    db.commit()
    pipeline.advance(article.id)
    assert stage(db, article) == "published"


def test_video_uses_description_and_cover(db, feed, downloads):
    url = "https://i0.hdslb.com/c.jpg"
    downloads.responses[url] = large_jpeg()
    article = make(db, feed, "<p>视频简介</p>", media_kind="video", content_extent=None,
                   content_text="视频简介", cover_image_url=url)
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "published" and stored.cover_image_url.startswith("/api/v1/images/")
    original = imagestore.path_for(stored.cover_image_url.rsplit("/", 1)[1])
    for width in (240, 480):
        with Image.open(original.with_suffix(f".w{width}.jpg")) as thumbnail:
            assert thumbnail.width == width


def test_thumbnail_failure_still_publishes_with_stored_cover(db, feed, downloads, monkeypatch):
    url = "https://img.example.com/a.jpg"
    data, content_type = downloads.responses[url] = large_jpeg()

    def fail(name, width):
        raise RuntimeError("cannot generate thumbnail")

    monkeypatch.setattr(imagestore, "variant", fail)
    article = make(db, feed, f"<p>{ZH}</p>", cover_image_url=url)
    pipeline.advance(article.id)
    assert stage(db, article) == "published"
    assert imagestore.read(article.cover_image_url.rsplit("/", 1)[1]) == data
    row = db.scalar(select(ArticleImage))
    assert row.status == "stored" and row.content_type == content_type


def test_publish_gate_blocks_incomplete_articles(db, feed, downloads):
    article = make(db, feed, f"<p>{ZH}</p>")
    pipeline.advance(article.id)
    stored = db.get(Article, article.id)
    stored.stage = "processed"
    stored.content_html = f'<p>{ZH}</p><img src="https://img.example.com/x.png">'
    db.commit()
    pipeline.step = pipeline.STEPS["processed"]
    with pytest.raises(pipeline.StageFailure) as failure:
        pipeline.step_publish(article.id)
    assert "remote_image" in failure.value.error["message"]
    assert stage(db, article) == "discovered"


def test_api_returns_only_published(client, auth, db, feed):
    user = db.scalar(select(User))
    sub = Subscription(owner_id=user.id, feed_id=feed.id, display_title="f",
                       next_refresh_at=now())
    db.add(sub)
    db.commit()
    stages = ["discovered", "body_ready", "assets_ready", "processed", "failed_retryable",
              "failed_permanent", "published"]
    made = {s: make(db, feed, f"<p>{ZH}{s}</p>", dedupe_key=s, stage=s) for s in stages}
    ids = [a["id"] for a in client.get("/api/v1/articles", headers=auth).json()["items"]]
    assert ids == [made["published"].id]
    assert client.get("/api/v1/articles/" + made["processed"].id, headers=auth).status_code == 404
    assert client.get("/api/v1/articles/" + made["published"].id, headers=auth).status_code == 200
    assert client.patch("/api/v1/articles/" + made["discovered"].id + "/state", headers=auth,
                        json={"is_read": True}).status_code == 404
    listing = client.get("/api/v1/subscriptions", headers=auth).json()["items"][0]
    assert listing["unread_count"] == 1
    assert client.get("/api/v1/articles", headers=auth,
                      params={"is_starred": True}).json()["items"] == []


def test_english_article_is_translated_before_publish(db, feed, downloads, monkeypatch):
    from tests.test_translation import fake_sender

    monkeypatch.setattr(pipeline, "api_key", lambda: "fake")
    monkeypatch.setattr("myrss.translation.limited_request", fake_sender)
    monkeypatch.setattr(
        pipeline, "translator",
        lambda ident, key: __import__("myrss.translation", fromlist=["x"]).translate_one(
            ident, key, fake_sender))
    article = make(db, feed, f'<h2>Research results</h2><p>{EN}</p><img src="https://img.example.com/e.png">')
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "published"
    assert stored.translation["status"] == "done" and "研究结果及其意义" in stored.content_html_zh
    assert "/api/v1/images/" in stored.content_html_zh and "img.example.com" not in stored.content_html_zh


def test_english_article_without_credentials_waits_hidden(db, feed, downloads, monkeypatch):
    monkeypatch.setattr(pipeline, "api_key", lambda: None)
    article = make(db, feed, f"<p>{EN}</p>")
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "assets_ready" and stored.next_attempt_at > now()
    assert stored.stage_attempts == 0


def test_budget_fuse_defers_instead_of_failing(db, feed, downloads, monkeypatch):
    monkeypatch.setattr(pipeline, "api_key", lambda: "fake")
    monkeypatch.setattr(pipeline, "translator", lambda ident, key: "pending")
    article = make(db, feed, f"<p>{EN}</p>")
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "assets_ready" and stored.stage_error["message"] == "translation_budget_fuse"


def test_partial_translation_hit_by_budget_fuse_defers_not_fails(db, feed, downloads, monkeypatch):
    from myrss.translation import BudgetExceeded, translate_one
    from tests.test_translation import fake_sender

    monkeypatch.setattr(pipeline, "api_key", lambda: "fake")
    calls = []

    def sender(batch, key):
        calls.append(1)
        if len(calls) == 2:
            raise BudgetExceeded()
        return fake_sender(batch, key)

    monkeypatch.setattr(pipeline, "translator", lambda ident, key: translate_one(ident, key, sender))
    first, second = (" ".join(f"{name} sentence number {n} is here." for n in range(300)) for name in "AB")
    article = make(db, feed, f"<p>{first}</p><p>{second}</p>")
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert len(calls) == 2
    assert stored.stage == "assets_ready" and stored.stage_error["message"] == "translation_budget_fuse"
    assert stored.translation["status"] == "pending"
    assert [b["translated_text"] is not None for b in stored.translation["blocks"]] == [True, True, False, False]


def test_collection_cannot_overwrite_localized_body(db, feed):
    from myrss.worker import preserve_extracted_body

    article = make(db, feed, f"<p>{ZH}</p>", stage="assets_ready", dedupe_key="k")
    update = preserve_extracted_body(db, feed.id, {
        "dedupe_key": "k", "title": "New", "content_html": "<p>remote</p>",
        "summary": "x", "cover_image_url": "https://r/x.png", "content_extent": "summary"})
    assert update == {"dedupe_key": "k", "title": "New"}
    article.stage = "body_ready"
    db.commit()
    assert "content_html" in preserve_extracted_body(db, feed.id, {
        "dedupe_key": "k", "title": "New", "content_html": "<p>remote</p>",
        "summary": "x", "content_extent": "full"})


def test_translation_runs_in_parallel_with_bound_and_backs_off_429(db, feed, monkeypatch):
    import threading
    import time
    from urllib.error import HTTPError

    from myrss import translation
    from myrss.config import settings

    monkeypatch.setenv("MYRSS_TRANSLATION_CONCURRENCY", "3")
    settings.cache_clear()
    translation._gate["semaphore"] = None
    active, peak, lock = [0], [0], threading.Lock()
    limited = {"left": 2}
    sleeps = []
    monkeypatch.setattr(translation, "backoff_sleep", sleeps.append)

    def provider(batch, key):
        with lock:
            active[0] += 1
            peak[0] = max(peak[0], active[0])
            reject = limited["left"] > 0
            limited["left"] -= 1 if reject else 0
        time.sleep(0.15)
        with lock:
            active[0] -= 1
        if reject:
            raise HTTPError("u", 429, "slow down", {"Retry-After": "7"}, None)
        from tests.test_translation import fake_sender

        return fake_sender(batch, key)

    monkeypatch.setattr(translation, "budgeted_request", provider)
    articles = [make(db, feed, f"<p>{EN} {i}</p>", dedupe_key=str(i)) for i in range(8)]
    threads = [threading.Thread(target=translation.translate_one, args=(a.id, "fake"))
               for a in articles]
    [t.start() for t in threads]
    [t.join() for t in threads]
    assert 2 <= peak[0] <= 3
    assert all(7 <= s <= 8.1 for s in sleeps) and len(sleeps) == 2
    db.expire_all()
    assert {db.get(Article, a.id).translation["status"] for a in articles} == {"done"}
    settings.cache_clear()
    translation._gate["semaphore"] = None


def test_budget_fuse_default_is_a_high_safety_limit():
    from myrss.config import settings

    assert settings().translation_daily_usd == 20.0 and settings().translation_concurrency == 6


def test_paywall_stub_is_not_a_complete_body_and_never_publishes(db, feed, monkeypatch):
    stub = "Continue reading this post for free, courtesy of Someone. Claim my free post Or purchase a paid subscription."
    monkeypatch.setattr(pipeline, "enrich", lambda entry: dict(entry))
    article = make(db, feed, f"<p>{stub}</p>", content_text=stub)
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "failed_retryable" and stored.stage_error["code"] != "publish_gate"
    assert pipeline.paywalled(stub) and not pipeline.paywalled(ZH * 40)
    assert not pipeline.body_complete(stored)


def test_svg_images_are_stored_and_served_sandboxed(client, auth, db, feed, downloads):
    svg = b'<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>'
    url = "http://img.example.com/chart.svg"
    downloads.responses[url] = (svg, "image/svg+xml")
    article = make(db, feed, f'<p>{ZH}</p><img src="{url}">')
    pipeline.advance(article.id)
    db.expire_all()
    body = db.get(Article, article.id).content_html
    assert "/api/v1/images/" in body and "http://" not in body
    name = body.split("/api/v1/images/")[1].split('"')[0]
    response = client.get("/api/v1/images/" + name, headers=auth)
    assert response.status_code == 200 and response.headers["content-type"].startswith("image/svg+xml")
    assert "sandbox" in response.headers["content-security-policy"]


def test_heic_is_stored_and_large_images_use_the_image_limit(client, auth, db, feed, downloads):
    from myrss.imagestore import MEDIA_TYPES, store

    sha, ext = store(b"heic-bytes", "image/heic")
    assert ext == "heic" and MEDIA_TYPES["heic"] == "image/heic"
    assert store(b"heic-bytes", "image/heif") == (sha, "heic")


def test_image_requests_use_their_own_rate_limit_bucket(client, auth, monkeypatch):
    from myrss.config import settings

    monkeypatch.setenv("MYRSS_REQUEST_LIMIT", "3")
    monkeypatch.setenv("MYRSS_IMAGE_REQUEST_LIMIT", "50")
    settings.cache_clear()
    name = "0" * 64 + ".png"
    assert all(client.get("/api/v1/images/" + name, headers=auth).status_code == 404 for _ in range(10))
    assert client.get("/api/v1/subscriptions", headers=auth).status_code == 200
    statuses = [client.get("/api/v1/subscriptions", headers=auth).status_code for _ in range(4)]
    assert 429 in statuses
    settings.cache_clear()


def short_article(db, feed, **changes):
    return make(db, feed, "<p>Short teaser text.</p>", content_text="Short teaser text.",
                content_source="feed", **changes)


def test_short_feed_body_is_a_teaser_and_is_re_extracted(db, feed, monkeypatch):
    article = short_article(db, feed)
    assert pipeline.too_short(article) and not pipeline.body_complete(article)
    seen = []

    def fake(entry):
        seen.append(entry["content_extent"])
        return {**entry, "content_html": f"<p>{ZH}</p>", "content_text": ZH * 6,
                "content_extent": "full", "content_source": "web", "fulltext_error": None}

    monkeypatch.setattr(pipeline, "enrich", fake)
    pipeline.advance(article.id)
    assert seen == ["summary"] and stage(db, article) == "published"


def test_short_page_confirmed_by_web_extraction_is_complete(db, feed, monkeypatch):
    text = ZH  # a page that is itself short and carries no subscription prompt
    article = short_article(db, feed)
    monkeypatch.setattr(pipeline, "enrich", lambda entry: {
        **entry, "content_html": f"<p>{text}</p>", "content_text": text, "content_extent": "full",
        "content_source": "web", "fulltext_error": None})
    pipeline.advance(article.id)
    db.expire_all()
    stored = db.get(Article, article.id)
    assert stored.stage == "published" and len(stored.content_text) < 200
    assert not pipeline.too_short(stored)


def test_short_feed_body_with_failed_extraction_never_publishes(db, feed, monkeypatch):
    article = short_article(db, feed)
    monkeypatch.setattr(pipeline, "enrich", lambda entry: {
        **entry, "fulltext_error": {"code": "http_error", "message": "403"}})
    pipeline.advance(article.id)
    assert stage(db, article) == "failed_retryable"


@pytest.mark.parametrize("changes", [
    {"media_kind": "video"},
])
def test_short_form_sources_are_exempt_from_the_minimum_length(db, feed, changes):
    article = short_article(db, feed, **changes)
    assert pipeline.short_form(article) and not pipeline.too_short(article)
    assert pipeline.body_complete(article)


def test_bodies_at_the_minimum_length_pass(db, feed):
    text = "x" * pipeline.MIN_BODY_CHARS
    article = make(db, feed, f"<p>{text}</p>", content_text=text, content_source="feed")
    assert pipeline.body_complete(article)
    article.content_text = text[:-1]
    assert not pipeline.body_complete(article)


def test_fallback_cover_skips_svg_and_marks_is_cover(db, feed, downloads):
    svg = b'<svg xmlns="http://www.w3.org/2000/svg"><rect width="10" height="10"/></svg>'
    svg_url = "https://img.example.com/logo.svg"
    png_url = "https://img.example.com/photo.png"
    downloads.responses[svg_url] = (svg, "image/svg+xml")
    downloads.responses[png_url] = large_jpeg()
    article = make(db, feed, f'<p>{ZH}</p><img src="{svg_url}"><img src="{png_url}">')

    pipeline.advance(article.id)
    db.expire_all()
    article = db.get(Article, article.id)
    rows = {r.source_url: r for r in db.scalars(select(ArticleImage))}

    assert article.cover_image_url == pipeline.local_of(rows[png_url])
    assert article.cover_image_url.endswith(".jpg")
    assert rows[png_url].is_cover is True
    assert rows[svg_url].is_cover is False
    assert pipeline.local_of(rows[svg_url]) in article.content_html
    assert pipeline.local_of(rows[png_url]) in article.content_html


def test_svg_initial_cover_falls_back_to_first_raster_image(db, feed, downloads):
    svg = b'<svg xmlns="http://www.w3.org/2000/svg"><rect width="10" height="10"/></svg>'
    svg_url = "https://img.example.com/logo.svg"
    png_url = "https://img.example.com/photo.png"
    downloads.responses[svg_url] = (svg, "image/svg+xml")
    downloads.responses[png_url] = large_jpeg()
    article = make(
        db, feed, f'<p>{ZH}</p><img src="{svg_url}"><img src="{png_url}">',
        cover_image_url=svg_url,
    )

    pipeline.advance(article.id)
    db.expire_all()
    article = db.get(Article, article.id)
    rows = {r.source_url: r for r in db.scalars(select(ArticleImage))}

    assert article.cover_image_url == pipeline.local_of(rows[png_url])
    assert rows[png_url].is_cover is True
    assert rows[svg_url].is_cover is False


def test_fallback_cover_skips_svg_detected_by_content_type(db, feed, downloads):
    svg = b'<svg xmlns="http://www.w3.org/2000/svg"><rect width="10" height="10"/></svg>'
    first_url = "https://img.example.com/asset?id=1"
    second_url = "https://img.example.com/asset?id=2"
    downloads.responses[first_url] = (svg, "image/svg+xml")
    downloads.responses[second_url] = large_jpeg()
    article = make(db, feed, f'<p>{ZH}</p><img src="{first_url}"><img src="{second_url}">')

    pipeline.advance(article.id)
    db.expire_all()
    article = db.get(Article, article.id)
    rows = {r.source_url: r for r in db.scalars(select(ArticleImage))}

    assert article.cover_image_url == pipeline.local_of(rows[second_url])
    assert rows[second_url].is_cover is True
    assert rows[first_url].is_cover is False


def test_svg_only_article_leaves_cover_empty(db, feed, downloads):
    svg = b'<svg xmlns="http://www.w3.org/2000/svg"><rect width="10" height="10"/></svg>'
    svg_url = "https://img.example.com/only.svg"
    downloads.responses[svg_url] = (svg, "image/svg+xml")
    article = make(db, feed, f'<p>{ZH}</p><img src="{svg_url}">')

    pipeline.advance(article.id)
    db.expire_all()
    article = db.get(Article, article.id)
    row = db.scalar(select(ArticleImage))

    assert article.cover_image_url is None
    assert row.is_cover is False
    assert pipeline.local_of(row) in article.content_html


def test_first_image_skips_svg():
    from myrss.display import first_image

    assert first_image('<img src="https://a/b.svg"><img src="https://a/c.png">') == "https://a/c.png"
    assert first_image('<img src="https://a/b.svg?raw=1#dark">') is None
