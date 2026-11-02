from datetime import UTC, datetime, timedelta

from sqlalchemy import func, select

from myrss.models import FeedTask, Group, Job, Subscription, UserSettings, now
from myrss.service import next_refresh
from myrss.worker import process_import, schedule

OPML = b"""<opml version="2.0"><body><outline text="Tech"><outline text="Blog" xmlUrl="https://example.com/feed"/><outline text="Repeat" xmlUrl="https://EXAMPLE.com:443/feed#x"/><outline xmlUrl="file:///bad"/></outline></body></opml>"""


def test_import_idempotency_and_merge(client, auth, db):
    def upload(data=OPML, key="one"):
        return client.post(
            "/api/v1/imports/opml",
            headers={**auth, "Idempotency-Key": key},
            files={"file": ("test.opml", data)},
        )

    response = upload()
    assert response.status_code == 202, response.text
    job_id = response.json()["id"]
    assert upload().json()["id"] == job_id
    assert upload(OPML.replace(b"Tech", b"News")).status_code == 409
    assert process_import()
    job = client.get(f"/api/v1/jobs/{job_id}", headers=auth).json()
    assert job["status"] == "partial_failed"
    assert job["result"] == {
        "created": 1,
        "existing": 0,
        "duplicates": 1,
        "invalid": 1,
        "refresh_job_id": job["result"]["refresh_job_id"],
    }
    assert job["progress"]["total"] == 3
    sub = client.get("/api/v1/subscriptions", headers=auth).json()["items"][0]
    assert sub["display_title"] == "Blog"
    assert (
        client.patch(
            "/api/v1/subscriptions/" + sub["id"], headers=auth, json={"display_title": "Custom"}
        ).status_code
        == 200
    )
    assert upload(key="two").status_code == 202
    assert process_import()
    subs = client.get("/api/v1/subscriptions", headers=auth).json()["items"]
    assert len(subs) == 1 and subs[0]["display_title"] == "Custom"
    assert db.scalar(select(func.count()).select_from(Group)) == 1


def test_invalid_input(client, auth):
    for value in (
        b"bad",
        b"<opml><body/></opml>",
        b'<!DOCTYPE opml [<!ENTITY x "bad">]><opml><body/></opml>',
    ):
        assert (
            client.post(
                "/api/v1/imports/opml", headers=auth, files={"file": ("test", value)}
            ).status_code
            == 422
        )
    assert (
        client.post("/api/v1/refresh-jobs", headers=auth, json={"subscription_ids": []}).status_code
        == 422
    )
    assert (
        client.post(
            "/api/v1/refresh-jobs", headers=auth, json={"subscription_ids": None}
        ).status_code
        == 422
    )
    assert (
        client.patch(
            "/api/v1/settings", headers=auth, json={"timezone": "Invalid/Zone"}
        ).status_code
        == 422
    )
    assert (
        client.patch(
            "/api/v1/settings", headers=auth, json={"refresh_enabled": "false"}
        ).status_code
        == 422
    )
    assert (
        client.post(
            "/api/v1/refresh-jobs",
            headers={**auth, "Content-Type": "application/json"},
            content="{",
        ).status_code
        == 400
    )
    assert client.post("/api/v1/refresh-jobs", headers=auth, content="{}").status_code == 415


def test_groups_and_task_reuse(client, auth, db):
    parent = client.post("/api/v1/groups", headers=auth, json={"name": "Parent"}).json()
    child = client.post(
        "/api/v1/groups", headers=auth, json={"name": "Child", "parent_id": parent["id"]}
    ).json()
    assert (
        client.patch(
            "/api/v1/groups/" + parent["id"], headers=auth, json={"parent_id": child["id"]}
        ).status_code
        == 409
    )
    assert client.delete("/api/v1/groups/" + parent["id"], headers=auth).status_code == 409
    assert client.post("/api/v1/groups", headers=auth, json={"name": "Parent"}).status_code == 409
    response = client.post(
        "/api/v1/subscriptions",
        headers=auth,
        json={"feed_url": "https://example.com/rss", "group_id": child["id"]},
    )
    assert response.status_code == 201, response.text
    sub = response.json()
    assert (
        client.post(
            "/api/v1/subscriptions", headers=auth, json={"feed_url": "https://example.com/rss"}
        ).status_code
        == 409
    )
    for _ in range(2):
        assert client.post("/api/v1/refresh-jobs", headers=auth, json={}).status_code == 202
    assert db.scalar(select(func.count()).select_from(FeedTask)) == 1
    assert client.get("/api/v1/subscriptions?cursor=bad", headers=auth).status_code == 400
    assert client.delete("/api/v1/subscriptions/" + sub["id"], headers=auth).status_code == 204
    assert client.delete("/api/v1/groups/" + child["id"], headers=auth).status_code == 204


def test_scheduler_and_settings(client, auth, db):
    assert client.get("/api/v1/settings", headers=auth).json()["timezone"] == "UTC"
    response = client.post(
        "/api/v1/subscriptions", headers=auth, json={"feed_url": "https://example.com/rss"}
    )
    sub = db.get(Subscription, response.json()["id"])
    sub.next_refresh_at = now() - timedelta(days=3)
    db.commit()
    schedule()
    schedule()
    assert db.scalar(select(func.count()).select_from(Job).where(Job.trigger == "scheduled")) == 1
    db.refresh(sub)
    assert sub.next_refresh_at > now()
    assert (
        client.patch("/api/v1/settings", headers=auth, json={"refresh_enabled": False}).status_code
        == 200
    )
    sub.next_refresh_at = now() - timedelta(days=1)
    db.commit()
    schedule()
    assert db.scalar(select(func.count()).select_from(Job).where(Job.trigger == "scheduled")) == 1


def test_dst_schedule():
    config = UserSettings(timezone="America/Los_Angeles", daily_refresh_time="02:30")
    assert next_refresh(config, datetime(2026, 3, 8, 8, tzinfo=UTC)) == datetime(
        2026, 3, 8, 10, tzinfo=UTC
    )
    config.daily_refresh_time = "01:30"
    # Repeated wall time is only used once in a day, even during the second fold.
    assert next_refresh(config, datetime(2026, 11, 1, 9, 45, tzinfo=UTC)).date().day == 2
