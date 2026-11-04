from datetime import UTC, datetime, timedelta

import pytest
from sqlalchemy import select
from test_collection import subscribe

from myrss.browser_dates import publication_date
from myrss.models import Article, ArticleState, Feed, now
from myrss.service import cursor_encode
from myrss.worker import browser_watermark, store_entries


def entry(url, date, verified=True):
    return dict(
        dedupe_key=url.rsplit("/", 1)[-1],
        title=url,
        url=url,
        author="Author",
        published_at=date,
        summary="",
        content_text=None,
        content_html=None,
        content_source="none",
        browser_metadata={"publication_verified": verified},
    )


def test_watermark_same_second_unknown_old_future_and_backfill(client, auth, db):
    feed = subscribe(client, auth)["feed_id"]
    # These legacy repair fixtures explicitly use an unbounded history.
    db.get(Feed, feed).collect_since = None
    db.flush()
    stamp = now() - timedelta(days=1)
    assert store_entries(db, feed, [entry("https://x.test/first", stamp)], match_url=True) == 1
    db.flush()
    assert browser_watermark(db, feed) == stamp
    values = [
        entry("https://x.test/equal", stamp),
        entry("https://x.test/older", stamp - timedelta(days=1)),
        entry("https://x.test/unknown", None),
    ]
    values += [entry(f"https://x.test/new{i}", stamp + timedelta(seconds=i + 1)) for i in range(15)]
    assert store_entries(db, feed, values, match_url=True) == 16
    assert db.scalar(select(Article.id).where(Article.url == "https://x.test/unknown")) is None
    db.flush()
    assert store_entries(db, feed, values, match_url=True) == 0
    article = db.scalar(select(Article).where(Article.url == "https://x.test/first"))
    ident = article.id
    backfill = entry("https://x.test/first", stamp - timedelta(days=3))
    assert store_entries(db, feed, [backfill], match_url=True) == 0
    assert article.id == ident and article.published_at == backfill["published_at"]
    # Existing unverified/future legacy metadata cannot poison the boundary.
    article.published_at = now() + timedelta(days=300)
    db.flush()
    assert browser_watermark(db, feed) == stamp + timedelta(seconds=15)


def test_first_collection_keeps_unknown_without_advancing_watermark(client, auth, db):
    feed = subscribe(client, auth)["feed_id"]
    # These legacy repair fixtures explicitly use an unbounded history.
    db.get(Feed, feed).collect_since = None
    db.flush()
    assert store_entries(db, feed, [entry("https://x.test/unknown", None)], match_url=True) == 1
    db.flush()
    assert browser_watermark(db, feed) is None
    assert db.scalar(select(Article.published_at)) is None


def test_full_dates_and_timezone():
    assert publication_date("10月22日") is None
    assert publication_date("昨天") is None
    assert publication_date("2026-10-22 12:00:01").astimezone(UTC) == datetime(
        2026, 10, 22, 4, 0, 1, tzinfo=UTC
    )
    assert publication_date("2026-10-22T04:00:01Z") == publication_date("1792641601")


def test_sort_null_pagination_state_change_and_legacy_cursor(client, auth, db):
    feed = subscribe(client, auth)["feed_id"]
    # These legacy repair fixtures explicitly use an unbounded history.
    db.get(Feed, feed).collect_since = None
    db.flush()
    stamp = now() - timedelta(days=1)
    store_entries(
        db,
        feed,
        [
            entry("https://x.test/a", None),
            entry("https://x.test/b", stamp),
            entry("https://x.test/c", stamp),
            entry("https://x.test/d", stamp + timedelta(hours=1)),
        ],
    )
    db.commit()
    values = list(db.scalars(select(Article)))
    read = next(a for a in values if a.url.endswith("/d"))
    client.patch(f"/api/v1/articles/{read.id}/state", headers=auth, json={"is_read": True})
    page = client.get("/api/v1/articles?limit=2", headers=auth).json()
    assert [a["id"] for a in page["items"]] == sorted(
        a.id for a in values if a.url.endswith(("/b", "/c"))
    )
    second = client.get(
        "/api/v1/articles", headers=auth, params={"cursor": page["next_cursor"], "limit": 2}
    ).json()
    assert [a["url"] for a in second["items"]] == ["https://x.test/a", "https://x.test/d"]
    client.patch(
        f"/api/v1/articles/{page['items'][0]['id']}/state", headers=auth, json={"is_read": True}
    )
    assert (
        client.get("/api/v1/articles", headers=auth, params={"cursor": page["next_cursor"]}).json()[
            "code"
        ]
        == "invalid_cursor"
    )
    owner = db.scalar(select(ArticleState.owner_id))
    legacy = cursor_encode(
        [owner, "articles", None, None, None, None],
        {"upper": now().isoformat(), "time": stamp.isoformat(), "id": read.id},
    )
    assert (
        client.get("/api/v1/articles", headers=auth, params={"cursor": legacy}).status_code == 400
    )


def test_canonical_url_backfill_preserves_user_state_and_partial_boundary(client, auth, db):
    from myrss.auth import digest
    from myrss.models import ApiToken

    feed = subscribe(client, auth)["feed_id"]
    # These legacy repair fixtures explicitly use an unbounded history.
    db.get(Feed, feed).collect_since = None
    db.flush()
    stamp = now() - timedelta(days=3)
    original = entry("https://www.bilibili.com/video/BVabc/?spm_id_from=tracking", stamp)
    store_entries(db, feed, [original], match_url=True)
    db.flush()
    article = db.scalar(select(Article))
    ident = article.id
    owner = db.scalar(select(ApiToken.owner_id).where(ApiToken.digest == digest("test-token")))
    db.add(ArticleState(owner_id=owner, article_id=ident, is_read=True, is_starred=True))
    newer = entry("https://www.bilibili.com/video/BVabc", stamp + timedelta(days=1))
    newer["browser_metadata"]["watermark_eligible"] = False
    assert store_entries(db, feed, [newer], match_url=True) == 0
    db.commit()
    state = db.scalar(select(ArticleState).where(ArticleState.article_id == ident))
    assert db.scalar(select(Article.id)) == ident and state.is_read and state.is_starred
    assert browser_watermark(db, feed) is None


def test_partial_batches_skip_known_then_complete_promotes_watermark(client, auth, db):
    from myrss.worker import promote_browser_watermark

    feed = subscribe(client, auth)["feed_id"]
    # These legacy repair fixtures explicitly use an unbounded history.
    db.get(Feed, feed).collect_since = None
    db.flush()
    stamp = now() - timedelta(days=1)
    candidates = [
        entry(f"https://x.test/batch{i}", stamp + timedelta(seconds=20 - i)) for i in range(20)
    ]
    for e in candidates[:12]:
        e["browser_metadata"]["watermark_eligible"] = False
    assert store_entries(db, feed, candidates[:12], match_url=True) == 12
    db.flush()
    assert browser_watermark(db, feed) is None
    known = set(db.scalars(select(Article.url).where(Article.feed_id == feed)))
    remaining = [e for e in candidates if e["url"] not in known]
    assert len(remaining) == 8
    assert store_entries(db, feed, remaining, match_url=True) == 8
    db.flush()
    promote_browser_watermark(db, feed)
    db.flush()
    assert browser_watermark(db, feed) == stamp + timedelta(seconds=20)
    known = set(db.scalars(select(Article.url).where(Article.feed_id == feed)))
    assert (
        store_entries(db, feed, [e for e in candidates if e["url"] not in known], match_url=True)
        == 0
    )


def test_partial_unreadable_metadata_preserves_verified_content(client, auth, db):
    feed = subscribe(client, auth)["feed_id"]
    # These legacy repair fixtures explicitly use an unbounded history.
    db.get(Feed, feed).collect_since = None
    db.flush()
    stamp = now() - timedelta(days=1)
    initial = entry("https://x.test/preserve", stamp)
    initial.update(summary="真实简介", content_text="真实简介")
    initial["browser_metadata"].update(
        author_verified=True, introduction_verified=True, introduction_kind="generated"
    )
    store_entries(db, feed, [initial], match_url=True)
    db.flush()
    partial = entry(initial["url"], None, verified=False)
    partial["author"] = None
    store_entries(db, feed, [partial], match_url=True)
    a = db.scalar(select(Article))
    assert a.published_at == stamp and a.author == "Author" and a.summary == "真实简介"
    assert (
        a.browser_metadata["publication_verified"] and a.browser_metadata["introduction_verified"]
    )
    assert a.browser_metadata["author_verified"]


@pytest.mark.unlocked
def test_partial_repair_clears_unverified_legacy_blurb_and_date(client, auth, db):
    feed = subscribe(client, auth)["feed_id"]
    # These legacy repair fixtures explicitly use an unbounded history.
    db.get(Feed, feed).collect_since = None
    db.flush()
    article = Article(
        feed_id=feed,
        dedupe_key="legacy",
        title="Old",
        url="https://x.test/legacy",
        summary="列表截断文字",
        author="正文中提及的错误作者",
        published_at=now() + timedelta(days=30),
        content_source="web",
    )
    db.add(article)
    db.flush()
    ident = article.id
    partial = entry(article.url, None, verified=False)
    partial["author"] = None
    assert store_entries(db, feed, [partial], match_url=True) == 0
    assert article.id == ident and article.published_at is None and article.summary == ""
    assert article.author is None


def test_partial_same_trusted_date_keeps_established_watermark(client, auth, db):
    feed = subscribe(client, auth)["feed_id"]
    # These legacy repair fixtures explicitly use an unbounded history.
    db.get(Feed, feed).collect_since = None
    db.flush()
    stamp = now() - timedelta(days=1)
    value = entry("https://x.test/same", stamp)
    store_entries(db, feed, [value], match_url=True)
    db.flush()
    value["browser_metadata"]["watermark_eligible"] = False
    store_entries(db, feed, [value], match_url=True)
    db.flush()
    assert browser_watermark(db, feed) == stamp
