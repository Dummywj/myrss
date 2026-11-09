import pytest

from myrss import pipeline
from myrss.collector import parse_feed, plain
from myrss.models import Article

QUANTA = '''<p>One of a human’s earliest developmental milestones is learning that objects
continue to exist even when they are out of sight. This familiar idea underlies how we
think about the physical world around us. This suggests — or at least, it suggested to
Albert Einstein — that the world is…</p>
<p><a href="https://www.quantamagazine.org/a-strange-quantum-theorem-has-killed-einsteins-reality-20261106/">Source</a></p>'''


def collected(body, url="https://www.quantamagazine.org/story/"):
    rss = f'''<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
    <channel><title>Test</title><item><title>Story</title><link>{url}</link>
    <content:encoded><![CDATA[{body}]]></content:encoded></item></channel></rss>'''
    return parse_feed(rss.encode(), "https://www.quantamagazine.org/feed/")["entries"][0]


def test_quanta_teaser_is_summary_and_previously_collected_full_body_is_incomplete():
    entry = collected(QUANTA)
    assert 200 < len(entry["content_text"]) < 1500
    assert entry["content_extent"] == "summary"
    article = Article(**{**entry, "content_extent": "full"})
    assert not pipeline.body_complete(article)
    assert "body_incomplete" in pipeline.publish_violations(article, None)
    article.content_source = "web"
    assert pipeline.body_complete(article)


@pytest.mark.parametrize("marker", ["…", "...", "[…]", "[...]"])
@pytest.mark.parametrize("label", [None, "Source", "Read more", "Continue reading", "Read the full story"])
def test_truncation_markers_with_optional_trailing_link(marker, label):
    body = "<p>" + "Some introductory prose. " * 15 + marker + "</p>"
    if label:
        body += f'<p><a href="https://example.com/story/">{label}</a></p>'
    entry = collected(body)
    assert entry["content_extent"] == "summary"
    assert not pipeline.body_complete(Article(**{**entry, "content_extent": "full"}))


@pytest.mark.parametrize("body", [
    "<p>" + "Full article prose. " * 300 + "…</p>",
    "<p>" + "Full article prose. " * 300 + '…</p><a href="/story/">Source</a>',
    "<p>" + "Full article prose. " * 15 + "… and the argument continues to its conclusion.</p>",
])
def test_full_feed_bodies_remain_complete(body):
    entry = collected(body)
    assert entry["content_extent"] == "full"
    assert pipeline.body_complete(Article(**entry))


@pytest.mark.parametrize("platform", ["zhihu", "bilibili"])
def test_short_form_truncated_posts_remain_full(platform):
    urls = {"zhihu": "https://www.zhihu.com/p/123", "bilibili": "https://www.bilibili.com/video/BV123"}
    entry = collected(QUANTA, urls[platform])
    assert entry["platform"] == platform
    assert entry["content_extent"] == "full"
    assert pipeline.body_complete(Article(**entry))


@pytest.mark.parametrize("platform", ["zhihu", "bilibili", "uestc"])
def test_short_form_platforms_are_exempt_at_the_gate(platform):
    article = Article(**{**collected(QUANTA), "platform": platform, "content_extent": "full"})
    assert pipeline.body_complete(article)


@pytest.mark.pipeline
def test_teaser_is_replaced_before_body_ready(db, monkeypatch):
    from myrss.models import Feed

    feed = Feed(feed_url="https://www.quantamagazine.org/feed/")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, **{**collected(QUANTA), "content_extent": "full"})
    db.add(article)
    db.commit()
    calls = []
    body = "<p>" + "Complete extracted article. " * 300 + "</p>"

    def extract(entry):
        calls.append(entry["content_extent"])
        return {**entry, "content_html": body, "content_text": plain(body),
                "content_source": "web", "content_extent": "full"}

    monkeypatch.setattr(pipeline, "enrich", extract)
    pipeline.step_body(article.id)
    db.refresh(article)
    assert calls == ["summary"]
    assert article.stage == "body_ready"
    assert article.content_source == "web" and article.content_html == body
