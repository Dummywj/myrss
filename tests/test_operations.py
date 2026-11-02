from datetime import UTC, datetime, timedelta

from test_collection import refresh, subscribe

from myrss.collector import FetchError
from myrss.config import settings
from myrss.maintenance import cleanup, status
from myrss.models import Feed, FeedTask, Job, Subscription, UserSettings, WorkerHeartbeat, now
from myrss.service import next_refresh
from myrss.worker import claim_task, execute_task, heartbeat, summarize


def test_cooldown_survives_terminal_failure(client, auth, db):
    sub = subscribe(client, auth)

    def failure(*args):
        raise FetchError("rate_limited", "source limited", True, 300)

    claimed = claim_task()
    task = db.get(FeedTask, claimed[0])
    task.attempts = 3
    db.commit()
    execute_task(claimed, failure)
    summarize()
    refresh(client, auth)
    assert claim_task() is None
    feed = db.get(Feed, sub["feed_id"])
    assert feed.cooldown_until > now()


def test_quota_is_shared_by_requests(client, auth):
    old = settings().request_limit
    settings().request_limit = 2
    try:
        assert client.get("/api/v1/me", headers=auth).status_code == 200
        assert client.get("/api/v1/me", headers=auth).status_code == 200
        response = client.get("/api/v1/me", headers=auth)
        assert response.status_code == 429 and "Retry-After" in response.headers
        assert response.json()["code"] == "rate_limited"
    finally:
        settings().request_limit = old


def test_maintenance_and_status(client, auth, db):
    sub = subscribe(client, auth)
    job = db.get(Job, sub["initial_refresh_job_id"])
    job.created_at = now() - timedelta(days=31)
    job.status = "failed"
    db.commit()
    heartbeat("test")
    assert status()["worker_alive"]
    assert status()["queued_feed_tasks"] == 1
    cleanup()
    db.expire_all()
    assert db.get(Job, sub["initial_refresh_job_id"]) is None
    assert (
        client.get("/api/v1/jobs/" + sub["initial_refresh_job_id"], headers=auth).status_code == 404
    )


def test_browser_heartbeat_cannot_mask_missing_or_stale_rss_worker(db, client):
    heartbeat("browser_test")
    value = status()
    assert value["browser_worker_alive"] and not value["worker_alive"]
    assert value["worker_last_seen_at"] is None
    heartbeat("rss_test")
    assert status()["worker_alive"]
    rss = db.get(WorkerHeartbeat, "rss_test")
    rss.seen_at = now() - timedelta(minutes=2)
    db.commit()
    value = status()
    assert value["browser_worker_alive"] and not value["worker_alive"]
    # API readiness has always checked only DB/schema, independently of worker liveness.
    assert client.get("/health/ready").json() == {"status": "ok"}


def test_daylight_saving_second_fold():
    config = UserSettings(timezone="America/Los_Angeles", daily_refresh_time="01:30")
    # 01:15 in the second fold: today's 01:30 in the first fold already ran.
    expected = datetime(2026, 11, 2, 9, 30, tzinfo=UTC)
    assert next_refresh(config, datetime(2026, 11, 1, 9, 15, tzinfo=UTC)) == expected


def test_request_size_and_headers(client, auth):
    response = client.post("/api/v1/refresh-jobs", headers=auth, json={"x": "x" * 65536})
    assert response.status_code == 413
    assert response.headers["cache-control"] == "no-store" and response.headers["x-request-id"]
    response = client.post(
        "/api/v1/refresh-jobs",
        headers={**auth, "Content-Type": "application/json-foo"},
        content="{}",
    )
    assert response.status_code == 415 and response.headers["x-request-id"]


def test_paused_subscription_manual_refresh(client, auth, db):
    sub = subscribe(client, auth)
    assert (
        client.patch(
            "/api/v1/subscriptions/" + sub["id"], headers=auth, json={"paused": True}
        ).status_code
        == 200
    )
    assert client.post("/api/v1/refresh-jobs", headers=auth, json={}).status_code == 409
    assert (
        client.post(
            "/api/v1/refresh-jobs", headers=auth, json={"subscription_ids": [sub["id"]]}
        ).status_code
        == 202
    )
    assert (
        client.patch(
            "/api/v1/subscriptions/" + sub["id"], headers=auth, json={"paused": None}
        ).status_code
        == 422
    )
    assert (
        client.patch(
            "/api/v1/subscriptions/" + sub["id"], headers=auth, json={"unknown": True}
        ).status_code
        == 422
    )
    assert db.get(Subscription, sub["id"]).paused
