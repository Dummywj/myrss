"""Incremental indexing for the worker and administrative commands."""

import hashlib
import struct
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass

from sqlalchemy import exists, func, select, tuple_
from sqlalchemy.orm import Session

from myrss.config import settings
from myrss.db import engine
from myrss.models import Article, ArticleSearchChunk, now
from myrss.search import prepare_chunks
from myrss.search_embeddings import (
    EMBEDDING_BATCH_SIZE,
    EmbeddingError,
    compatible_embeddings,
    embedding_profile,
    log,
    request_embeddings,
)

WORKER_BATCH = 4
ACTIVE_POLL_SECONDS = 2
IDLE_POLL_SECONDS = 30
RETRY_SECONDS = 60


@dataclass
class IndexResult:
    scanned: int = 0
    updated: int = 0
    embedded: int = 0
    skipped: int = 0
    failed: int = 0


def pending_articles(config, embed, force):
    articles = select(Article.id).where(Article.stage == "published")
    if force:
        return articles
    chunk = ArticleSearchChunk
    pending = Article.search_chunks_current.is_(False) | ~exists().where(
        chunk.article_id == Article.id, chunk.chunk_index == 0,
    )
    if embed:
        model, dim = embedding_profile(config)
        pending |= exists().where(
            chunk.article_id == Article.id,
            chunk.content != "",
            chunk.embedding_model.is_distinct_from(model)
            | chunk.embedding_dim.is_distinct_from(dim)
            | func.octet_length(chunk.embedding).is_distinct_from(dim * 4),
        )
    return articles.where(pending)


def index_article(ident, config, *, embed, force, result):
    lock = int.from_bytes(hashlib.sha256(f"search:{ident}".encode()).digest()[:8], "big", signed=True)
    chunk_model = ArticleSearchChunk
    with Session(engine()) as db:
        # Serialize writes across the worker and CLI without locking the article during HTTP.
        acquired = db.scalar(select(func.pg_try_advisory_xact_lock(lock)))
        article = db.get(Article, ident) if acquired else None
        if not article or article.stage != "published":
            result.skipped += 1
            return
        chunks = prepare_chunks(article)
        fingerprints = [chunk.fingerprint for chunk in chunks]
        existing = {
            row.chunk_index: row for row in db.scalars(
                select(chunk_model).where(chunk_model.article_id == ident)
            )
        }
        model, dimensions = embedding_profile(config)
        pending = []
        for index, chunk in enumerate(chunks):
            row = existing.get(index)
            compatible = (
                row and row.content_fingerprint == fingerprints[index]
                and row.embedding_model == model and row.embedding_dim == dimensions
                and row.embedding and len(row.embedding) == dimensions * 4
            )
            if embed and chunk.content and (force or not compatible):
                pending.append(index)

        vectors = {}
        failed = False
        for start in range(0, len(pending), EMBEDDING_BATCH_SIZE):
            batch = pending[start:start + EMBEDDING_BATCH_SIZE]
            try:
                embeddings = request_embeddings(
                    config, [chunks[index].content for index in batch],
                    timeout=config.embedding_index_timeout,
                )
            except EmbeddingError as exc:
                log.warning("search_index_embedding_failed reason=%s", exc)
                failed = True
                break
            vectors.update(zip(batch, embeddings, strict=True))

        article = db.get(Article, ident, populate_existing=True, with_for_update=True)
        if not article or article.stage != "published" or chunks != prepare_chunks(article):
            result.skipped += 1
            return
        changed = not article.search_chunks_current
        encoder = struct.Struct(f"<{dimensions}f")
        for index, chunk in enumerate(chunks):
            row = existing.pop(index, None)
            if row is None:
                row = chunk_model(article_id=ident, chunk_index=index)
                db.add(row)
            if row.content_fingerprint != fingerprints[index] or row.kind != chunk.kind:
                row.content = chunk.content
                row.content_fingerprint = fingerprints[index]
                row.kind = chunk.kind
                row.embedding, row.embedding_model, row.embedding_dim = None, None, None
                row.updated_at = now()
                changed = True
            if index in vectors:
                row.embedding = encoder.pack(*vectors[index])
                row.embedding_model, row.embedding_dim = model, dimensions
                row.updated_at = now()
                changed = True
        for row in existing.values():
            db.delete(row)
            changed = True
        article.search_chunks_current = True
        db.commit()
        result.updated += int(changed)
        result.embedded += len(vectors)
        result.failed += int(failed)
        result.skipped += int(not changed and not failed)


def backfill(*, limit=None, force=False, lexical_only=False):
    config = settings()
    embed = bool(config.embedding_base_url.strip()) and not lexical_only
    result = IndexResult()
    cursor = None
    while limit is None or result.scanned < limit:
        stmt = pending_articles(config, embed, force).add_columns(Article.first_seen_at)
        if cursor is not None:
            stmt = stmt.where(tuple_(Article.first_seen_at, Article.id) < cursor)
        batch_size = min(100, limit - result.scanned) if limit is not None else 100
        with Session(engine()) as db:
            rows = db.execute(stmt.order_by(Article.first_seen_at.desc(), Article.id.desc())
                              .limit(batch_size)).all()
        if not rows:
            break
        for ident, first_seen_at in rows:
            cursor = (first_seen_at, ident)
            result.scanned += 1
            index_article(ident, config, embed=embed, force=force, result=result)
            if result.failed:
                # Continue indexing text without repeating the failing request across this page.
                embed = False
        if result.failed:
            break
    return asdict(result)


def status(db):
    config = settings()
    enabled = bool(config.embedding_base_url.strip())
    chunk = ArticleSearchChunk
    published = select(Article.id).where(Article.stage == "published")
    current = published.where(Article.search_chunks_current.is_(True))
    chunks = select(chunk.id).where(chunk.article_id.in_(current))

    def count(stmt):
        return db.scalar(select(func.count()).select_from(stmt.subquery()))

    return {
        "embedding_enabled": enabled,
        "embedding_model": config.embedding_model,
        "embedding_dimensions": config.embedding_dimensions,
        "published_articles": count(published),
        "pending_articles": count(pending_articles(config, enabled, False)),
        "chunks": count(chunks),
        "compatible_embeddings": count(chunks.where(*compatible_embeddings(config))),
    }


class SearchIndexer:
    def __init__(self):
        self.pool = ThreadPoolExecutor(max_workers=1, thread_name_prefix="search-index")
        self.future = None
        self.next_run = 0.0

    def tick(self):
        current = time.monotonic()
        if self.future is not None:
            if not self.future.done():
                return
            try:
                result = self.future.result()
                delay = ACTIVE_POLL_SECONDS if result["scanned"] else IDLE_POLL_SECONDS
                if result["failed"]:
                    delay = RETRY_SECONDS
            except Exception as exc:
                log.warning("search_index_failed reason=%s", type(exc).__name__)
                delay = RETRY_SECONDS
            self.future = None
            self.next_run = current + delay
        if current >= self.next_run:
            self.future = self.pool.submit(backfill, limit=WORKER_BATCH)

    def shutdown(self):
        self.pool.shutdown(wait=True)
