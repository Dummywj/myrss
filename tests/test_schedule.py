import os
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from zoneinfo import ZoneInfo

import pytest
from sqlalchemy import func, select

from myrss.auth import digest
from myrss.models import ApiToken, CollectionSchedule, FeedTask, Job, Subscription, User, now
from myrss.schedule import latest_slot, next_slot
from myrss.service import add_subscription, next_refresh
from myrss.worker import schedule


@pytest.mark.parametrize(
    ("at", "latest", "following"),
    [
        ("2026-11-04T02:59:59+08:00", "2026-11-03T07:00:00+00:00", "2026-11-03T19:00:00+00:00"),
        ("2026-11-04T03:00:00+08:00", "2026-11-03T19:00:00+00:00", "2026-11-04T07:00:00+00:00"),
        ("2026-11-04T14:59:59+08:00", "2026-11-03T19:00:00+00:00", "2026-11-04T07:00:00+00:00"),
        ("2026-11-04T15:00:00+08:00", "2026-11-04T07:00:00+00:00", "2026-11-04T19:00:00+00:00"),
        ("2026-12-31T23:59:59+08:00", "2026-12-31T07:00:00+00:00", "2026-12-31T19:00:00+00:00"),
    ],
)
def test_beijing_slots(at, latest, following):
    instant = datetime.fromisoformat(at)
    assert latest_slot(instant) == datetime.fromisoformat(latest)
    assert next_slot(instant) == datetime.fromisoformat(following)
    assert next_refresh(after=instant) == next_slot(instant)


@pytest.mark.parametrize("host_zone", ["UTC", "America/Los_Angeles", "Asia/Tokyo"])
def test_host_timezone_and_dst_do_not_change_slots(monkeypatch, host_zone):
    original = os.environ.get("TZ")
    monkeypatch.setenv("TZ", host_zone)
    time.tzset()
    try:
        for instant in [datetime(2026, 3, 8, 10, tzinfo=UTC), datetime(2026, 11, 1, 9, tzinfo=UTC)]:
            assert next_slot(instant).hour == 19
            assert next_slot(instant.astimezone(ZoneInfo(host_zone))) == next_slot(instant)
    finally:
        if original is None:
            os.environ.pop("TZ", None)
        else:
            os.environ["TZ"] = original
        time.tzset()


def test_naive_time_is_rejected():
    with pytest.raises(ValueError):
        next_slot(datetime(2026, 11, 4))


def setup_subscriptions(db):
    user = User(name="schedule")
    db.add(user)
    db.flush()
    sub, _ = add_subscription(db, user.id, "https://example.com/rss", None, None)
    sub.next_refresh_at = now() + timedelta(days=30)
    db.commit()
    return sub


def test_restart_and_multi_day_catchup_once(db, monkeypatch):
    sub = setup_subscriptions(db)
    instant = datetime(2026, 11, 4, 8, tzinfo=UTC)
    monkeypatch.setattr("myrss.worker.now", lambda: instant)
    schedule()
    schedule()  # Fresh sessions simulate process restart, cursor survives.
    assert db.scalar(select(func.count()).select_from(Job)) == 1
    # Complete existing task so the next slot can create a fresh one.
    db.scalar(select(FeedTask)).status = "succeeded"
    db.commit()
    instant += timedelta(days=4)
    schedule()
    schedule()
    assert db.scalar(select(func.count()).select_from(Job)) == 2
    db.expire_all()
    assert db.get(CollectionSchedule, "beijing").last_slot_at == latest_slot(instant)
    # A stale per-feed date never triggers another collection within a slot.
    sub.next_refresh_at = instant - timedelta(days=20)
    db.commit()
    schedule()
    assert db.scalar(select(func.count()).select_from(Job)) == 2


def test_concurrent_schedulers_enqueue_once(db):
    setup_subscriptions(db)
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(lambda _: schedule(), range(2)))
    assert db.scalar(select(func.count()).select_from(Job)) == 1
    assert db.scalar(select(func.count()).select_from(FeedTask)) == 1


def test_enqueue_and_cursor_rollback_together(db, monkeypatch):
    setup_subscriptions(db)
    from myrss.worker import refresh_job

    def fail(*args):
        refresh_job(*args)
        raise RuntimeError("crash before commit")

    with monkeypatch.context() as patch:
        patch.setattr("myrss.worker.refresh_job", fail)
        with pytest.raises(RuntimeError):
            schedule()
    assert db.get(CollectionSchedule, "beijing") is None
    assert db.scalar(select(func.count()).select_from(Job)) == 0
    schedule()
    assert db.scalar(select(func.count()).select_from(Job)) == 1


def test_client_reads_import_and_subscription_never_collect(client, auth, db):
    sub = client.post(
        "/api/v1/subscriptions", headers=auth, json={"feed_url": "https://example.com/rss"}
    ).json()
    assert sub["initial_refresh_job_id"] is None
    for path in ["/me", "/subscriptions", "/articles", "/groups", "/settings"]:
        assert client.get("/api/v1" + path, headers=auth).status_code == 200
    from myrss.worker import process_import

    client.post(
        "/api/v1/imports/opml",
        headers=auth,
        files={
            "file": (
                "a.opml",
                b'<opml><body><outline xmlUrl="https://another.example/rss"/></body></opml>',
            )
        },
    )
    assert process_import()
    assert db.scalar(select(func.count()).select_from(FeedTask)) == 0
    assert db.scalar(select(func.count()).select_from(Job).where(Job.type == "refresh")) == 0
    token = db.scalar(select(ApiToken).where(ApiToken.digest == digest("test-token")))
    token.is_admin = False
    db.commit()
    assert client.post("/api/v1/refresh-jobs", headers=auth, json={}).status_code == 403
    assert db.scalar(select(func.count()).select_from(FeedTask)) == 0
    assert db.scalar(select(func.count()).select_from(Subscription)) == 2


def test_all_owners_share_task_and_legacy_settings_cannot_override_slots(db, monkeypatch):
    sub = setup_subscriptions(db)
    from myrss.models import UserSettings

    other = User(name="other-scheduled-owner")
    db.add(other)
    db.flush()
    add_subscription(db, other.id, "https://example.com/rss", None, None)
    config = db.get(UserSettings, other.id)
    config.refresh_enabled = False
    config.daily_refresh_time = "23:59"
    config.timezone = "America/Los_Angeles"
    paused, _ = add_subscription(db, other.id, "https://paused.example/rss", None, None)
    paused.paused = True
    db.commit()
    instant = datetime(2026, 11, 4, 7, tzinfo=UTC)
    monkeypatch.setattr("myrss.worker.now", lambda: instant)
    schedule()
    assert db.scalar(select(func.count()).select_from(Job)) == 2
    assert db.scalar(select(func.count()).select_from(FeedTask)) == 1
    assert db.scalar(select(FeedTask)).feed_id == sub.feed_id
    # The other daily slot runs even when the prior task has already completed.
    db.scalar(select(FeedTask)).status = "succeeded"
    db.commit()
    instant += timedelta(hours=12)
    schedule()
    assert db.scalar(select(func.count()).select_from(Job)) == 4
    assert db.scalar(select(func.count()).select_from(FeedTask)) == 2
