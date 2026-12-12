import re
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest
from sqlalchemy import select

from myrss.anthropic_sources import import_sources, read_manifest, select_initial_entries
from myrss.article_identity import canonical_url
from myrss.models import (
    Article,
    ArticleFeed,
    ArticleImage,
    ArticleState,
    Feed,
    Group,
    Subscription,
    User,
    now,
)
from myrss.worker import store_entries


def test_manifest_contains_eight_distinct_column_targets():
    manifest = read_manifest()
    sources = manifest["sources"]
    keys = {source["key"] for source in sources}
    urls = [source["url"] for source in sources]
    targets = [target for source in sources for target in source["targets"]]

    assert len(sources) == 7
    assert len(keys | {"news"}) == 8
    assert len(urls) == len(set(urls))
    assert len(targets) == len(set(targets))
    assert sum(len(source["targets"]) for source in sources if source["key"] == "engineering") == 14
    assert sum(len(source["targets"]) for source in sources if source["key"] == "claude-dev") == 23


def test_manifest_year_lists_match_reviewed_url_document():
    manifest = read_manifest()
    document = (Path(__file__).resolve().parent.parent / "docs" / "anthropic-source-scope.md").read_text()
    engineering_text = document.split("Engineering has 14 targets.", 1)[1].split("Claude.dev has 23 targets.", 1)[0]
    developers_text = document.split("Claude.dev has 23 targets.", 1)[1].split("The newest distinct targets", 1)[0]
    expected = {
        "engineering": set(re.findall(r"^- (https://\S+)$", engineering_text, re.MULTILINE)),
        "claude-dev": set(re.findall(r"^- (https://\S+)$", developers_text, re.MULTILINE)),
    }

    for source in manifest["sources"]:
        if source["key"] in expected:
            assert set(source["targets"]) == expected[source["key"]]


def test_initial_selection_requires_exact_targets_and_inclusive_cutoff():
    cutoff = "2025-12-13T00:00:00+08:00"
    at_cutoff = datetime.fromisoformat(cutoff).astimezone(UTC)
    entries = [
        {"url": "https://example.com/expected/", "published_at": at_cutoff},
        {"url": "https://example.com/unrelated", "published_at": at_cutoff},
    ]

    selected = select_initial_entries(entries, ["https://example.com/expected"], since=cutoff)

    assert [entry["url"] for entry in selected] == ["https://example.com/expected/"]


def test_initial_selection_includes_end_date_and_excludes_the_following_day():
    target = "https://example.com/expected"
    end_of_window = {
        "url": target,
        "published_at": datetime.fromisoformat("2026-12-13T23:59:59+08:00").astimezone(UTC),
    }
    after_window = {
        **end_of_window,
        "published_at": datetime.fromisoformat("2026-12-14T00:00:00+08:00").astimezone(UTC),
    }

    assert select_initial_entries([end_of_window], [target]) == [end_of_window]
    with pytest.raises(ValueError, match="outside the approved date window"):
        select_initial_entries([after_window], [target])


def test_initial_selection_rejects_targets_without_publication_dates():
    with pytest.raises(ValueError, match="no publication date"):
        select_initial_entries([{"url": "https://example.com/target"}], ["https://example.com/target"])


def test_initial_selection_fails_when_any_target_is_absent():
    with pytest.raises(ValueError, match="missing expected target URLs"):
        select_initial_entries([], ["https://example.com/target"])


def test_initial_import_is_exact_idempotent_and_preserves_read_articles(db):
    manifest = read_manifest()
    owner = User(name="anthropic-import")
    db.add(owner)
    db.flush()

    news_group = Group(owner_id=owner.id, name="Anthropic News")
    news_feed = Feed(feed_url="https://rsshub.app/anthropic/news", title="Anthropic News")
    legacy_feed = Feed(feed_url="https://example.com/legacy", title="Legacy")
    db.add_all([news_group, news_feed, legacy_feed])
    db.flush()
    news_subscription = Subscription(
        owner_id=owner.id,
        feed_id=news_feed.id,
        group_id=news_group.id,
        display_title="Anthropic News",
        next_refresh_at=now(),
    )
    db.add(news_subscription)
    db.flush()

    existing_articles = []
    for url, title in [
        (manifest["existing_news"]["target"], "Existing News"),
        (manifest["sources"][1]["targets"][0], "Existing Claude.dev"),
    ]:
        article = Article(
            feed_id=news_feed.id if title == "Existing News" else legacy_feed.id,
            canonical_url=canonical_url(url),
            dedupe_key=title,
            title=title,
            url=url,
            summary="existing summary",
            content_html="<article><p>Existing full body</p><pre><code>kept()</code></pre><img src=\"https://example.com/image.png\"></article>",
            content_text="Existing full body kept()",
            content_source="web",
            cover_image_url="https://example.com/image.png",
            content_extent="full",
            stage="published",
        )
        db.add(article)
        db.flush()
        db.add(ArticleFeed(article_id=article.id, feed_id=article.feed_id))
        if title == "Existing Claude.dev":
            db.add(ArticleImage(
                article_id=article.id,
                source_url="https://example.com/image.png",
                is_cover=True,
                status="stored",
                sha256="a" * 64,
                ext="png",
                content_type="image/png",
                size=123,
            ))
        db.add(ArticleState(owner_id=owner.id, article_id=article.id, is_read=True, is_starred=True))
        existing_articles.append(article)
    db.commit()
    saved_body = existing_articles[1].content_html

    def fake_fetch(url):
        source = next(item for item in manifest["sources"] if item["url"] == url)
        xml_items = "".join(
            f"<item><title>Target {index}</title><link>{target}</link>"
            "<pubDate>Tue, 13 Jan 2026 12:00:00 GMT</pubDate>"
            "<description>&lt;p&gt;Feed summary&lt;/p&gt;</description></item>"
            for index, target in enumerate(source["targets"])
        )
        return {
            "content": f"<rss version='2.0'><channel><title>{source['title']}</title>{xml_items}</channel></rss>".encode(),
            "url": url,
        }

    first = import_sources(db, owner.id, apply=True, fetcher=fake_fetch)
    second = import_sources(db, owner.id, apply=True, fetcher=fake_fetch)
    engineering_feed = db.scalar(select(Feed).where(
        Feed.feed_url == manifest["sources"][0]["url"],
    ))
    latest = db.scalar(select(Article.published_at).where(
        Article.feed_id == engineering_feed.id,
    ).order_by(Article.published_at.desc()).limit(1))
    next_entry = {
        "dedupe_key": "incremental-new",
        "title": "Incremental article",
        "url": "https://www.anthropic.com/research/incremental-new",
        "published_at": latest + timedelta(seconds=1),
        "summary": "Incremental feed summary",
    }
    out_of_window = {
        **next_entry,
        "dedupe_key": "out-of-window",
        "url": "https://www.anthropic.com/research/out-of-window",
        "published_at": datetime.fromisoformat("2025-12-12T00:00:00+08:00"),
    }
    assert store_entries(db, engineering_feed.id, [next_entry, out_of_window]) == 1
    assert store_entries(db, engineering_feed.id, [next_entry]) == 0

    assert sum(item["selected"] for item in first["sources"]) == 42
    assert first["new_articles"] == 41
    assert second["new_articles"] == 0
    assert db.scalar(select(Subscription.id).where(
        Subscription.owner_id == owner.id,
        Subscription.feed_id == news_feed.id,
    )) == news_subscription.id
    saved_article = db.scalar(select(Article).where(Article.id == existing_articles[1].id))
    assert saved_article.content_html == saved_body
    assert saved_article.content_extent == "full"
    assert saved_article.cover_image_url == "https://example.com/image.png"
    assert db.scalar(select(ArticleImage.id).where(
        ArticleImage.article_id == saved_article.id,
        ArticleImage.is_cover.is_(True),
        ArticleImage.status == "stored",
    )) is not None
    assert db.scalar(select(Article).where(Article.url == next_entry["url"])) is not None
    assert db.scalar(select(Article).where(Article.url == out_of_window["url"])) is None
    for article in existing_articles:
        state = db.scalar(select(ArticleState).where(ArticleState.article_id == article.id))
        assert state.is_read and state.is_starred
    assert db.scalar(select(ArticleFeed.id).where(
        ArticleFeed.article_id == existing_articles[1].id,
        ArticleFeed.feed_id == db.scalar(select(Feed.id).where(
            Feed.feed_url == manifest["sources"][1]["url"],
        )),
    )) is not None
