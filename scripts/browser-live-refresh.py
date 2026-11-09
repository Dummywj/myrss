#!/usr/bin/env python3
"""Real queue/HTTP acceptance against the dedicated browser acceptance database."""
# ruff: noqa: E402

import json
import os
import secrets
from pathlib import Path

from dotenv import dotenv_values
from fastapi.testclient import TestClient
from sqlalchemy import select
from sqlalchemy.engine import make_url
from sqlalchemy.orm import Session

os.umask(0o077)

source = make_url(os.getenv("MYRSS_DATABASE_URL") or dotenv_values(".env")["MYRSS_DATABASE_URL"])
os.environ["MYRSS_DATABASE_URL"] = source.set(database="myrss_codex_live_test").render_as_string(
    hide_password=False
)
os.environ["MYRSS_BROWSER_WORKER_ENABLED"] = "true"
os.environ["MYRSS_BROWSER_CREATE_BLANK_GROUP"] = "true"

from myrss.api import app
from myrss.auth import digest
from myrss.browser_runner import run_browser
from myrss.browser_worker import execute_browser_task
from myrss.db import engine
from myrss.models import ApiToken, Article, ArticleState, Feed, FeedTask, Subscription, User, now
from myrss.worker import browser_watermark, claim_task

output = Path("/tmp/myrss-codex-live-refresh.json")
report = {"rounds": [], "http": None}


def save():
    output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")


with Session(engine()) as db:
    # Dedicated test fixture exercises both values, including unread detail reads.
    # Production state is never copied back or modified by this script.
    for index, state in enumerate(db.scalars(select(ArticleState).order_by(ArticleState.id))):
        state.is_read = index % 2 == 0
        state.is_starred = index % 3 == 0
    db.commit()
    feeds = [
        (f.id, f.browser_target_url)
        for f in db.scalars(select(Feed).where(Feed.collection_mode == "browser"))
    ]
    if os.getenv("MYRSS_LIVE_TARGET"):
        feeds = [(i, t) for i, t in feeds if t == os.environ["MYRSS_LIVE_TARGET"]]
    original = {a.id for a in db.scalars(select(Article))}
    original_states = {
        s.id: (s.is_read, s.is_starred, s.updated_at) for s in db.scalars(select(ArticleState))
    }

for round_no in range(2):
    for feed_id, target in feeds:
        with Session(engine()) as db:
            task = FeedTask(feed_id=feed_id)
            db.add(task)
            watermark = browser_watermark(db, feed_id)
            db.commit()
            task_id = task.id
        claimed = claim_task("browser")
        if not claimed or claimed[0] != task_id:
            raise RuntimeError("Dedicated acceptance queue is not idle")
        summaries = []

        def observed_runner(*args, **kwargs):
            value = run_browser(*args, **kwargs)
            summaries.append(value.summary())
            return value

        execute_browser_task(claimed, runner=observed_runner)
        with Session(engine()) as db:
            task = db.get(FeedTask, task_id)
            result = {
                "round": round_no + 1,
                "target": target,
                "watermark": watermark.isoformat() if watermark else None,
                "status": task.status,
                "new_articles": task.new_articles,
                "error": task.error,
                "reports": summaries,
            }
            report["rounds"].append(result)
            save()
            print(
                json.dumps({k: v for k, v in result.items() if k != "reports"}, ensure_ascii=False),
                flush=True,
            )

with Session(engine()) as db:
    assert original <= set(db.scalars(select(Article.id)))
    assert original_states == {
        s.id: (s.is_read, s.is_starred, s.updated_at)
        for s in db.scalars(select(ArticleState))
        if s.id in original_states
    }
    user = db.scalar(select(User).where(User.name == "live-test"))
    for feed in db.scalars(select(Feed)):
        if not db.scalar(
            select(Subscription).where(
                Subscription.owner_id == user.id, Subscription.feed_id == feed.id
            )
        ):
            db.add(
                Subscription(
                    owner_id=user.id,
                    feed_id=feed.id,
                    display_title=feed.title or feed.feed_url,
                    next_refresh_at=now(),
                )
            )
    token = secrets.token_urlsafe(32)
    credential = ApiToken(
        owner_id=user.id, digest=digest(token), name="temporary-live-http-acceptance"
    )
    db.add(credential)
    db.commit()
    credential_id = credential.id

try:
    with TestClient(app) as client:
        assert client.get("/api/v1/articles").status_code == 401
        headers = {"Authorization": "Bearer " + token}
        cursor = None
        items = []
        while True:
            response = client.get(
                "/api/v1/articles",
                headers=headers,
                params={"limit": 7, **({"cursor": cursor} if cursor else {})},
            )
            assert response.status_code == 200, response.status_code
            page = response.json()
            items.extend(page["items"])
            cursor = page["next_cursor"]
            if not cursor:
                break
        assert len({i["id"] for i in items}) == len(items)
        from datetime import datetime

        def order(item):
            return (
                item["is_read"],
                -(datetime.fromisoformat(item["published_at"]).timestamp())
                if item["published_at"]
                else float("inf"),
                item["id"],
            )

        assert items == sorted(items, key=order)
        for item in items:
            detail = client.get("/api/v1/articles/" + item["id"], headers=headers)
            assert detail.status_code == 200
            assert detail.json()["is_read"] == item["is_read"]
        report["http"] = {
            "authenticated": True,
            "unauthenticated_rejected": True,
            "article_count": len(items),
            "page_size": 7,
            "unique_ids": True,
            "unread_publication_id_order": True,
            "detail_keeps_read_state": True,
            "original_ids_and_read_star_preserved": True,
            "state_fixture": "mixed read/unread and starred/unstarred in dedicated test DB",
        }
        with Session(engine()) as db:
            assert original_states == {
                s.id: (s.is_read, s.is_starred, s.updated_at)
                for s in db.scalars(select(ArticleState))
                if s.id in original_states
            }
        save()
finally:
    with Session(engine()) as db:
        db.delete(db.get(ApiToken, credential_id))
        db.commit()

assert all(r["status"] == "succeeded" for r in report["rounds"]), (
    "Real refresh failures are recorded in the report"
)
assert all(r["new_articles"] == 0 for r in report["rounds"] if r["round"] == 2), (
    "Repeated refresh inserted articles"
)
