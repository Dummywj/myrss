#!/usr/bin/env python3
"""Explicit bounded backfill plan runner; dry-run by default, no collection scheduling."""

import argparse
import json
from pathlib import Path

from sqlalchemy import select
from sqlalchemy.orm import Session

from myrss.browser_backfill import backfill_batch
from myrss.config import settings
from myrss.db import engine
from myrss.models import Article, Feed, Subscription

parser = argparse.ArgumentParser()
parser.add_argument("plan", type=Path)
parser.add_argument("--apply", action="store_true")
args = parser.parse_args()
plan = json.loads(args.plan.read_text())
with Session(engine()) as db:
    # Verify the entire compare-and-set plan before touching the browser or rows.
    for batch in plan["batches"]:
        feed = db.get(Feed, batch["feed_id"])
        if not feed or feed.browser_target_url != batch["target_url"]:
            raise SystemExit("Feed target changed; regenerate plan")
        for ident in batch["article_ids"]:
            # Dry-run must also work before the additive metadata migration.
            article_feed = db.scalar(select(Article.feed_id).where(Article.id == ident))
            if article_feed != feed.id:
                raise SystemExit("Article identity changed; regenerate plan")
        for ident, expected in batch.get("expected_titles", {}).items():
            sub = db.get(Subscription, ident)
            if not sub or sub.feed_id != feed.id or sub.display_title != expected:
                raise SystemExit(
                    "Subscription title changed; preserve custom value and regenerate plan"
                )
    if not args.apply:
        print(
            json.dumps(
                {
                    "dry_run": True,
                    "batches": len(plan["batches"]),
                    "articles": sum(len(b["article_ids"]) for b in plan["batches"]),
                }
            )
        )
    else:
        for batch in plan["batches"]:
            value = backfill_batch(
                db,
                batch["feed_id"],
                batch["article_ids"],
                expected_titles=batch.get("expected_titles"),
                hosts=settings().browser_target_hosts,
            )
            if value["applied"]:
                db.commit()
            else:
                db.rollback()
            print(json.dumps(value, ensure_ascii=False), flush=True)
