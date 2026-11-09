"""Authorized one-off cleanup; run inside API with zh_spacing.py on PYTHONPATH.

Requires a fresh verified pg_dump backup before --apply. Collection must stay stopped.
The default is a read-only inventory. Report contains no credentials or content bodies.
"""

import argparse
import json
import re
from datetime import date
from zoneinfo import ZoneInfo

from sqlalchemy import delete, func, select, update
from sqlalchemy.orm import Session

from myrss.db import engine
from myrss.models import Article, ArticleState, Feed, FeedTask, JobItem, Subscription

try:
    from myrss.zh_spacing import space_zh_html, space_zh_text, space_zh_translation
except ModuleNotFoundError:
    from zh_spacing import space_zh_html, space_zh_text, space_zh_translation


def name(value):
    return re.sub(r"[\s\u200b-\u200f\ufeff]", "", value or "").casefold()


def cleanup(apply=False):
    report = {"apply": apply, "zhihu_deleted": [], "zhihu_kept": [], "deleted": {},
              "spacing_changed": {"articles": 0, "content_html_zh": 0, "title_zh": 0, "translation": 0}}
    with Session(engine()) as db:
        # Atomic inventory, selection, normalization and removal; no collection is started.
        db.connection().exec_driver_sql("LOCK TABLE feeds, subscriptions, articles, article_states IN SHARE ROW EXCLUSIVE MODE")
        feeds = list(db.scalars(select(Feed)))
        zhihu = [f for f in feeds if '/zhihu/' in f.feed_url]
        python = [f for f in feeds if f.feed_url.startswith('https://blog.python.org/')]
        hn = [f for f in feeds if f.feed_url == 'https://hnrss.org/frontpage']
        assert len(python) == 1 and len(hn) == 1, 'Unexpected cleanup target feeds'
        zhihu_ids = []
        for feed in zhihu:
            assert feed.title, 'Creator identity required'
            for article in db.scalars(select(Article).where(Article.feed_id == feed.id)):
                row = {"id": article.id, "title": article.title, "author": article.author,
                       "creator": feed.title}
                mismatch = bool(name(article.author)) and name(article.author) != name(feed.title)
                if article.content_type == 'upvote' or mismatch:
                    zhihu_ids.append(article.id)
                    report['zhihu_deleted'].append(row)
                else:
                    row['reason'] = 'creator author' if name(article.author) else 'unknown author; retained'
                    report['zhihu_kept'].append(row)
        python_ids = list(db.scalars(select(Article.id).where(Article.feed_id == python[0].id)))
        hn_ids = [a.id for a in db.scalars(select(Article).where(Article.feed_id == hn[0].id))
                  if a.published_at is None or a.published_at.astimezone(ZoneInfo('Asia/Shanghai')).date() != date(2026, 11, 4)]
        for category, ids in [('zhihu_activity_reshares', zhihu_ids), ('python_blog', python_ids), ('hn_other_dates', hn_ids)]:
            states = db.execute(delete(ArticleState).where(ArticleState.article_id.in_(ids))).rowcount
            articles = db.execute(delete(Article).where(Article.id.in_(ids))).rowcount
            report['deleted'][category] = {'articles': articles, 'states': states}
        report['deleted']['python_subscriptions'] = db.execute(delete(Subscription).where(Subscription.feed_id == python[0].id)).rowcount
        task_ids = select(FeedTask.id).where(FeedTask.feed_id == python[0].id)
        report['deleted']['python_task_links_cleared'] = db.execute(update(JobItem).where(JobItem.task_id.in_(task_ids)).values(task_id=None)).rowcount
        report['deleted']['python_tasks'] = db.execute(delete(FeedTask).where(FeedTask.feed_id == python[0].id)).rowcount
        report['deleted']['python_feeds'] = db.execute(delete(Feed).where(Feed.id == python[0].id)).rowcount
        for article in db.scalars(select(Article)):
            changed = False
            for field, normalize in [('content_html_zh', space_zh_html), ('title_zh', space_zh_text), ('translation', space_zh_translation)]:
                original = getattr(article, field)
                normalized = normalize(original)
                if original != normalized:
                    setattr(article, field, normalized)
                    report['spacing_changed'][field] += 1
                    changed = True
            report['spacing_changed']['articles'] += changed
        db.flush()
        report['remaining'] = {
            'articles': db.scalar(select(func.count()).select_from(Article)),
            'states': db.scalar(select(func.count()).select_from(ArticleState)),
            'zhihu_articles': db.scalar(select(func.count()).select_from(Article).where(Article.feed_id.in_([f.id for f in zhihu]))),
            'zhihu_explicit_upvotes': db.scalar(select(func.count()).select_from(Article).where(Article.content_type == 'upvote')),
            'hn_articles': db.scalar(select(func.count()).select_from(Article).where(Article.feed_id == hn[0].id)),
            'python_articles': db.scalar(select(func.count()).select_from(Article).where(Article.feed_id == python[0].id)),
            'python_feeds': db.scalar(select(func.count()).select_from(Feed).where(Feed.id == python[0].id)),
            'python_subscriptions': db.scalar(select(func.count()).select_from(Subscription).where(Subscription.feed_id == python[0].id)),
        }
        assert report['remaining']['hn_articles'] == 8
        if apply:
            db.commit()
        else:
            db.rollback()
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--apply', action='store_true')
    print(json.dumps(cleanup(parser.parse_args().apply), ensure_ascii=False, indent=2))
