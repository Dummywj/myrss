"""Explicit administrator backfill; never invoked by API reads or startup."""

from sqlalchemy import select
from sqlalchemy.orm import Session

from myrss.db import engine
from myrss.fulltext import extractor
from myrss.models import Article


def backfill(*, feed_id=None, limit=100):
    with Session(engine()) as db:
        query = (
            select(Article.id)
            .where(Article.content_extent == "summary", Article.media_kind == "text")
            .order_by(Article.first_seen_at, Article.id)
            .limit(limit)
        )
        if feed_id:
            query = query.where(Article.feed_id == feed_id)
        ids = list(db.scalars(query))
    succeeded = failed = 0
    for ident in ids:
        with Session(engine()) as db:
            article = db.get(Article, ident)
            if article is None or article.content_extent != "summary":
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
            if article is None or article.content_extent != "summary":
                continue
            for key in (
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
