"""Exact-scope first import for Anthropic RSS and native feeds."""

import json
from datetime import UTC, datetime, timedelta
from pathlib import Path

from sqlalchemy import select
from sqlalchemy.orm import Session

from myrss.article_identity import canonical_url
from myrss.collector import fetch, parse_feed
from myrss.models import Article, ArticleFeed, Feed, Group, Subscription, User, now
from myrss.worker import store_entries

SOURCE_MANIFEST = Path(__file__).resolve().parent.parent / "scripts" / "anthropic-sources.json"
CONTAINER_MANIFEST = Path("/app/scripts/anthropic-sources.json")
MANIFEST = SOURCE_MANIFEST if SOURCE_MANIFEST.is_file() else CONTAINER_MANIFEST
WINDOW_END = datetime.fromisoformat("2026-12-14T00:00:00+08:00").astimezone(UTC)


def read_manifest(path=MANIFEST):
    return json.loads(Path(path).read_text())


def canonical_entries(entries):
    return {canonical_url(entry.get("url")): entry for entry in entries if canonical_url(entry.get("url"))}


def select_initial_entries(entries, targets, *, since=None):
    by_url = canonical_entries(entries)
    expected = [canonical_url(target) for target in targets]
    expected_set = set(expected)
    missing = sorted(expected_set - by_url.keys())
    if missing:
        raise ValueError("RSS response is missing expected target URLs: " + ", ".join(missing))

    selected = [by_url[url] for url in expected]
    lower = datetime.fromisoformat(since).astimezone(UTC) if since else None
    for entry in selected:
        published = entry.get("published_at")
        if published is None:
            raise ValueError("Target article has no publication date: " + entry["url"])
        if published >= WINDOW_END or (lower and published < lower):
            raise ValueError("Target article is outside the approved date window: " + entry["url"])
    return selected


def initial_cutoff(source, selected):
    if source.get("since"):
        return datetime.fromisoformat(source["since"]).astimezone(UTC)
    return min(entry["published_at"] for entry in selected)


def feed_for_source(db, source):
    urls = [source["url"], *source.get("legacy_urls", [])]
    feeds = list(db.scalars(select(Feed).where(Feed.feed_url.in_(urls))))
    feed = next((value for value in feeds if value.feed_url == source["url"]), None)
    if feed is None and feeds:
        feed = feeds[0]
        feed.feed_url = source["url"]
        feed.etag = None
        feed.last_modified = None
    elif feed is not None:
        for legacy_feed in feeds:
            if legacy_feed is not feed:
                legacy_feed.etag = None
                legacy_feed.last_modified = None
    return feed


def visible_article(db, owner_id, url):
    identity = canonical_url(url)
    article = db.scalar(select(Article).where(Article.canonical_url == identity))
    if not article:
        return False
    return db.scalar(
        select(Subscription.id)
        .join(ArticleFeed, ArticleFeed.feed_id == Subscription.feed_id)
        .where(Subscription.owner_id == owner_id, ArticleFeed.article_id == article.id)
        .limit(1)
    ) is not None


def fetch_source(source, fetcher=fetch):
    response = fetcher(source["url"])
    parsed = parse_feed(response["content"], response["url"])
    entries = select_initial_entries(
        parsed["entries"], source["targets"], since=source.get("since")
    )
    return parsed, entries


def import_sources(db: Session, owner_id, *, apply=False, manifest_path=MANIFEST, fetcher=fetch):
    manifest = read_manifest(manifest_path)
    owner = db.get(User, owner_id)
    if not owner:
        raise ValueError("Owner does not exist")

    news = manifest["existing_news"]
    if not visible_article(db, owner_id, news["target"]):
        raise ValueError("The newest News target is not visible through an existing subscription")

    reports = [{"key": "news", "selected": 0, "reused": True}]
    additions = []
    for source in manifest["sources"]:
        parsed, selected = fetch_source(source, fetcher)
        additions.append((source, parsed, selected))
        reports.append({
            "key": source["key"],
            "selected": len(selected),
            "expected": len(source["targets"]),
            "feed_title": parsed["title"],
        })

    if not apply:
        return {"mode": "dry-run", "sources": reports, "new_articles": 0}

    added = 0
    for source, parsed, entries in additions:
        feed = feed_for_source(db, source)
        is_new_feed = feed is None
        if feed is None:
            cutoff = initial_cutoff(source, entries)
            feed = Feed(feed_url=source["url"], title=parsed["title"], collect_since=cutoff)
            db.add(feed)
            db.flush()
        owner_subscription = db.scalar(select(Subscription).where(
            Subscription.owner_id == owner_id,
            Subscription.feed_id == feed.id,
        ))
        if owner_subscription is None:
            group = db.scalar(select(Group).where(
                Group.owner_id == owner_id,
                Group.parent_id.is_(None),
                Group.name == source["group"],
            ))
            if group is None:
                group = Group(owner_id=owner_id, name=source["group"])
                db.add(group)
                db.flush()
            owner_subscription = Subscription(
                owner_id=owner_id,
                feed_id=feed.id,
                display_title=source["title"],
                group_id=group.id,
                next_refresh_at=now(),
            )
            db.add(owner_subscription)
        selected_urls = {canonical_url(entry["url"]) for entry in entries}
        added += store_entries(db, feed.id, entries, allowlisted_urls=selected_urls)
        if is_new_feed and not source.get("since"):
            feed.collect_since = initial_cutoff(source, entries) + timedelta(microseconds=1)

    db.commit()
    return {"mode": "applied", "sources": reports, "new_articles": added}
