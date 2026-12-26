from datetime import UTC, datetime, timedelta
from email.utils import format_datetime
from pathlib import Path

import pytest
from sqlalchemy import select

from myrss.collector import FetchError, parse_feed, plain
from myrss.fulltext import LEGACY_SUMMARY_LIMIT, ArticleExtractor
from myrss.models import Article, Feed, Subscription
from myrss.service import refresh_job
from myrss.worker import claim_task, execute_task

BODY = "This is the original article, with detailed evidence and many useful paragraphs. " * 12
PAGE = (
    "<html><body><nav>Menu</nav><article><h1>Original</h1><p>"
    + BODY
    + '</p><img src="/photo.jpg" onerror="alert(1)"><p><a href="../other">'
    + BODY
    + "</a></p><script>alert(1)</script></article></body></html>"
).encode()
RSS = b"""<rss version="2.0"><channel><title>Blog</title><item><guid>1</guid>
<title>Title</title><link>https://example.com/posts/1</link>
<description>Original summary</description></item></channel></rss>"""


def response(content=RSS):
    # Newly subscribed feeds only admit dated articles inside their collection window.
    stamp = format_datetime(datetime.now(UTC) + timedelta(seconds=1)).encode()
    content = content.replace(b"</item>", b"<pubDate>" + stamp + b"</pubDate></item>")
    return {
        "unchanged": False,
        "content": content,
        "url": "https://example.com/feed",
        "etag": "v1",
        "last_modified": None,
    }


def extractor(robots=b"User-agent: *\nAllow: /", page=PAGE, error=None):
    calls, sleeps = [], []
    clock = [100.0]

    def sleep(seconds):
        sleeps.append(seconds)
        clock[0] += seconds

    def fetcher(url, **kwargs):
        assert kwargs["public_only"] is True
        kwargs["before_request"](url)
        calls.append(url)
        if url.endswith("/robots.txt"):
            return {"content": robots, "url": url, "content_type": "text/plain"}
        if error:
            raise error
        return {"content": page, "url": url, "content_type": "text/html"}

    return ArticleExtractor(fetcher, lambda: clock[0], sleep), calls, sleeps


def entry():
    return parse_feed(RSS, "https://example.com/feed")["entries"][0]


def test_extract_preserves_images_links_summary_and_sanitizes():
    worker, calls, sleeps = extractor()
    value = worker.enrich(entry())
    assert value["content_extent"] == "full"
    assert value["content_source"] == "web" and value["fulltext_error"] is None
    assert value["summary"] == "Original summary"
    assert value["cover_image_url"] == "https://example.com/photo.jpg"
    assert 'href="https://example.com/other"' in value["content_html"]
    assert "<script" not in value["content_html"] and "onerror" not in value["content_html"]
    assert calls == ["https://example.com/robots.txt", "https://example.com/posts/1"]
    assert sleeps == [2.0]


@pytest.mark.parametrize(
    ("robots", "page", "error", "code"),
    [
        (b"User-agent: *\nDisallow: /posts", PAGE, None, "robots_denied"),
        (b"User-agent: *\nCrawl-delay: 45", PAGE, None, "robots_delay"),
        (b"User-agent: *\nAllow: /", b"<html><p>Short</p></html>", None, "extraction_incomplete"),
        (b"User-agent: *\nAllow: /", PAGE, FetchError("fetch_timeout", "timeout"), "fetch_timeout"),
    ],
)
def test_failures_preserve_summary_and_record_reason(robots, page, error, code):
    worker, _, _ = extractor(robots, page, error)
    original = entry()
    value = worker.enrich(original)
    assert value["content_extent"] == "summary"
    assert value["content_html"] == original["content_html"]
    assert value["summary"] == original["summary"]
    assert value["fulltext_error"]["code"] == code


def test_host_delay_and_retry_after():
    worker, calls, sleeps = extractor(b"User-agent: *\nCrawl-delay: 7")
    assert worker.enrich(entry())["content_extent"] == "full"
    assert worker.enrich(entry())["content_extent"] == "full"
    assert sleeps == [7.0, 7.0] and calls.count("https://example.com/robots.txt") == 1
    worker, _, _ = extractor(error=FetchError("rate_limited", "slow", True, 300, 429))
    assert worker.enrich(entry())["fulltext_error"]["code"] == "rate_limited"
    assert worker.enrich(entry())["fulltext_error"]["code"] == "host_cooldown"


@pytest.mark.unlocked
@pytest.mark.parametrize("legacy", [False, True])
def test_scheduled_only_304_retry_and_body_preservation(client, auth, db, monkeypatch, legacy):
    sub = client.post(
        "/api/v1/subscriptions", headers=auth, json={"feed_url": "https://example.com/feed"}
    ).json()
    subscription = db.get(Subscription, sub["id"])
    refresh_job(db, subscription.owner_id, [subscription], "manual")
    db.commit()
    worker, calls, _ = extractor()
    monkeypatch.setattr("myrss.fulltext.extractor", worker)
    execute_task(claim_task(), lambda *args: response())
    assert calls == []
    article = db.scalar(select(Article))
    assert article.content_extent == "summary"
    if legacy:
        article.content_extent = None
        article.media_kind = None
        db.commit()
    refresh_job(db, subscription.owner_id, [subscription], "scheduled")
    db.commit()
    execute_task(claim_task(), lambda *args: {"unchanged": True})
    db.expire_all()
    article = db.scalar(select(Article))
    assert article.content_extent == "full" and article.summary == "Original summary"
    refresh_job(db, subscription.owner_id, [subscription], "manual")
    db.commit()
    execute_task(claim_task(), lambda *args: response())
    db.expire_all()
    assert db.get(Article, article.id).content_extent == "full"
    listing = client.get("/api/v1/articles", headers=auth).json()["items"][0]
    detail = client.get("/api/v1/articles/" + article.id, headers=auth).json()
    assert listing["summary"] == detail["summary"] == "Original summary"
    assert listing["fulltext_error"] is None and detail["content_source"] == "web"


@pytest.mark.parametrize("title", ["赞同了回答：题", "赞同了文章：题", "赞同了张三的回答"])
def test_rsshub_upvote_overrides_detail_type(title):
    rss = RSS.replace(b"<title>Title</title>", ("<title>" + title + "</title>").encode())
    rss = rss.replace(b"https://example.com/posts/1", b"https://www.zhihu.com/question/1/answer/2")
    value = parse_feed(rss, "https://rsshub.app/zhihu/people/activities/person")["entries"][0]
    assert value["content_type"] == "upvote" and value["platform"] == "zhihu"


@pytest.mark.parametrize("legacy", [False, True])
def test_explicit_backfill(db, monkeypatch, legacy):
    from myrss.fulltext_backfill import backfill

    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, **entry())
    db.add(article)
    if legacy:
        article.content_extent = None
        article.media_kind = None
    db.commit()
    worker, _, _ = extractor()
    monkeypatch.setattr("myrss.fulltext_backfill.extractor", worker)
    assert backfill(feed_id=feed.id, limit=1) == {"succeeded": 1, "failed": 0}
    db.refresh(article)
    assert article.content_extent == "full"


def test_backfill_skips_legacy_full_feed_web_and_video(db, monkeypatch):
    from myrss.fulltext_backfill import backfill

    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    cases = [
        {"content_source": "web", "content_extent": None, "media_kind": None},
        {"content_text": "Full body beyond summary", "content_extent": None,
         "media_kind": None},
        {"content_extent": "summary", "media_kind": "video"},
        {"content_extent": None, "media_kind": None},
    ]
    articles = []
    for index, changes in enumerate(cases):
        value = {**entry(), "dedupe_key": str(index), **changes}
        article = Article(feed_id=feed.id, **value)
        db.add(article)
        articles.append(article)
    db.commit()
    worker, calls, _ = extractor()
    monkeypatch.setattr("myrss.fulltext_backfill.extractor", worker)
    assert backfill(feed_id=feed.id, limit=1) == {"succeeded": 1, "failed": 0}
    db.expire_all()
    assert [article.content_extent for article in articles] == [None, None, "summary", "full"]
    assert calls == ["https://example.com/robots.txt", "https://example.com/posts/1"]


@pytest.mark.parametrize(
    ("summary", "body", "eligible"),
    [
        ("Original summary", "Original summary", True),
        ("Original summary", "Original Summary", True),
        ("a" * 2000, "a" * 2500, True),
        ("Original summary", "Full body beyond summary", False),
    ],
)
def test_legacy_candidate_sql_matches_extractor(db, summary, body, eligible):
    from myrss.fulltext import summary_candidate, summary_candidate_filter

    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(
        feed_id=feed.id,
        **{**entry(), "summary": summary, "content_text": body,
           "content_extent": None, "media_kind": None},
    )
    db.add(article)
    db.commit()
    matches = list(db.scalars(select(Article.id).where(summary_candidate_filter(Article))))
    assert summary_candidate(article.__dict__) is eligible
    assert (article.id in matches) is eligible


@pytest.mark.parametrize(
    ("status", "code"), [(404, None), (403, None), (503, "robots_unavailable")]
)
def test_robots_http_failures(status, code):
    def fetcher(url, **kwargs):
        kwargs["before_request"](url)
        if url.endswith("robots.txt"):
            raise FetchError("http_error", "upstream error", http_status=status)
        return {"content": PAGE, "url": url, "content_type": "text/html"}

    worker = ArticleExtractor(fetcher, clock=lambda: 100, sleeper=lambda seconds: None)
    value = worker.enrich(entry())
    if code:
        assert value["fulltext_error"]["code"] == code
    else:
        assert value["content_extent"] == "full"


def test_redirect_destination_robots_checked():
    calls = []

    def fetcher(url, **kwargs):
        kwargs["before_request"](url)
        calls.append(url)
        if url.endswith("robots.txt"):
            robots = b"User-agent: *\n" + (
                b"Disallow: /" if "blocked.example" in url else b"Allow: /"
            )
            return {"content": robots}
        kwargs["before_request"]("https://blocked.example/private")
        pytest.fail("Redirect destination must be rejected before requesting article")

    worker = ArticleExtractor(fetcher, clock=lambda: 100, sleeper=lambda seconds: None)
    value = worker.enrich(entry())
    assert value["fulltext_error"]["code"] == "robots_denied"
    assert "https://blocked.example/robots.txt" in calls


def test_scheduled_failure_is_visible_without_failing_feed(client, auth, db, monkeypatch):
    sub = client.post(
        "/api/v1/subscriptions", headers=auth, json={"feed_url": "https://example.com/feed"}
    ).json()
    subscription = db.get(Subscription, sub["id"])
    refresh_job(db, subscription.owner_id, [subscription], "scheduled")
    db.commit()
    worker, _, _ = extractor(b"User-agent: *\nDisallow: /")
    monkeypatch.setattr("myrss.fulltext.extractor", worker)
    execute_task(claim_task(), lambda *args: response())
    value = client.get("/api/v1/articles", headers=auth).json()["items"][0]
    assert value["content_extent"] == "summary" and value["summary"] == "Original summary"
    assert value["fulltext_error"]["code"] == "robots_denied"
    detail = client.get("/api/v1/articles/" + value["id"], headers=auth).json()
    assert detail["fulltext_error"] == value["fulltext_error"]
    db.expire_all()
    assert db.get(Feed, subscription.feed_id).refresh_status == "ok"


@pytest.mark.parametrize(
    ("title", "expected"),
    [
        ("回答了问题", "answer"),
        ("发布了文章", "article"),
        ("获得 100 赞同", "answer"),
    ],
)
def test_other_zhihu_types_stay_distinct(title, expected):
    url = (
        "https://zhuanlan.zhihu.com/p/2"
        if expected == "article"
        else "https://www.zhihu.com/question/1/answer/2"
    )
    from myrss.display import display_metadata

    assert display_metadata(url, activity_title=title)["content_type"] == expected


def test_article_transport_never_uses_trusted_rsshub_channel(monkeypatch):
    from myrss.collector import fetch

    def trusted():
        pytest.fail('Article fetch must not inspect or use internal RSSHub origin')

    def public_resolver(*args, **kwargs):
        assert kwargs['trusted'] is False
        raise FetchError('blocked_address', 'test stops before any connection')

    monkeypatch.setattr('myrss.collector.trusted_rsshub', trusted)
    monkeypatch.setattr('myrss.collector.resolved_addresses', public_resolver)
    with pytest.raises(FetchError, match='test stops'):
        fetch('https://rsshub.app/zhihu/people/activities/test', public_only=True)


HN_STUB = '''<p>Article URL: <a href="https://example.com/posts/1">https://example.com/posts/1</a></p>
<p>Comments URL: <a href="https://news.ycombinator.com/item?id=123">https://news.ycombinator.com/item?id=123</a></p>
<p>Points: 42</p><p># Comments: 7</p>'''


def hn_entry(url="https://example.com/posts/1", extent="full"):
    from myrss.collector import plain

    return {**entry(), "url": url, "content_html": HN_STUB, "content_text": plain(HN_STUB),
            "summary": plain(HN_STUB), "content_extent": extent}


@pytest.mark.parametrize("extent", [None, "full", "summary"])
def test_hn_stub_external_url_footer_and_snippet(extent):
    worker, calls, _ = extractor()
    value = worker.enrich(hn_entry(extent=extent))
    assert calls[-1] == "https://example.com/posts/1"
    assert value["content_extent"] == "full"
    assert value["summary"].startswith("Original")
    assert "Article URL:" not in value["content_html"]
    assert 'Points: 42' in value["content_html"]
    assert 'item?id=123' in value["content_html"]
    assert "Points:" not in value["content_text"]


@pytest.mark.parametrize("url", [None, "https://news.ycombinator.com/item?id=123"])
def test_hn_article_url_fallback(url):
    worker, calls, _ = extractor()
    assert worker.enrich(hn_entry(url))["content_source"] == "web"
    assert calls[-1] == "https://example.com/posts/1"


def test_content_encoded_link_metadata_is_not_full():
    rss = RSS.replace(b'<rss version="2.0">', b'<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">')
    rss = rss.replace(b'</item>', ('<content:encoded><![CDATA[' + HN_STUB + ']]></content:encoded></item>').encode())
    assert parse_feed(rss, "https://hnrss.org/frontpage")["entries"][0]["content_extent"] == "summary"


@pytest.mark.parametrize("title", ["Ask HN: A question", "Show HN: My project"])
def test_hn_self_posts_extract_only_item_text(title):
    value = hn_entry("https://news.ycombinator.com/item?id=123")
    value["content_html"] = HN_STUB.replace("https://example.com/posts/1", value["url"])
    page = b'<html><div class="toptext">My short question?</div><table><tr><td>Comment must not be body</td></tr></table></html>'
    worker, calls, _ = extractor(page=page)
    result = worker.enrich({**value, "title": title})
    assert calls[-1] == value["url"]
    assert result["content_text"] == "My short question?"
    assert result["content_extent"] == "full"


def test_empty_hn_self_post_does_not_extract_comments():
    value = hn_entry("https://news.ycombinator.com/item?id=123")
    value["content_html"] = HN_STUB.replace("https://example.com/posts/1", value["url"])
    worker, _, _ = extractor(page=PAGE)
    assert worker.enrich(value)["fulltext_error"]["code"] == "hn_item_empty"


def test_link_dense_aggregator_stub_and_real_prose():
    from myrss.aggregator import stub

    assert stub('<p><a href="https://example.com">An article link with details</a> · 42</p>')
    assert not stub('<p>' + BODY + '<a href="https://example.com">source</a></p>')


@pytest.mark.unlocked
def test_hn_backfill_full_misclassified_stub_and_refresh(client, auth, db, monkeypatch):
    from myrss.fulltext_backfill import backfill
    from myrss.worker import preserve_extracted_body

    sub = client.post('/api/v1/subscriptions', headers=auth,
                      json={"feed_url": "https://hnrss.org/frontpage"}).json()
    subscription = db.get(Subscription, sub["id"])
    article = Article(feed_id=subscription.feed_id, **hn_entry())
    db.add(article)
    db.commit()
    worker, _, _ = extractor()
    monkeypatch.setattr('myrss.fulltext_backfill.extractor', worker)
    assert backfill(feed_id=subscription.feed_id) == {"succeeded": 1, "failed": 0}
    db.refresh(article)
    assert article.summary.startswith("Original")
    update = preserve_extracted_body(db, article.feed_id, hn_entry(extent="summary"))
    assert update["summary"].startswith("Original")
    assert 'content_html' not in update
    # Also repair list display for extracted articles whose stored summary is still the old stub.
    article.summary = hn_entry()["summary"]
    db.commit()
    listing = client.get('/api/v1/articles', headers=auth).json()["items"][0]
    detail = client.get('/api/v1/articles/' + article.id, headers=auth).json()
    assert listing["summary"].startswith("Original")
    assert BODY in detail["content_html"]


def test_backfill_limit_ignores_full_prose_with_links(db, monkeypatch):
    from myrss.fulltext_backfill import backfill

    feed = Feed(feed_url="https://hnrss.org/frontpage")
    db.add(feed)
    db.flush()
    full = Article(feed_id=feed.id, **{**entry(), "content_extent": "full",
                   "content_html": '<p>' + BODY + '<a href="https://example.com">Source</a></p>'})
    db.add(full)
    db.commit()
    target = Article(feed_id=feed.id, **{**hn_entry(), "dedupe_key": "target"})
    db.add(target)
    db.commit()
    worker, _, _ = extractor()
    monkeypatch.setattr('myrss.fulltext_backfill.extractor', worker)
    assert backfill(feed_id=feed.id, limit=1) == {"succeeded": 1, "failed": 0}
    db.refresh(target)
    db.refresh(full)
    assert target.content_source == "web" and full.content_source == "feed"


def test_existing_hn_self_post_text_needs_no_network():
    value = hn_entry("https://news.ycombinator.com/item?id=123")
    value["content_html"] = '<p>My question for the community?</p>' + HN_STUB.replace("https://example.com/posts/1", value["url"])
    worker, calls, _ = extractor(error=FetchError("robots_unavailable", "offline"))
    result = worker.enrich(value)
    assert calls == []
    assert result["content_text"] == "My question for the community?"
    assert result["content_source"] == "feed" and result["content_extent"] == "full"
    assert 'Points: 42' in result["content_html"]
    rss = RSS.replace(b'https://example.com/posts/1', value['url'].encode())
    rss = rss.replace(b'Original summary', ('<![CDATA[' + value['content_html'] + ']]>').encode())
    parsed = parse_feed(rss, 'https://hnrss.org/frontpage')['entries'][0]
    assert parsed['content_extent'] == 'full'
    assert parsed['summary'] == 'My question for the community?'


def test_hn_metadata_footer_from_legacy_plain_summary():
    from myrss.aggregator import footer

    value = footer({"summary": hn_entry()["summary"]})
    assert 'item?id=123' in value and 'Points: 42' in value
    assert 'Article URL:' not in value


def test_semantic_article_keeps_aside_details_code_and_responsive_images():
    page = (Path(__file__).parent / "fixtures/semantic-article.html").read_bytes()
    worker, _, _ = extractor(page=page)
    result = worker.enrich(entry())
    body = result["content_html"]
    assert result["fulltext_error"] is None
    for text in ("Model notes", "supplemental model note", "Preserve this list entry",
                 "preserve code", "expanded explanation", "<details>", "<aside>"):
        assert text in body
    for url in ("https://example.com/lazy.png", "https://example.com/large.png",
                "https://example.com/picture.webp"):
        assert url in body
    assert "Site navigation" not in body and "Outside footer" not in body
    assert "bad()" not in body and "onerror" not in body


def test_malformed_charset_declaration_does_not_prevent_extraction():
    page = PAGE.replace(b"<html>", b'<html><head><meta charset="utf-8,%3csvg width="></head>')
    worker, _, _ = extractor(page=page)
    result = worker.enrich(entry())
    assert result["fulltext_error"] is None
    assert BODY in result["content_text"]
    assert "https://example.com/photo.jpg" in result["content_html"]


def test_recall_recovers_sparse_landing_page_but_not_empty_main():
    prose = "<h1>Goodbye</h1><p>Unfollow accounts that do not follow you back.</p>" \
            "<p>Keep your friends and schedule old posts for deletion.</p>" \
            "<p>Pre-order today to upgrade your account next month.</p>"
    worker, _, _ = extractor(page=("<html><body>" + prose + "</body></html>").encode())
    value = worker.enrich({**entry(), "content_html": '<a href="https://example.com">Link</a>'})
    assert value["content_extent"] == "full"
    assert "schedule old posts" in value["content_text"]
    page = "<html><nav>" + BODY + "</nav><main><h1>Careers</h1><p>Join our team.</p></main></html>"
    from myrss.fulltext import recall_body
    assert len(recall_body(page, "https://example.com")) < 80


def long_feed_entry(size):
    body = "Feed body sentence with enough words. " * (size // 38 + 1)
    html = f"<p>{body}</p>"
    return {**entry(), "content_html": html, "content_text": plain(html),
            "summary": plain(html)[:2000], "content_source": "feed", "content_extent": "summary"}


def test_long_feed_body_not_beaten_by_web_is_accepted_as_full():
    worker, calls, _ = extractor()  # web text is ~1k chars
    original = long_feed_entry(LEGACY_SUMMARY_LIMIT * 2)
    assert len(original["content_text"]) > len(plain(PAGE.decode()))
    value = worker.enrich(original)
    assert calls[-1] == "https://example.com/posts/1"
    assert value["content_extent"] == "full" and value["fulltext_error"] is None
    assert value["content_source"] == "feed"
    for name in ("content_html", "content_text", "summary"):
        assert value[name] == original[name]


def test_short_feed_summary_not_beaten_by_web_still_incomplete():
    worker, _, _ = extractor(page=b"<html><body><article><p>" + BODY.encode()[:500] + b"</p></article></body></html>")
    original = {**long_feed_entry(LEGACY_SUMMARY_LIMIT // 2), "content_extent": "summary"}
    assert len(original["content_text"]) <= LEGACY_SUMMARY_LIMIT
    value = worker.enrich(original)
    assert value["content_extent"] == "summary"
    assert value["fulltext_error"]["code"] == "extraction_incomplete"


def test_longer_web_extraction_still_replaces_feed_body():
    worker, _, _ = extractor()
    original = long_feed_entry(LEGACY_SUMMARY_LIMIT // 2)
    value = worker.enrich(original)
    assert value["content_extent"] == "full" and value["content_source"] == "web"
    assert value["content_text"] != original["content_text"]
