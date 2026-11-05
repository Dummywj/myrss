import json
from pathlib import Path

import pytest

from myrss.agent_contract import BrowserResult, FeedItem
from myrss.browser_content import article_entries
from myrss.collector import FetchError, parse_feed
from myrss.display import image_referer
from myrss.errors import Problem
from myrss.models import Article, Feed, Subscription, now


def feed_item(body, extra="", url="https://www.zhihu.com/question/1/answer/2"):
    return parse_feed(
        (
            """<rss version="2.0" xmlns:media="http://search.yahoo.com/mrss/"
      xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel><title>源</title>
      <item><guid>x</guid><title>题</title><link>"""
            + url
            + """</link>"""
            + body
            + extra
            + "</item></channel></rss>"
        ).encode(),
        "https://example.com/feed",
    )["entries"][0]


def test_full_rss_preserves_inline_images_and_first_cover():
    entry = feed_item(
        """<content:encoded><![CDATA[<p>完整原文</p><img data-src="/first.jpg"
    onerror="bad()"><p>下文</p><img src="https://pic.example/second.jpg"><script>bad()</script>
    ]]></content:encoded>""",
        '<media:thumbnail url="https://pic.example/thumbnail.jpg"/>',
    )
    assert entry["cover_image_url"] == "https://www.zhihu.com/first.jpg"
    assert entry["content_html"].count("<img ") == 2
    assert "onerror" not in entry["content_html"] and "<script" not in entry["content_html"]
    assert entry["content_extent"] == "full"
    assert entry["platform"] == "zhihu" and entry["content_type"] == "answer"
    assert entry["media_kind"] == "text"


def test_summary_no_image_and_video_thumbnail():
    entry = feed_item(
        "<description>只有摘要</description>",
        '<enclosure url="https://pic.example/ad.jpg" type="image/jpeg"/>',
    )
    assert entry["cover_image_url"] is None and entry["content_extent"] == "summary"
    entry = feed_item(
        '<description><![CDATA[<img src="/body.jpg">]]></description>',
        '<media:thumbnail url="https://i0.hdslb.com/cover.jpg"/>',
        "https://www.bilibili.com/video/BV123",
    )
    assert entry["media_kind"] == "video"
    assert entry["cover_image_url"] == "https://i0.hdslb.com/cover.jpg"


@pytest.mark.parametrize("access", ["public", "session_required", "signed"])
def test_browser_original_body_and_public_images(access):
    value = json.loads(
        (Path(__file__).parents[1] / "examples/browser-agent-result.json").read_text()
    )
    item = value["items"][0]
    value["assets"] = [
        {
            "id": "pic",
            "kind": "image",
            "url": "https://pic.example/original.jpg",
            "mime_type": "image/jpeg",
            "width": None,
            "height": None,
            "access": access,
            "evidence_ids": item["evidence_ids"],
        }
    ]
    item["blocks"] = [
        {"type": "text", "text": "第一段"},
        {"type": "media", "asset_id": "pic", "alt": "图片", "caption": None},
        {"type": "text", "text": "末段"},
    ]
    item["content_extent"] = "full"
    item["introduction"] = "独立简介"
    result = article_entries(BrowserResult.model_validate(value))["entries"][0]
    assert result["summary"] == "独立简介"
    if access == "public":
        assert (
            result["content_html"]
            == '<p>第一段</p><img src="https://pic.example/original.jpg" alt="图片"><p>末段</p>'
        )
        assert result["content_extent"] == "full"
        assert result["cover_image_url"] == "https://pic.example/original.jpg"
    else:
        assert result["content_html"] == "<p>第一段</p><p>末段</p>"
        assert result["content_extent"] == "summary" and result["cover_image_url"] is None


@pytest.mark.parametrize(
    "url",
    [
        "http://pic.zhimg.com/x",
        "https://zhimg.com.evil.test/x",
        "https://127.0.0.1/x",
        "https://pic.zhimg.com:8443/x",
    ],
)
def test_proxy_host_restrictions(url):
    with pytest.raises(Problem):
        image_referer(url)


def test_proxy_auth_and_response(client, auth, db):
    from myrss.imagestore import store
    from myrss.models import ArticleImage

    url = "https://pic.zhimg.com/x"
    assert client.get("/api/v1/images/proxy", params={"url": url}).status_code == 401
    # Nothing is fetched from the network at request time: unknown URLs are simply absent.
    assert client.get("/api/v1/images/proxy", params={"url": url}, headers=auth).status_code == 404
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key="1", title="t", summary="s")
    db.add(article)
    db.flush()
    sha, ext = store(b"fake-image", "image/png")
    db.add(ArticleImage(article_id=article.id, source_url=url, status="stored", sha256=sha, ext=ext))
    db.commit()
    response = client.get("/api/v1/images/proxy", params={"url": url}, headers=auth)
    assert response.status_code == 200 and response.content == b"fake-image"
    assert response.headers["content-type"] == "image/png"
    direct = client.get(f"/api/v1/images/{sha}.{ext}", headers=auth)
    assert direct.status_code == 200 and direct.content == b"fake-image"
    assert client.get(f"/api/v1/images/{sha}.{ext}").status_code == 401
    assert client.get("/api/v1/images/../etc.png", headers=auth).status_code in {404, 422}
    assert client.get("/api/v1/images/" + "0" * 64 + ".png", headers=auth).status_code == 404


def test_article_optional_metadata_api(client, auth, db):
    from sqlalchemy import select

    from myrss.models import User

    owner = db.scalar(select(User)).id
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    db.add(
        Subscription(
            owner_id=owner,
            feed_id=feed.id,
            display_title="源",
            next_refresh_at=now(),
        )
    )
    article = Article(
        feed_id=feed.id,
        dedupe_key="display",
        title="题",
        summary="简介",
        content_html='<p>正文<img src="https://pic.zhimg.com/a.jpg"></p>',
        content_type="answer",
        platform="zhihu",
        media_kind="text",
        cover_image_url="https://pic.zhimg.com/a.jpg",
        content_extent="full",
    )
    db.add(article)
    db.commit()
    item = client.get("/api/v1/articles", headers=auth).json()["items"][0]
    assert (
        item["content_type_label"] == "回答" and item["cover_image_url"] == article.cover_image_url
    )
    assert item["content_extent"] == "full"
    detail = client.get("/api/v1/articles/" + article.id, headers=auth).json()
    assert "<img" in detail["content_html"]
    assert "cover_image_url" not in FeedItem.model_json_schema()["required"]


@pytest.mark.parametrize(
    "response,expected",
    [
        (
            b"HTTP/1.1 302 Found\r\nLocation: https://127.0.0.1/private\r\nContent-Length: 0\r\n\r\n",
            "blocked_address",
        ),
        (
            b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 4\r\n\r\nhtml",
            "invalid_image",
        ),
    ],
)
def test_image_fetch_rechecks_redirect_and_mime(monkeypatch, response, expected):
    import io
    import socket

    from myrss.collector import fetch

    sent, connected = [], []

    class Socket:
        def settimeout(self, value):
            pass

        def connect(self, address):
            connected.append(address)

        def getpeername(self):
            return connected[-1]

        def sendall(self, data):
            sent.append(data)

        def makefile(self, *args):
            return io.BytesIO(response)

        def close(self):
            pass

    class TLS:
        def wrap_socket(self, sock, **kwargs):
            return sock

    monkeypatch.setattr(
        "myrss.collector.resolved_addresses",
        lambda *args, **kwargs: [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", 443)),
        ],
    )
    monkeypatch.setattr("myrss.collector.socket.socket", lambda *args: Socket())
    monkeypatch.setattr("myrss.collector.ssl.create_default_context", TLS)
    with pytest.raises(FetchError) as error:
        fetch("https://pic.zhimg.com/a", image=True)
    assert error.value.code == expected
    assert connected == [("93.184.216.34", 443)]
    assert b"Referer: https://www.zhihu.com/" in sent[0]
    assert b"Authorization:" not in sent[0]


@pytest.mark.unlocked
def test_browser_full_body_replaces_legacy_introduction_and_survives_partial(db):
    from myrss.worker import store_entries

    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(
        feed_id=feed.id,
        dedupe_key="legacy",
        title="题",
        summary="已验证简介",
        url="https://www.zhihu.com/answer/123",
        content_html="<p>旧简介</p>",
        content_extent=None,
        browser_metadata={"introduction_verified": True},
    )
    db.add(article)
    db.flush()
    entry = {
        "dedupe_key": "new",
        "url": article.url,
        "published_at": None,
        "content_html": "<p>完整正文</p>",
        "content_extent": "full",
        "summary": "",
        "browser_metadata": {},
    }
    store_entries(db, feed.id, [entry], match_url=True)
    assert article.content_html == "<p>完整正文</p>" and article.summary == "已验证简介"
    store_entries(
        db,
        feed.id,
        [{**entry, "content_extent": "summary", "content_html": "<p>节选</p>"}],
        match_url=True,
    )
    assert article.content_extent == "full" and article.content_html == "<p>完整正文</p>"


def test_srcset_keeps_commas_inside_cdn_urls_and_recovers_wrapped_origin():
    from myrss.display import image_url, sanitize_html

    cdn = "https://substackcdn.com/image/fetch/w_1456,c_limit,f_auto/https%3A%2F%2Fs3.example.com%2Fa_1.png"
    html = sanitize_html(f'<img srcset="{cdn} 1456w, {cdn} 848w">', "https://blog.example.com/p/x")
    # The commas survive the srcset split and the wrapped origin image is what gets stored.
    assert html == '<img src="https://s3.example.com/a_1.png" alt="">'
    assert sanitize_html('<img srcset="a.jpg 1x,b.jpg 2x">', "https://e.com/")  == '<img src="https://e.com/b.jpg" alt="">'
    # Already-stored tail fragments still resolve to the real origin image.
    broken = "/p/fl_progressive:steep/https%3A%2F%2Fs3.example.com%2Fa_1.png"
    assert image_url(broken, "https://blog.example.com/p/x") == "https://s3.example.com/a_1.png"
    assert image_url("/img/a.png", "https://blog.example.com/p/x") == "https://blog.example.com/img/a.png"
