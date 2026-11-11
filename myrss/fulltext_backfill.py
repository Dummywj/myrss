"""Explicit administrator backfill; never invoked by API reads or startup."""

from sqlalchemy import or_, select
from sqlalchemy.orm import Session

from myrss.db import engine
from myrss.fulltext import extractor, summary_candidate, summary_candidate_filter
from myrss.models import Article, ArticleFeed


def backfill(*, feed_id=None, limit=100):
    with Session(engine()) as db:
        query = (
            select(Article)
            .where(summary_candidate_filter(Article))
            .order_by(Article.first_seen_at, Article.id)
        )
        if feed_id:
            query = query.where(
                or_(
                    Article.feed_id == feed_id,
                    Article.id.in_(select(ArticleFeed.article_id).where(ArticleFeed.feed_id == feed_id)),
                )
            )
        ids = []
        for article in db.scalars(query).yield_per(100):
            if summary_candidate(article.__dict__):
                ids.append(article.id)
                if len(ids) >= limit:
                    break
    succeeded = failed = 0
    for ident in ids:
        with Session(engine()) as db:
            article = db.get(Article, ident)
            if article is None or not summary_candidate(article.__dict__):
                continue
            entry = {
                k: getattr(article, k)
                for k in (
                    "url",
                    "summary",
                    "content_html",
                    "content_text",
                    "content_source",
                    "content_extent",
                    "media_kind",
                    "cover_image_url",
                )
            }
        result = extractor.enrich(entry)
        with Session(engine()) as db:
            article = db.scalar(select(Article).where(Article.id == ident).with_for_update())
            if article is None or not summary_candidate(article.__dict__):
                continue
            for key in (
                "summary",
                "content_html",
                "content_text",
                "content_source",
                "content_extent",
                "cover_image_url",
                "fulltext_error",
            ):
                if key in result:
                    setattr(article, key, result[key])
            db.commit()
        if result.get("fulltext_error"):
            failed += 1
        else:
            succeeded += 1
    return {"succeeded": succeeded, "failed": failed}
