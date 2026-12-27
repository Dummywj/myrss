"""Global article identity maintenance and explicit administrator import."""

import hashlib
import re

from sqlalchemy import select, text
from sqlalchemy.orm import Session

from myrss.article_identity import canonical_url
from myrss.db import engine
from myrss.models import (
    COLUMN_LESSON_CONTENT_TYPE,
    Annotation,
    Article,
    ArticleFeed,
    ArticleImage,
    ArticleState,
    ChatConversation,
    Subscription,
    now,
    uid,
)


def _canonicalize(db):
    rows = db.scalars(select(Article).where(
        Article.url.is_not(None),
        Article.content_type.is_distinct_from(COLUMN_LESSON_CONTENT_TYPE),
    ))
    groups = {}
    for article in rows:
        value = canonical_url(article.url)
        if value:
            groups.setdefault(value, []).append(article)
    return groups


def _winner(rows):
    # Prefer an article whose full body and translation are already complete;
    # break ties by first observation to keep existing cursors stable.
    return min(
        rows,
        key=lambda a: (
            not (a.content_extent == "full" and a.content_source == "web"),
            not ((a.translation or {}).get("status") == "done"),
            a.first_seen_at or now(),
            a.id,
        ),
    )


def _merge_article(db, winner, loser):
    # User state is an OR merge with the newest timestamp retained.
    for state in list(db.scalars(select(ArticleState).where(ArticleState.article_id == loser.id))):
        target = db.scalar(
            select(ArticleState).where(
                ArticleState.owner_id == state.owner_id, ArticleState.article_id == winner.id
            )
        )
        if target:
            target.is_read = target.is_read or state.is_read
            target.is_starred = target.is_starred or state.is_starred
            target.updated_at = max(target.updated_at, state.updated_at)
            db.delete(state)
        else:
            state.article_id = winner.id
    for image in list(db.scalars(select(ArticleImage).where(ArticleImage.article_id == loser.id))):
        duplicate = db.scalar(
            select(ArticleImage).where(
                ArticleImage.article_id == winner.id,
                ArticleImage.source_url == image.source_url,
            )
        )
        if duplicate:
            db.delete(image)
        else:
            image.article_id = winner.id
    for annotation in list(db.scalars(select(Annotation).where(Annotation.article_id == loser.id))):
        annotation.article_id = winner.id
    for binding in list(db.scalars(select(ArticleFeed).where(ArticleFeed.article_id == loser.id))):
        duplicate = db.scalar(
            select(ArticleFeed).where(
                ArticleFeed.article_id == winner.id, ArticleFeed.feed_id == binding.feed_id
            )
        )
        if duplicate:
            db.delete(binding)
        else:
            binding.article_id = winner.id
    # Keep the richest source fields and the completed translation.  This is
    # deliberately field-by-field so a partial duplicate cannot erase content.
    for name in (
        "title", "summary", "content_html", "content_text", "content_source",
        "cover_image_url", "media_kind", "platform", "content_type", "content_html_zh",
        "ai_summary_html", "title_zh", "summary_zh", "translation", "fulltext_error",
        "content_extent", "filter_reason", "stage", "published_at", "author",
    ):
        current, incoming = getattr(winner, name), getattr(loser, name)
        if (current is None or current == "" or current == "none") and incoming not in (None, ""):
            setattr(winner, name, incoming)
    stage_rank = {
        "discovered": 0, "body_ready": 1, "assets_ready": 2,
        "processed": 3, "filtered": 4, "published": 5,
    }
    if stage_rank.get(loser.stage, -1) > stage_rank.get(winner.stage, -1):
        winner.stage = loser.stage
        winner.stage_error = loser.stage_error
        winner.published_to_clients_at = loser.published_to_clients_at
    if winner.translation is None and loser.translation is not None:
        winner.translation = loser.translation
    for conversation in list(
        db.scalars(select(ChatConversation).where(ChatConversation.article_id == loser.id))
    ):
        existing = db.scalar(
            select(ChatConversation).where(
                ChatConversation.owner_id == conversation.owner_id,
                ChatConversation.article_id == winner.id,
            )
        )
        if existing:
            db.execute(
                text("UPDATE chat_messages SET conversation_id=:new WHERE conversation_id=:old"),
                {"new": existing.id, "old": conversation.id},
            )
            db.delete(conversation)
        else:
            conversation.article_id = winner.id
    db.delete(loser)


def dedupe(*, dry_run=True, limit=0):
    """Canonicalize and merge duplicate URLs in one transaction.

    Dry-run is the default.  Applying is idempotent and holds the same advisory
    lock as collection, so a refresh cannot create a duplicate during cleanup.
    """
    with Session(engine()) as db:
        db.execute(text("SELECT pg_advisory_xact_lock(726202611)"))
        groups = _canonicalize(db)
        duplicates = [(url, rows) for url, rows in groups.items() if len(rows) > 1]
        if limit:
            duplicates = duplicates[:limit]
        report = {
            "scanned": sum(len(rows) for rows in groups.values()),
            "duplicate_groups": len(duplicates),
            "duplicate_articles": sum(len(rows) - 1 for _, rows in duplicates),
            "merged": 0,
            "dry_run": dry_run,
        }
        if dry_run:
            return report
        for url, rows in duplicates:
            winner = _winner(rows)
            winner.canonical_url = url
            for article in rows:
                if article.id != winner.id:
                    _merge_article(db, winner, article)
                    report["merged"] += 1
        for url, rows in groups.items():
            if rows:
                rows[0].canonical_url = url if len(rows) == 1 else canonical_url(rows[0].url)
        db.commit()
        return report


def add_article(*, subscription_id, url, title, body_html, summary="", published_at=None):
    """Idempotently import one reviewed article into an existing subscription."""
    value = canonical_url(url)
    if not value:
        raise ValueError("url must be a public HTTP(S) URL")
    if not title.strip() or not body_html.strip():
        raise ValueError("title and body are required")
    with Session(engine()) as db:
        db.execute(text("SELECT pg_advisory_xact_lock(726202611)"))
        sub = db.get(Subscription, subscription_id)
        if sub is None:
            raise ValueError("subscription not found")
        candidates = list(
            db.scalars(select(Article).where(
                Article.url.is_not(None),
                Article.content_type.is_distinct_from(COLUMN_LESSON_CONTENT_TYPE),
            ).with_for_update())
        )
        article = next((candidate for candidate in candidates if canonical_url(candidate.url) == value), None)
        if article is None:
            text_body = re.sub(r"<[^>]+>", " ", body_html)
            text_body = re.sub(r"\s+", " ", text_body).strip()
            article = Article(
                feed_id=sub.feed_id,
                canonical_url=value,
                dedupe_key=hashlib.sha256(value.encode()).hexdigest(),
                title=title.strip(),
                url=url,
                summary=summary,
                content_html=body_html,
                content_text=text_body,
                content_source="web",
                content_extent="full",
                stage="discovered",
                published_at=published_at,
            )
            db.add(article)
            db.flush()
            created = True
        else:
            created = False
        db.execute(
            text(
                "INSERT INTO article_feeds (id, article_id, feed_id) VALUES (:id,:article,:feed) "
                "ON CONFLICT (article_id, feed_id) DO NOTHING"
            ),
            {"id": uid(), "article": article.id, "feed": sub.feed_id},
        )
        db.commit()
        return {"article_id": article.id, "created": created, "canonical_url": value}
