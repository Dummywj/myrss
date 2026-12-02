"""Explicit deterministic display-field repair, without invalidating translations."""

from sqlalchemy import or_, select
from sqlalchemy.orm import Session

from myrss.db import engine
from myrss.models import COLUMN_LESSON_CONTENT_TYPE, Article
from myrss.zh_spacing import space_zh_html, space_zh_text


def backfill(*, dry_run=False):
    counts = {"scanned": 0, "changed": 0, "updated": 0,
              "title_zh": 0, "summary_zh": 0, "content_html_zh": 0}
    with Session(engine()) as db:
        query = select(Article).where(
            Article.content_type.is_distinct_from(COLUMN_LESSON_CONTENT_TYPE),
            or_(
                Article.title_zh.is_not(None), Article.summary_zh.is_not(None),
                Article.content_html_zh.is_not(None),
            ),
        ).order_by(Article.id).with_for_update()
        for article in db.scalars(query).yield_per(100):
            counts["scanned"] += 1
            changed = False
            for field, normalize in (("title_zh", space_zh_text), ("summary_zh", space_zh_text),
                                     ("content_html_zh", space_zh_html)):
                old = getattr(article, field)
                new = normalize(old)
                if new != old:
                    changed = True
                    counts[field] += 1
                    if not dry_run:
                        setattr(article, field, new)
            counts["changed"] += int(changed)
        if not dry_run:
            db.commit()
            counts["updated"] = counts["changed"]
    return {"dry_run": dry_run, **counts}
