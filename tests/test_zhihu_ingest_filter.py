from sqlalchemy import select

from myrss.models import Article, Feed
from myrss.worker import store_entries


def test_zhihu_upvotes_are_dropped_at_storage_for_all_collectors(db):
    feed = Feed(feed_url='https://rsshub.app/zhihu/people/activities/example')
    db.add(feed)
    db.flush()
    entries = [{'dedupe_key': str(i), 'title': 'Title', 'summary': '', 'platform': platform,
                'content_type': kind, 'url': f'https://example.com/{i}'}
               for i, (platform, kind) in enumerate([
                   ('zhihu', 'upvote'), ('zhihu', 'answer'), ('zhihu', 'article'), ('rss', 'article')])]
    assert store_entries(db, feed.id, entries) == 3
    db.commit()
    assert [(a.platform, a.content_type) for a in db.scalars(select(Article).order_by(Article.dedupe_key))] == [
        ('zhihu', 'answer'), ('zhihu', 'article'), ('rss', 'article')]
