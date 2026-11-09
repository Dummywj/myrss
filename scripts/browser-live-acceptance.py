#!/usr/bin/env python3
"""Real Chrome/Codex acceptance in a dedicated _test database, without production writes."""
# ruff: noqa: E402

import json
import os
from pathlib import Path

from dotenv import dotenv_values
from sqlalchemy import create_engine, select
from sqlalchemy.engine import make_url
from sqlalchemy.orm import Session

os.umask(0o077)

source_url = make_url(
    os.getenv("MYRSS_DATABASE_URL") or dotenv_values(".env")["MYRSS_DATABASE_URL"]
)
test_url = source_url.set(database="myrss_codex_live_test")
os.environ["MYRSS_DATABASE_URL"] = test_url.render_as_string(hide_password=False)

from alembic import command
from alembic.config import Config

from myrss.browser_backfill import backfill_batch
from myrss.models import Article, ArticleState, Feed, User

admin = create_engine(source_url.set(database="postgres"), isolation_level="AUTOCOMMIT")
with admin.connect() as c:
    from sqlalchemy import text

    if not c.scalar(text("SELECT 1 FROM pg_database WHERE datname=:n"), {"n": test_url.database}):
        c.exec_driver_sql("CREATE DATABASE myrss_codex_live_test")
admin.dispose()
command.upgrade(Config("alembic.ini"), "head")
test_engine = create_engine(test_url)
production = create_engine(source_url.set(database=os.getenv("MYRSS_SOURCE_DATABASE", "myrss")))
with Session(production) as db:
    db.execute(text("SET TRANSACTION READ ONLY"))
    sources = [
        (
            f.id,
            f.feed_url,
            f.browser_target_url,
            [
                (a.id, a.url, a.title)
                for a in db.execute(
                    select(Article.id, Article.url, Article.title).where(Article.feed_id == f.id)
                )
            ],
        )
        for f in db.scalars(select(Feed).where(Feed.collection_mode == "browser"))
    ]
production.dispose()
output = Path("/tmp/myrss-codex-live-acceptance.json")
if os.getenv("MYRSS_LIVE_ALL") == "1":
    output = Path("/tmp/myrss-codex-all-acceptance.json")
report = []
with Session(test_engine) as db:
    for feed_id, url, target, existing in sources:
        if os.getenv("MYRSS_LIVE_TARGET") and os.environ["MYRSS_LIVE_TARGET"] != target:
            continue
        feed = db.get(Feed, feed_id)
        if not feed:
            feed = Feed(
                id=feed_id, feed_url=url, browser_target_url=target, collection_mode="browser"
            )
            db.add(feed)
            db.commit()
        # Real backfill sample: seed original IDs and preserve read/star through browser metadata repair.
        user = db.scalar(select(User))
        if not user:
            user = User(name="live-test")
            db.add(user)
            db.commit()
        ids = []
        for index, (ident, item_url, title) in enumerate(
            existing if os.getenv("MYRSS_LIVE_ALL") == "1" else existing[:2]
        ):
            if not db.get(Article, ident):
                db.add(
                    Article(
                        id=ident,
                        feed_id=feed_id,
                        dedupe_key=ident,
                        title=title,
                        url=item_url,
                        summary="legacy",
                        content_source="none",
                    )
                )
                db.flush()
                db.add(
                    ArticleState(
                        owner_id=user.id,
                        article_id=ident,
                        is_read=index % 2 == 0,
                        is_starred=index % 3 == 0,
                    )
                )
            ids.append(ident)
        db.commit()
        before_states = {
            s.article_id: (s.id, s.is_read, s.is_starred, s.updated_at)
            for s in db.scalars(
                select(ArticleState).where(
                    ArticleState.owner_id == user.id, ArticleState.article_id.in_(ids)
                )
            )
        }
        batches = []
        for offset in range(0, len(ids), 4):
            batch = backfill_batch(db, feed_id, ids[offset : offset + 4])
            db.commit()
            batches.append(batch)
            # Persist every completed batch even if a later browser/provider run fails.
            output.with_suffix(".progress.json").write_text(
                json.dumps(
                    {"completed_sources": report, "target": target, "batches": batches},
                    ensure_ascii=False,
                    indent=2,
                )
                + "\n"
            )
            print(
                json.dumps(
                    {
                        "target": target,
                        "offset": offset,
                        "status": batch["report"]["status"],
                        "updated": len(batch.get("updated_ids", [])),
                    },
                    ensure_ascii=False,
                ),
                flush=True,
            )
        value = {
            "applied": all(b["applied"] for b in batches),
            "report": {
                "status": "succeeded"
                if all(b["report"]["status"] == "succeeded" for b in batches)
                else "partial"
            },
            "batches": batches,
        }
        db.expire_all()
        rows = list(db.scalars(select(Article).where(Article.feed_id == feed_id)))
        after_states = {
            s.article_id: (s.id, s.is_read, s.is_starred, s.updated_at)
            for s in db.scalars(
                select(ArticleState).where(
                    ArticleState.owner_id == user.id, ArticleState.article_id.in_(ids)
                )
            )
        }
        assert before_states == after_states
        value.update(
            target=target,
            articles=[
                {
                    "id": a.id,
                    "author": a.author,
                    "published_at": a.published_at.isoformat() if a.published_at else None,
                    "introduction_length": len(a.summary)
                    if (a.browser_metadata or {}).get("introduction_verified")
                    else 0,
                    "introduction": a.summary
                    if (a.browser_metadata or {}).get("introduction_verified")
                    else None,
                    "original_state_preserved": before_states.get(a.id) == after_states.get(a.id),
                }
                for a in rows
            ],
        )
        # Repeat exactly the assigned metadata batch: succeeds with zero inserts, original IDs stable.
        repeated = None
        if os.getenv("MYRSS_LIVE_ALL") != "1":
            repeated = backfill_batch(db, feed_id, ids)
            db.commit()
            value["repeated"] = repeated
        report.append(value)
        output.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n")
        print(
            json.dumps(
                {
                    "target": target,
                    "applied": value["applied"],
                    "status": value["report"]["status"],
                    "dates": sum(a["published_at"] is not None for a in value["articles"]),
                    "summaries": sum(a["introduction_length"] > 0 for a in value["articles"]),
                    "repeat_status": repeated["report"]["status"]
                    if repeated
                    else "normal-refresh-pending",
                },
                ensure_ascii=False,
            ),
            flush=True,
        )
