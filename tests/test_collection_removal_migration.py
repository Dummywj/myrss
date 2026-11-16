"""Exercise the destructive DDL guard against real, isolated PostgreSQL data."""

import pytest
from alembic import command
from alembic.config import Config
from sqlalchemy import inspect, text
from sqlalchemy.exc import IntegrityError

from myrss.db import engine
from myrss.models import Article, Feed

PREVIOUS = "a6d8e9f0b1c2"


@pytest.mark.parametrize("legacy", ["browser_feed", "uestc_article"])
def test_removal_refuses_legacy_data_and_preserves_rows(db, legacy):
    feed = Feed(feed_url="https://example.com/legacy")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key="legacy", title="Retain", summary="Original")
    db.add(article)
    db.commit()
    feed_id, article_id = feed.id, article.id
    db.rollback()
    config = Config("alembic.ini")
    command.downgrade(config, PREVIOUS)
    try:
        with engine().begin() as conn:
            if legacy == "browser_feed":
                conn.execute(text(
                    "UPDATE feeds SET collection_mode='browser', "
                    "browser_target_url='https://example.com/page' WHERE id=:id"
                ), {"id": feed_id})
            else:
                conn.execute(text("UPDATE articles SET platform='uestc' WHERE id=:id"),
                             {"id": article_id})
        with pytest.raises(RuntimeError, match="back up and explicitly remove or migrate"):
            command.upgrade(config, "head")
        with engine().connect() as conn:
            assert conn.scalar(text("SELECT version_num FROM alembic_version")) == PREVIOUS
            assert conn.scalar(text("SELECT count(*) FROM feeds WHERE id=:id"),
                               {"id": feed_id}) == 1
            assert conn.scalar(text("SELECT summary FROM articles WHERE id=:id"),
                               {"id": article_id}) == "Original"
        assert "browser_target_url" in {c["name"] for c in inspect(engine()).get_columns("feeds")}
    finally:
        with engine().begin() as conn:
            conn.execute(text("UPDATE feeds SET collection_mode='rss' WHERE id=:id"),
                         {"id": feed_id})
            conn.execute(text("UPDATE articles SET platform=NULL WHERE id=:id"),
                         {"id": article_id})
        command.upgrade(config, "head")


def test_removal_round_trip_preserves_rss_digest_and_article_state(db):
    feeds = [Feed(feed_url="https://example.com/" + mode, collection_mode=mode)
             for mode in ("rss", "digest")]
    db.add_all(feeds)
    db.flush()
    article = Article(feed_id=feeds[0].id, dedupe_key="retained", title="Retain", summary="Original")
    db.add(article)
    db.commit()
    article_id = article.id
    db.rollback()
    config = Config("alembic.ini")
    command.downgrade(config, PREVIOUS)
    try:
        columns = inspect(engine())
        assert next(c for c in columns.get_columns("feeds")
                    if c["name"] == "browser_target_url")["nullable"]
        assert next(c for c in columns.get_columns("articles")
                    if c["name"] == "browser_metadata")["nullable"]
    finally:
        command.upgrade(config, "head")
    assert "browser_target_url" not in {c["name"] for c in inspect(engine()).get_columns("feeds")}
    assert "browser_metadata" not in {c["name"] for c in inspect(engine()).get_columns("articles")}
    with engine().connect() as conn:
        assert set(conn.scalars(text("SELECT collection_mode FROM feeds"))) == {"rss", "digest"}
        assert conn.scalar(text("SELECT summary FROM articles WHERE id=:id"),
                           {"id": article_id}) == "Original"
    with pytest.raises(IntegrityError), engine().begin() as conn:
        conn.execute(text("UPDATE feeds SET collection_mode='browser'"))
    command.check(config)
