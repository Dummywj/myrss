#!/usr/bin/env python3
"""Explicit one-off import for one source; never runs scheduler or queue workers.

Run with the application environment after taking a production pg_dump backup.
--feed-file can contain RSS fetched from the private RSSHub network by an operator.
"""
import argparse
import json
from datetime import UTC, datetime
from pathlib import Path

from sqlalchemy import select
from sqlalchemy.orm import Session

from myrss.collector import fetch, parse_feed
from myrss.db import engine
from myrss.fulltext import extractor
from myrss.models import Article, Feed, Group, Subscription, User, now
from myrss.translation import backfill
from myrss.worker import store_entries


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--url', required=True)
    parser.add_argument('--title', required=True)
    parser.add_argument('--group', required=True)
    parser.add_argument('--owner-id')
    parser.add_argument('--limit', type=int, choices=range(1, 6), default=5)
    parser.add_argument('--feed-file', type=Path)
    parser.add_argument('--translate', action='store_true')
    args = parser.parse_args()
    if args.feed_file:
        content, base = args.feed_file.read_bytes(), args.url
    else:
        response = fetch(args.url)
        content, base = response['content'], response['url']
    parsed = parse_feed(content, base)
    entries = sorted(parsed['entries'], key=lambda e: e['published_at'] or datetime.min.replace(tzinfo=UTC), reverse=True)[:args.limit]
    # Fetch full article even when RSSHub already supplies a long description.
    enriched = []
    for entry in entries:
        result = extractor.enrich({**entry, 'content_extent': 'summary', 'content_text': ''})
        if result.get('fulltext_error'):
            result = {**entry, 'fulltext_error': result['fulltext_error']}
        enriched.append(result)
    entries = enriched
    with Session(engine()) as db:
        owners = list(db.scalars(select(User.id)))
        owner = args.owner_id or (owners[0] if len(owners) == 1 else None)
        if owner not in owners:
            raise ValueError('Specify an existing --owner-id')
        group = db.scalar(select(Group).where(Group.owner_id == owner, Group.parent_id.is_(None), Group.name == args.group))
        if group is None:
            group = Group(owner_id=owner, name=args.group)
            db.add(group)
            db.flush()
        feed = db.scalar(select(Feed).where(Feed.feed_url == args.url))
        if feed is None:
            feed = Feed(feed_url=args.url, title=parsed['title'])
            db.add(feed)
            db.flush()
        if feed.collection_mode != 'rss':
            raise ValueError('Existing source is not RSS')
        subscription = db.scalar(select(Subscription).where(Subscription.owner_id == owner, Subscription.feed_id == feed.id))
        if subscription is None:
            subscription = Subscription(owner_id=owner, feed_id=feed.id, display_title=args.title, group_id=group.id, next_refresh_at=now())
            db.add(subscription)
        else:
            subscription.group_id = group.id
        added = store_entries(db, feed.id, entries)
        feed.refresh_status, feed.last_attempt_at, feed.last_success_at = 'succeeded', now(), now()
        feed_id = feed.id
        db.commit()
    print(json.dumps({'feed_id': feed_id, 'url': args.url, 'new_articles': added, 'selected': len(entries)}, ensure_ascii=False), flush=True)
    if args.translate:
        print(json.dumps({'translation': backfill(feed_id=feed_id, limit=args.limit)}, ensure_ascii=False), flush=True)
    with Session(engine()) as db:
        rows = list(db.scalars(select(Article).where(Article.feed_id == feed_id)))
        print(json.dumps({'articles': [{'title': a.title, 'url': a.url, 'published_at': str(a.published_at), 'fulltext': a.content_extent, 'characters': len(a.content_text or ''), 'fulltext_error': a.fulltext_error, 'translation': (a.translation or {}).get('status')} for a in rows]}, ensure_ascii=False), flush=True)


if __name__ == '__main__':
    main()
