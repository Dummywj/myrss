import importlib
import json
import re
from datetime import UTC, datetime, timedelta
from pathlib import Path

import pytest
from alembic.migration import MigrationContext
from alembic.operations import Operations
from sqlalchemy import select

from myrss.anthropic_sources import import_sources, read_manifest, select_initial_entries
from myrss.article_identity import canonical_url
from myrss.models import (
    Article,
    ArticleFeed,
    ArticleImage,
    ArticleState,
    Feed,
    FeedTask,
    Group,
    Subscription,
    User,
    now,
)
from myrss.worker import claim_task, execute_task, store_entries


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
    claude_articles = next(source for source in sources if source["key"] == "claude-articles")
    assert claude_articles["url"] == "https://claude.com/resources/articles/rss.xml"
    assert claude_articles["legacy_urls"] == ["https://rsshub.app/claude/blog?limit=100"]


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
    legacy_feed = Feed(
        feed_url="https://rsshub.app/claude/blog?limit=100",
        title="Claude Articles",
        etag='"legacy-etag"',
        last_modified="legacy-date",
    )
    db.add_all([news_group, news_feed, legacy_feed])
    db.flush()
    news_subscription = Subscription(
        owner_id=owner.id,
        feed_id=news_feed.id,
        group_id=news_group.id,
        display_title="Anthropic News",
        next_refresh_at=now(),
    )
    legacy_group = Group(owner_id=owner.id, name="My Saved Claude Group")
    db.add_all([news_subscription, legacy_group])
    db.flush()
    legacy_subscription = Subscription(
        owner_id=owner.id,
        feed_id=legacy_feed.id,
        group_id=legacy_group.id,
        display_title="My Claude Articles",
        paused=True,
        next_refresh_at=now(),
    )
    db.add(legacy_subscription)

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
    assert db.scalar(select(Subscription.id).where(
        Subscription.owner_id == owner.id,
        Subscription.feed_id == legacy_feed.id,
    )) == legacy_subscription.id
    assert legacy_subscription.paused
    assert legacy_subscription.group_id == legacy_group.id
    assert legacy_subscription.display_title == "My Claude Articles"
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
    assert db.get(Feed, legacy_feed.id).feed_url == "https://claude.com/resources/articles/rss.xml"
    assert db.get(Feed, legacy_feed.id).etag is None
    assert db.get(Feed, legacy_feed.id).last_modified is None


def test_latest_only_import_excludes_unselected_tied_entry_on_refresh(db):
    manifest = read_manifest()
    owner = User(name="anthropic-latest-only")
    db.add(owner)
    db.flush()
    news = manifest["existing_news"]
    news_feed = Feed(feed_url="https://example.com/news", title="News")
    news_group = Group(owner_id=owner.id, name="Anthropic News")
    db.add_all([news_feed, news_group])
    db.flush()
    db.add(Subscription(
        owner_id=owner.id, feed_id=news_feed.id, group_id=news_group.id,
        display_title="News", next_refresh_at=now(),
    ))
    # The user already has the competing old item under another feed.
    old_feed = Feed(feed_url="https://example.com/alignment-legacy", title="Alignment")
    db.add(old_feed)
    db.flush()
    tied_at = datetime.fromisoformat("2026-12-13T12:00:00+00:00")
    old_article = Article(
        feed_id=old_feed.id, canonical_url=canonical_url("https://alignment.anthropic.com/2026/hhh-robots/"),
        dedupe_key="legacy-guid", title="Old hhh-robots", url="https://alignment.anthropic.com/2026/hhh-robots/",
        published_at=tied_at, summary="old", content_html="<p>Read</p>", stage="published",
    )
    db.add(old_article)
    db.flush()
    db.add_all([
        ArticleFeed(article_id=old_article.id, feed_id=old_feed.id),
        ArticleState(owner_id=owner.id, article_id=old_article.id, is_read=True, is_starred=True),
    ])
    news_article = Article(
        feed_id=news_feed.id, canonical_url=canonical_url(news["target"]),
        dedupe_key="news", title="News target", url=news["target"], summary="", stage="published",
    )
    db.add(news_article)
    db.flush()
    db.add(ArticleFeed(article_id=news_article.id, feed_id=news_feed.id))
    db.commit()

    alignment = next(source for source in manifest["sources"] if source["key"] == "alignment")
    target_url = alignment["targets"][0]

    def fake_fetch(url):
        source = next(item for item in manifest["sources"] if item["url"] == url)
        xml_items = "".join(
            f"<item><guid>new-guid-{index}</guid><title>Target {index}</title><link>{target}</link>"
            "<pubDate>Sun, 13 Dec 2026 12:00:00 GMT</pubDate></item>"
            for index, target in enumerate(source["targets"])
        )
        return {
            "content": f"<rss version='2.0'><channel><title>{source['title']}</title>{xml_items}</channel></rss>".encode(),
            "url": url,
        }

    import_sources(db, owner.id, apply=True, fetcher=fake_fetch)
    alignment_feed = db.scalar(select(Feed).where(Feed.feed_url == alignment["url"]))
    assert alignment_feed.collect_since == tied_at + timedelta(microseconds=1)
    target_article = db.scalar(select(Article).where(Article.canonical_url == canonical_url(target_url)))
    assert target_article is not None
    assert target_article.dedupe_key != old_article.dedupe_key
    alignment_subscription = db.scalar(select(Subscription).where(
        Subscription.owner_id == owner.id, Subscription.feed_id == alignment_feed.id,
    ))
    alignment_subscription.paused = True
    alignment_subscription.display_title = "My saved alignment name"
    db.commit()
    import_sources(db, owner.id, apply=True, fetcher=fake_fetch)
    assert alignment_feed.collect_since == tied_at + timedelta(microseconds=1)
    assert db.scalar(select(Subscription.id).where(
        Subscription.owner_id == owner.id, Subscription.feed_id == alignment_feed.id,
    )) == alignment_subscription.id
    assert alignment_subscription.paused
    assert alignment_subscription.display_title == "My saved alignment name"

    old_entry = {
        "dedupe_key": "refreshed-old-guid", "title": "Old hhh-robots refreshed",
        "url": old_article.url, "published_at": tied_at, "summary": "old",
    }
    future_entry = {
        "dedupe_key": "future-guid", "title": "Future alignment article",
        "url": target_url + "-future", "published_at": tied_at + timedelta(seconds=1),
        "summary": "future",
    }
    assert store_entries(db, alignment_feed.id, [old_entry, future_entry]) == 1
    assert store_entries(db, alignment_feed.id, [old_entry, future_entry]) == 0
    assert db.scalar(select(Article.id).where(Article.url == old_article.url)) == old_article.id
    assert db.scalar(select(Article.title).where(Article.id == old_article.id)) == "Old hhh-robots"
    assert db.scalar(select(ArticleFeed.id).where(
        ArticleFeed.article_id == old_article.id,
        ArticleFeed.feed_id == alignment_feed.id,
    )) is None
    state = db.scalar(select(ArticleState).where(ArticleState.article_id == old_article.id))
    assert state.is_read and state.is_starred
    assert db.scalar(select(Article).where(Article.url == future_entry["url"])) is not None


def test_import_allowlist_does_not_change_cutoff_or_obey_a_later_watermark(db):
    manifest = read_manifest()
    owner = User(name="anthropic-existing-cutoff")
    db.add(owner)
    db.flush()
    news = manifest["existing_news"]
    news_feed = Feed(feed_url="https://example.com/news", title="News")
    news_group = Group(owner_id=owner.id, name="Anthropic News")
    db.add_all([news_feed, news_group])
    db.flush()
    news_subscription = Subscription(
        owner_id=owner.id, feed_id=news_feed.id, group_id=news_group.id,
        display_title="News", next_refresh_at=now(),
    )
    db.add(news_subscription)
    news_article = Article(
        feed_id=news_feed.id, canonical_url=canonical_url(news["target"]),
        dedupe_key="news", title="News", url=news["target"], summary="", stage="published",
    )
    db.add(news_article)
    db.flush()
    db.add(ArticleFeed(article_id=news_article.id, feed_id=news_feed.id))

    alignment = next(source for source in manifest["sources"] if source["key"] == "alignment")
    target_time = datetime.fromisoformat("2026-11-15T12:00:00+00:00")
    prior_cutoff = target_time + timedelta(microseconds=1)
    alignment_feed = Feed(
        feed_url=alignment["url"], title=alignment["title"], collect_since=prior_cutoff,
    )
    db.add(alignment_feed)
    db.flush()
    later_article = Article(
        feed_id=alignment_feed.id, canonical_url=canonical_url("https://alignment.anthropic.com/2026/later"),
        dedupe_key="later", title="Later", url="https://alignment.anthropic.com/2026/later",
        published_at=target_time + timedelta(seconds=1), summary="later", stage="published",
    )
    db.add(later_article)
    db.flush()
    db.add(ArticleFeed(article_id=later_article.id, feed_id=alignment_feed.id))
    db.commit()

    def fake_fetch(url):
        source = next(item for item in manifest["sources"] if item["url"] == url)
        xml_items = "".join(
            f"<item><title>Target {index}</title><link>{target}</link>"
            "<pubDate>Sun, 15 Nov 2026 12:00:00 GMT</pubDate></item>"
            for index, target in enumerate(source["targets"])
        )
        return {
            "content": f"<rss version='2.0'><channel><title>{source['title']}</title>{xml_items}</channel></rss>".encode(),
            "url": url,
        }

    import_sources(db, owner.id, apply=True, fetcher=fake_fetch)

    selected = alignment["targets"][0]
    assert db.scalar(select(Article.id).where(Article.canonical_url == canonical_url(selected)))
    assert alignment_feed.collect_since == prior_cutoff


def test_migration_and_normal_worker_refresh_exclude_tied_history(db):
    manifest = read_manifest()
    owner = User(name="anthropic-worker-refresh")
    alignment = next(source for source in manifest["sources"] if source["key"] == "alignment")
    selected_url = alignment["targets"][0]
    tied_at = datetime.fromisoformat("2026-11-15T12:00:00+00:00")
    alignment_feed = Feed(
        feed_url=alignment["url"], title=alignment["title"], collect_since=tied_at,
    )
    manifest_sources = {source["key"]: source for source in manifest["sources"]}
    pre_adjusted_feed = Feed(
        feed_url=manifest_sources["claude-articles"]["url"],
        collect_since=tied_at + timedelta(microseconds=1),
    )
    custom_feed = Feed(
        feed_url=manifest_sources["research"]["url"],
        collect_since=tied_at - timedelta(days=1),
    )
    year_feed = Feed(
        feed_url=manifest_sources["engineering"]["url"],
        collect_since=datetime.fromisoformat("2025-12-13T00:00:00+08:00"),
    )
    unbounded_feed = Feed(feed_url=manifest_sources["transformer-circuits"]["url"])
    old_feed = Feed(feed_url="https://example.com/old-alignment", title="Old alignment")
    db.add(owner)
    db.flush()
    group = Group(owner_id=owner.id, name="Anthropic Alignment")
    db.add_all([
        alignment_feed, pre_adjusted_feed, custom_feed, year_feed, unbounded_feed,
        old_feed, group,
    ])
    db.flush()
    subscription = Subscription(
        owner_id=owner.id, feed_id=alignment_feed.id, group_id=group.id,
        display_title="Saved alignment", paused=True, next_refresh_at=now(),
    )
    selected_article = Article(
        feed_id=alignment_feed.id, canonical_url=canonical_url(selected_url),
        dedupe_key="selected-guid", title="Selected target", url=selected_url,
        published_at=tied_at, summary="selected", stage="published",
    )
    boundary_articles = [
        Article(
            feed_id=feed.id,
            canonical_url=canonical_url(manifest_sources[key]["targets"][0]),
            dedupe_key=key,
            title=key,
            url=manifest_sources[key]["targets"][0],
            published_at=tied_at,
            summary=key,
            stage="published",
        )
        for key, feed in [
            ("claude-articles", pre_adjusted_feed),
            ("research", custom_feed),
            ("engineering", year_feed),
            ("transformer-circuits", unbounded_feed),
        ]
    ]
    old_url = "https://alignment.anthropic.com/2026/hhh-robots/"
    old_article = Article(
        feed_id=old_feed.id, canonical_url=canonical_url(old_url),
        dedupe_key="old-guid", title="Old hhh-robots", url=old_url,
        published_at=tied_at, summary="old", stage="published",
    )
    db.add_all([subscription, selected_article, old_article, *boundary_articles])
    db.flush()
    db.add_all([
        ArticleFeed(article_id=selected_article.id, feed_id=alignment_feed.id),
        ArticleFeed(article_id=old_article.id, feed_id=old_feed.id),
        ArticleState(owner_id=owner.id, article_id=old_article.id, is_read=True, is_starred=True),
        *[
            ArticleFeed(article_id=article.id, feed_id=article.feed_id)
            for article in boundary_articles
        ],
    ])
    task = FeedTask(feed_id=alignment_feed.id, status="queued", available_at=now())
    db.add(task)
    db.commit()

    migration = importlib.import_module(
        "migrations.versions.cb6e28a47d51_anthropic_latest_cutoffs"
    )
    with Operations.context(MigrationContext.configure(db.connection())):
        migration.upgrade()
        migration.upgrade()
    db.commit()
    db.refresh(alignment_feed)
    db.refresh(pre_adjusted_feed)
    db.refresh(custom_feed)
    db.refresh(year_feed)
    db.refresh(unbounded_feed)
    assert alignment_feed.collect_since == tied_at + timedelta(microseconds=1)
    assert pre_adjusted_feed.collect_since == tied_at + timedelta(microseconds=1)
    assert custom_feed.collect_since == tied_at - timedelta(days=1)
    assert year_feed.collect_since == datetime.fromisoformat("2025-12-13T00:00:00+08:00")
    assert unbounded_feed.collect_since is None
    assert subscription.paused and subscription.display_title == "Saved alignment"

    claimed = claim_task()
    assert claimed is not None
    assert claimed[0] == task.id
    assert claimed[2] == alignment["url"]
    request_arguments = []

    def fake_fetch(url, etag, modified):
        request_arguments.append((url, etag, modified))
        items = (
            f"<item><guid>changed-old-guid</guid><title>Old refreshed</title><link>{old_url}</link>"
            "<pubDate>Sun, 15 Nov 2026 12:00:00 GMT</pubDate></item>"
            "<item><guid>future-guid</guid><title>Future target</title>"
            "<link>https://alignment.anthropic.com/2026/future</link>"
            "<pubDate>Mon, 16 Nov 2026 12:00:00 GMT</pubDate></item>"
        )
        return {
            "content": (
                f"<rss version='2.0'><channel><title>Alignment</title>{items}</channel></rss>"
            ).encode(),
            "url": url,
            "unchanged": False,
            "etag": '"new-etag"',
            "last_modified": "new-date",
        }

    execute_task(claimed, fetcher=fake_fetch)
    assert request_arguments == [(alignment["url"], None, None)]
    db.expire_all()
    assert db.scalar(select(FeedTask.status).where(FeedTask.id == task.id)) == "succeeded"
    assert db.scalar(select(Article.title).where(Article.id == old_article.id)) == "Old hhh-robots"
    assert db.scalar(select(Article.id).where(
        Article.url == "https://alignment.anthropic.com/2026/future"
    )) is not None
    assert db.scalar(select(ArticleFeed.id).where(
        ArticleFeed.article_id == old_article.id,
        ArticleFeed.feed_id == alignment_feed.id,
    )) is None
    state = db.scalar(select(ArticleState).where(ArticleState.article_id == old_article.id))
    assert state.is_read and state.is_starred


def test_import_keeps_both_url_subscriptions_and_worker_refreshes_legacy_row(
    db, tmp_path,
):
    owner = User(name="anthropic-both-feed-urls")
    db.add(owner)
    db.flush()
    news_feed = Feed(feed_url="https://example.com/news", title="News")
    news_group = Group(owner_id=owner.id, name="News")
    legacy_url = "https://rsshub.app/claude/blog?limit=100"
    official_url = "https://claude.com/resources/articles/rss.xml"
    target_url = "https://claude.com/resources/articles/giving-defenders-the-advantage-in-the-ai-transition"
    article_time = datetime.fromisoformat("2026-11-15T12:00:00+00:00")
    legacy_feed = Feed(
        feed_url=legacy_url, title="Legacy Claude",
        collect_since=article_time, etag='"old-etag"', last_modified="old-date",
    )
    official_feed = Feed(
        feed_url=official_url, title="Claude Articles", collect_since=article_time,
        etag='"official-etag"', last_modified="official-date",
    )
    legacy_group = Group(owner_id=owner.id, name="Legacy Claude group")
    official_group = Group(owner_id=owner.id, name="Official Claude group")
    db.add_all([
        news_feed, news_group, legacy_feed, official_feed, legacy_group, official_group,
    ])
    db.flush()
    news_subscription = Subscription(
        owner_id=owner.id, feed_id=news_feed.id, group_id=news_group.id,
        display_title="News", next_refresh_at=now(),
    )
    legacy_subscription = Subscription(
        owner_id=owner.id, feed_id=legacy_feed.id, group_id=legacy_group.id,
        display_title="My legacy Claude", paused=True, next_refresh_at=now(),
    )
    official_subscription = Subscription(
        owner_id=owner.id, feed_id=official_feed.id, group_id=official_group.id,
        display_title="My official Claude", next_refresh_at=now(),
    )
    news_article = Article(
        feed_id=news_feed.id, canonical_url=canonical_url("https://example.com/news/latest"),
        dedupe_key="news", title="News", url="https://example.com/news/latest", summary="",
        stage="published",
    )
    db.add_all([news_subscription, legacy_subscription, official_subscription, news_article])
    db.flush()
    db.add(ArticleFeed(article_id=news_article.id, feed_id=news_feed.id))
    task = FeedTask(feed_id=legacy_feed.id, status="queued", available_at=now())
    db.add(task)
    db.commit()

    migration = importlib.import_module(
        "migrations.versions.cb6e28a47d51_anthropic_latest_cutoffs"
    )
    with Operations.context(MigrationContext.configure(db.connection())):
        migration.upgrade()
    db.commit()
    db.refresh(legacy_feed)
    db.refresh(official_feed)
    assert legacy_feed.feed_url == legacy_url
    assert official_feed.feed_url == official_url
    assert legacy_feed.etag is None and legacy_feed.last_modified is None
    assert official_feed.etag == '"official-etag"'

    manifest = {
        "existing_news": {"target": news_article.url, "group": "News"},
        "sources": [{
            "key": "claude-articles",
            "url": official_url,
            "legacy_urls": [legacy_url],
            "title": "Claude Articles",
            "group": "Claude Articles",
            "targets": [target_url],
        }],
    }
    manifest_path = tmp_path / "anthropic-sources.json"
    manifest_path.write_text(json.dumps(manifest))

    def rss(url):
        items = (
            f"<item><guid>changed-guid</guid><title>Claude target</title><link>{target_url}</link>"
            "<pubDate>Sun, 15 Nov 2026 12:00:00 GMT</pubDate></item>"
            "<item><guid>future-guid</guid><title>Future Claude article</title>"
            "<link>https://claude.com/resources/articles/future</link>"
            "<pubDate>Mon, 16 Nov 2026 12:00:00 GMT</pubDate></item>"
        )
        return {
            "content": f"<rss version='2.0'><channel><title>Claude Articles</title>{items}</channel></rss>".encode(),
            "url": url,
        }

    import_sources(db, owner.id, apply=True, manifest_path=manifest_path, fetcher=rss)
    article = db.scalar(select(Article).where(Article.canonical_url == canonical_url(target_url)))
    article_id = article.id
    db.add(ArticleState(owner_id=owner.id, article_id=article_id, is_read=True, is_starred=True))
    db.commit()

    assert db.get(Feed, legacy_feed.id).feed_url == legacy_url
    assert db.get(Feed, legacy_feed.id).etag is None
    assert db.get(Feed, legacy_feed.id).last_modified is None
    claimed = claim_task()
    assert claimed is not None and claimed[0] == task.id
    assert claimed[2:] == (official_url, None, None)
    execute_task(claimed, fetcher=lambda url, etag, modified: {
        **rss(url), "unchanged": False, "etag": '"official-etag"',
        "last_modified": "official-date",
    })

    db.expire_all()
    assert db.scalar(select(Subscription.id).where(
        Subscription.owner_id == owner.id, Subscription.feed_id == legacy_feed.id,
    )) == legacy_subscription.id
    assert db.scalar(select(Subscription.id).where(
        Subscription.owner_id == owner.id, Subscription.feed_id == official_feed.id,
    )) == official_subscription.id
    assert legacy_subscription.paused
    assert legacy_subscription.group_id == legacy_group.id
    assert legacy_subscription.display_title == "My legacy Claude"
    assert db.scalar(select(Article.id).where(Article.canonical_url == canonical_url(target_url))) == article_id
    assert db.scalar(select(ArticleFeed.id).where(
        ArticleFeed.article_id == article_id, ArticleFeed.feed_id == legacy_feed.id,
    )) is not None
    state = db.scalar(select(ArticleState).where(ArticleState.article_id == article_id))
    assert state.is_read and state.is_starred
    assert db.scalar(select(Article).where(
        Article.url == "https://claude.com/resources/articles/future"
    )) is not None
