#!/usr/bin/env python3
"""Independent fixed-DOM author comparison, read-only in the dedicated test DB.

This is a deterministic evidence check, not a model collection run. Mismatches
must be repaired by a separate real collector run; this script never writes rows.
"""
# ruff: noqa: E402

import json
import os
import tempfile
import time
from pathlib import Path

from dotenv import dotenv_values
from sqlalchemy import select, text
from sqlalchemy.engine import make_url
from sqlalchemy.orm import Session

os.umask(0o077)
source = make_url(dotenv_values(".env")["MYRSS_DATABASE_URL"])
os.environ["MYRSS_DATABASE_URL"] = source.set(database="myrss_codex_live_test").render_as_string(
    hide_password=False
)

from myrss.agent_contract import Policy
from myrss.browser_content import author_name, content_identity, content_url, profile_identity
from myrss.browser_gateway import OpenCLI
from myrss.browser_runner import global_browser_lock
from myrss.browser_security import Budget, NavigationPolicy
from myrss.db import engine
from myrss.models import Article, Feed

output = Path(os.getenv("MYRSS_AUTHOR_AUDIT_REPORT", "/tmp/myrss-codex-author-audit.json"))
reports = []
with Session(engine()) as db:
    db.execute(text("SET TRANSACTION READ ONLY"))
    feeds = [
        (
            f.browser_target_url,
            f.title,
            [
                (a.id, a.url, a.author)
                for a in db.scalars(select(Article).where(Article.feed_id == f.id))
            ],
        )
        for f in db.scalars(select(Feed).where(Feed.collection_mode == "browser"))
    ]

for target, blogger, articles in feeds:
    if os.getenv("MYRSS_AUTHOR_AUDIT_IDS"):
        wanted = set(os.environ["MYRSS_AUTHOR_AUDIT_IDS"].split(","))
        articles = [row for row in articles if row[0] in wanted]
    budget = Budget(Policy(max_duration_seconds=600, max_actions=100))
    result = {"target": target, "blogger": blogger, "source_verified": False, "articles": []}
    started = time.monotonic()
    with global_browser_lock(), tempfile.TemporaryDirectory(prefix="myrss-author-audit-") as tmp:
        backend = OpenCLI(Path.home() / ".local/bin/opencli", budget, tmp, create_blank_group=True)
        try:
            backend.prepare()
            NavigationPolicy(target).check(target, timeout=min(10, budget.remaining()))
            budget.charge("author_audit")
            backend.open(target)
            for attempt in range(3):
                budget.charge("author_audit")
                observed = backend.read_page()
                NavigationPolicy(target).check(
                    observed["document_href"], timeout=min(10, budget.remaining())
                )
                if observed.get("source_authors"):
                    break
                time.sleep(min(2, budget.remaining()))
            result["source_authors"] = observed.get("source_authors")
            result["source_verified"] = profile_identity(
                observed["document_href"]
            ) == profile_identity(target) and author_name(blogger) in {
                author_name(n) for n in observed.get("source_authors") or []
            }
            for ident, url, author in articles:
                assert content_url(url, target)
                NavigationPolicy(url).check(url, timeout=min(10, budget.remaining()))
                budget.charge("author_audit")
                backend.navigate_owned(url, detail=True)
                for attempt in range(3):
                    budget.charge("author_audit")
                    observed = backend.read_page()
                    NavigationPolicy(url).check(
                        observed["document_href"], timeout=min(10, budget.remaining())
                    )
                    if observed.get("authors"):
                        break
                    time.sleep(min(2, budget.remaining()))
                names = {author_name(n) for n in observed.get("authors") or []}
                preferred = (
                    blogger
                    if content_identity(url)[0] == "www.bilibili.com"
                    and author_name(blogger) in names
                    else None
                )
                result["articles"].append(
                    {
                        "id": ident,
                        "url": "https://" + content_identity(url)[0] + content_identity(url)[1],
                        "stored_author": author,
                        "actual_authors": sorted(names),
                        "preferred_source_coauthor": preferred,
                        "document_time_origin": observed["document_time_origin"],
                        "actual_document_matches": content_identity(url)
                        == content_identity(observed["document_href"]),
                        "matched": author_name(author) in names
                        and (preferred is None or author_name(author) == author_name(preferred)),
                    }
                )
        finally:
            backend.close()
            result["owned_tab_closed"] = backend.closed
    result["duration_seconds"] = round(time.monotonic() - started, 3)
    reports.append(result)
    output.write_text(json.dumps(reports, ensure_ascii=False, indent=2) + "\n")
    print(
        json.dumps(
            {
                "target": target,
                "source_verified": result["source_verified"],
                "checked": len(result["articles"]),
                "matched": sum(a["matched"] for a in result["articles"]),
            },
            ensure_ascii=False,
        ),
        flush=True,
    )

assert all(
    r["source_verified"]
    and all(a["matched"] and a["actual_document_matches"] for a in r["articles"])
    for r in reports
), "Author mismatches are recorded; no DB rows were changed"
