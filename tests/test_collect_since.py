from datetime import UTC, datetime, timedelta

import pytest
from sqlalchemy import select

from myrss.models import Article, Feed
from myrss.worker import collection_watermark, store_entries

SINCE = datetime.fromisoformat("2026-11-01T00:00:00+08:00")


def entry(key, stamp):
    return {
        "dedupe_key": key,
        "url": "https://example.com/" + key,
        "title": key,
        "published_at": stamp,
        "summary": "",
    }


def test_boundary_fences_initial_collection_and_incremental_overlap(db):
    feed = Feed(feed_url="https://rsshub.app/example", collect_since=SINCE)
    db.add(feed)
    db.flush()
    assert collection_watermark(db, feed.id) == SINCE.astimezone(UTC)
    entries = [
        entry("old", SINCE - timedelta(seconds=1)),
        entry("unknown", None),
        entry("boundary", SINCE),
        entry("newest", SINCE + timedelta(days=1)),
    ]
    assert store_entries(db, feed.id, entries) == 2
    db.flush()
    later = SINCE + timedelta(days=1)
    assert store_entries(db, feed.id, [
        entry("missed-old", SINCE + timedelta(hours=1)),
        entry("same-second", later),
        entry("new", later + timedelta(seconds=1)),
    ]) == 2
    assert set(db.scalars(select(Article.dedupe_key))) == {
        "boundary", "newest", "same-second", "new",
    }


def test_cutoff_rejects_old_updates_without_removing_existing_articles(db):
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    old = SINCE - timedelta(days=1)
    store_entries(db, feed.id, [entry("legacy", old)])
    feed.collect_since = SINCE
    db.flush()
    assert collection_watermark(db, feed.id) == SINCE
    update = {**entry("legacy", old), "title": "Must not replace"}
    assert store_entries(db, feed.id, [update]) == 0
    assert db.scalar(select(Article)).title == "legacy"


def test_unbounded_rss_still_accepts_older_and_unknown_entries(db):
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    store_entries(db, feed.id, [entry("latest", SINCE)])
    assert store_entries(db, feed.id, [
        entry("older", SINCE - timedelta(days=1)),
        entry("unknown", None),
    ]) == 2


@pytest.mark.parametrize("backfill", [None, SINCE])
def test_subscription_defaults_to_now_and_rss_respects_explicit_backfill(db, monkeypatch, backfill):
    from myrss.models import User
    from myrss.service import add_subscription

    instant = SINCE + timedelta(days=2)
    monkeypatch.setattr("myrss.service.now", lambda: instant)
    owner = User(name="scope")
    db.add(owner)
    db.flush()
    sub, created = add_subscription(
        db, owner.id, "https://example.com/rss", None, None, collect_since=backfill,
    )
    assert created
    feed = db.get(Feed, sub.feed_id)
    boundary = backfill or instant
    assert feed.collect_since == boundary
    assert store_entries(db, feed.id, [
        entry("old", boundary - timedelta(seconds=1)),
        entry("unknown", None),
        entry("kept", boundary),
    ]) == 1
    assert list(db.scalars(select(Article.dedupe_key))) == ["kept"]
    add_subscription(db, owner.id, feed.feed_url, None, None, collect_since=SINCE)
    assert feed.collect_since == boundary


def test_scheduled_rss_does_not_extract_out_of_scope_articles(db, monkeypatch):
    from myrss.models import FeedTask, Job, JobItem, User
    from myrss.worker import extract_scheduled_articles

    owner = User(name="scope")
    feed = Feed(feed_url="https://example.com/rss", collect_since=SINCE)
    db.add_all([owner, feed])
    db.flush()
    task = FeedTask(feed_id=feed.id, status="running", generation=1)
    job = Job(owner_id=owner.id, type="refresh", trigger="scheduled")
    db.add_all([task, job])
    db.flush()
    db.add(JobItem(job_id=job.id, task_id=task.id))
    db.commit()
    seen = []
    monkeypatch.setattr("myrss.fulltext.summary_candidate", lambda value: True)
    monkeypatch.setattr("myrss.fulltext.extractor.enrich", lambda value: seen.append(value) or value)
    parsed = {"title": "RSS", "entries": [
        entry("old", SINCE - timedelta(seconds=1)),
        entry("unknown", None),
        entry("kept", SINCE),
    ]}
    result = extract_scheduled_articles((task.id, 1, feed.feed_url, None, None), parsed)
    assert [value["dedupe_key"] for value in seen] == ["kept"]
    assert [value["dedupe_key"] for value in result["entries"]] == ["kept"]
