from datetime import UTC, datetime, timedelta

import pytest
from sqlalchemy import select

from myrss.models import Article, Feed
from myrss.worker import browser_watermark, store_entries

SINCE = datetime.fromisoformat("2026-11-01T00:00:00+08:00")


def entry(key, stamp, browser):
    return {
        "dedupe_key": key,
        "url": "https://example.com/" + key,
        "title": key,
        "published_at": stamp,
        "summary": "",
        "browser_metadata": {"publication_verified": True} if browser else None,
    }


@pytest.mark.parametrize("browser", [False, True])
def test_boundary_fences_initial_collection_and_incremental_overlap(db, browser):
    feed = Feed(feed_url="https://rsshub.app/example", collect_since=SINCE)
    db.add(feed)
    db.flush()
    assert browser_watermark(db, feed.id) == SINCE.astimezone(UTC)
    entries = [
        entry("old", SINCE - timedelta(seconds=1), browser),
        entry("unknown", None, browser),
        entry("boundary", SINCE, browser),
        entry("newest", SINCE + timedelta(days=1), browser),
    ]
    assert store_entries(db, feed.id, entries, match_url=browser) == 2
    db.flush()
    later = SINCE + timedelta(days=1)
    assert store_entries(db, feed.id, [
        entry("missed-old", SINCE + timedelta(hours=1), browser),
        entry("same-second", later, browser),
        entry("new", later + timedelta(seconds=1), browser),
    ], match_url=browser) == 2
    assert set(db.scalars(select(Article.dedupe_key))) == {
        "boundary", "newest", "same-second", "new",
    }


@pytest.mark.parametrize("browser", [False, True])
def test_cutoff_rejects_old_updates_without_removing_existing_articles(db, browser):
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    old = SINCE - timedelta(days=1)
    store_entries(db, feed.id, [entry("legacy", old, browser)], match_url=browser)
    feed.collect_since = SINCE
    db.flush()
    assert browser_watermark(db, feed.id) == SINCE
    update = {**entry("legacy", old, browser), "title": "Must not replace"}
    assert store_entries(db, feed.id, [update], match_url=browser) == 0
    assert db.scalar(select(Article)).title == "legacy"


def test_unbounded_rss_still_accepts_older_and_unknown_entries(db):
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    store_entries(db, feed.id, [entry("latest", SINCE, False)])
    assert store_entries(db, feed.id, [
        entry("older", SINCE - timedelta(days=1), False),
        entry("unknown", None, False),
    ]) == 2
