import json
import sys
from datetime import timedelta

from sqlalchemy import func, select
from test_collection import subscribe

from myrss.article_dedupe import add_article, dedupe
from myrss.article_identity import canonical_url
from myrss.models import Article, ArticleFeed, ArticleImage, ArticleState, Feed, Subscription, now
from myrss.worker import store_entries


def test_article_dedupe_cli_outputs_report(monkeypatch, capsys):
    from myrss import cli

    calls = {}

    def fake_dedupe(*, dry_run, limit):
        calls.update(dry_run=dry_run, limit=limit)
        return {"scanned": 2, "merged": 1}

    monkeypatch.setattr("myrss.article_dedupe.dedupe", fake_dedupe)
    monkeypatch.setattr(sys, "argv", ["myrss", "article-dedupe", "--limit", "7"])

    cli.main()

    assert calls == {"dry_run": True, "limit": 7}
    assert json.loads(capsys.readouterr().out) == {"scanned": 2, "merged": 1}


def entry(url, key="one"):
    return {
        "dedupe_key": key,
        "title": "How Anthropic teams use Claude Code",
        "url": url,
        "summary": "summary",
        "content_html": "<p>body</p>",
        "content_text": "body",
        "content_source": "web",
        "content_extent": "full",
    }


def test_canonical_url_only_removes_tracking_and_trailing_slash():
    assert canonical_url("HTTPS://Example.com/story/?utm_source=x&chapter=1#top") == (
        "https://example.com/story?chapter=1"
    )
    assert canonical_url("https://example.com/story?chapter=1&utm_medium=email") == (
        "https://example.com/story?chapter=1"
    )


def test_same_url_across_feeds_is_one_article_and_visible_once(client, auth, db):
    first = subscribe(client, auth)
    second = subscribe(client, auth, url="https://example.com/second.xml")
    for feed_id in (first["feed_id"], second["feed_id"]):
        db.get(Feed, feed_id).collect_since = None
    url = "https://example.com/anthropic/?utm_source=feed"
    assert store_entries(db, first["feed_id"], [entry(url)]) == 1
    assert store_entries(db, second["feed_id"], [entry(url, key="different-guid")]) == 0
    db.commit()
    assert db.scalar(select(func.count()).select_from(Article)) == 1
    assert db.scalar(select(func.count()).select_from(ArticleFeed)) == 2
    listed = client.get("/api/v1/articles", headers=auth).json()
    assert len(listed["items"]) == 1


def test_article_list_filters_deduplicate_group_bindings(client, auth, db):
    group = client.post("/api/v1/groups", headers=auth, json={"name": "Shared"}).json()
    first = client.post(
        "/api/v1/subscriptions",
        headers=auth,
        json={"feed_url": "https://example.com/group-one.xml", "group_id": group["id"]},
    ).json()
    second = client.post(
        "/api/v1/subscriptions",
        headers=auth,
        json={"feed_url": "https://example.com/group-two.xml", "group_id": group["id"]},
    ).json()
    for feed_id in (first["feed_id"], second["feed_id"]):
        db.get(Feed, feed_id).collect_since = None
    url = "https://example.com/shared-story"
    assert store_entries(db, first["feed_id"], [entry(url)]) == 1
    assert store_entries(db, second["feed_id"], [entry(url, key="second-guid")]) == 0
    db.commit()

    grouped = client.get(
        "/api/v1/articles", headers=auth, params={"group_id": group["id"]}
    ).json()["items"]
    assert len(grouped) == 1
    assert grouped[0]["subscription_id"] in {first["id"], second["id"]}
    for subscription in (first, second):
        filtered = client.get(
            "/api/v1/articles",
            headers=auth,
            params={"subscription_id": subscription["id"]},
        ).json()["items"]
        assert len(filtered) == 1 and filtered[0]["id"] == grouped[0]["id"]


def test_article_list_filters_exclude_other_groups_and_subscriptions(client, auth, db):
    subs = []
    for name in ("alpha", "beta"):
        group = client.post("/api/v1/groups", headers=auth, json={"name": name}).json()
        sub = client.post(
            "/api/v1/subscriptions",
            headers=auth,
            json={"feed_url": f"https://example.com/{name}.xml", "group_id": group["id"]},
        ).json()
        db.get(Feed, sub["feed_id"]).collect_since = None
        assert store_entries(db, sub["feed_id"], [entry(f"https://example.com/{name}", name)]) == 1
        subs.append((group, sub))
    db.commit()

    def listed(**params):
        return client.get("/api/v1/articles", headers=auth, params=params).json()["items"]

    everything = listed()
    assert {item["subscription_id"] for item in everything} == {sub["id"] for _, sub in subs}
    for group, sub in subs:
        for items in (listed(group_id=group["id"]), listed(subscription_id=sub["id"])):
            assert [item["feed_id"] for item in items] == [sub["feed_id"]]
            assert items[0]["subscription_id"] == sub["id"]


def test_dedupe_merges_state_images_and_feed_bindings(db, client, auth):
    first = subscribe(client, auth)
    second = subscribe(client, auth, url="https://example.com/second.xml")
    stamp = now() - timedelta(days=2)
    winner = Article(**entry("https://example.com/article", "a"), feed_id=first["feed_id"])
    winner.first_seen_at = stamp
    loser = Article(**entry("https://example.com/article?utm_source=other", "b"), feed_id=second["feed_id"])
    loser.first_seen_at = stamp + timedelta(seconds=1)
    db.add_all([winner, loser])
    db.flush()
    owner_id = db.scalar(select(Subscription.owner_id).where(Subscription.id == first["id"]))
    db.add_all([
        ArticleFeed(article_id=winner.id, feed_id=winner.feed_id),
        ArticleFeed(article_id=loser.id, feed_id=loser.feed_id),
        ArticleState(owner_id=owner_id, article_id=winner.id, is_read=True, is_starred=True),
    ])
    db.add(ArticleImage(article_id=loser.id, source_url="https://img.test/a.jpg"))
    db.commit()
    report = dedupe(dry_run=False)
    assert report["merged"] == 1
    assert db.scalar(select(func.count()).select_from(Article)) == 1
    assert db.scalar(select(ArticleState.is_starred))
    assert db.scalar(select(func.count()).select_from(ArticleImage)) == 1
    assert db.scalar(select(func.count()).select_from(ArticleFeed)) == 2


def test_article_import_is_idempotent_and_starts_pipeline(client, auth, db, tmp_path):
    sub = subscribe(client, auth)
    body = tmp_path / "article.html"
    body.write_text("<p>Original article body.</p>", encoding="utf-8")
    kwargs = {
        "subscription_id": sub["id"],
        "url": "https://www.anthropic.com/news/claude-code",
        "title": "How Anthropic teams use Claude Code",
        "body_html": body.read_text(encoding="utf-8"),
        "summary": "",
    }
    first = add_article(**kwargs)
    second = add_article(**kwargs)
    assert first["created"] is True and second["created"] is False
    article = db.get(Article, first["article_id"])
    assert article.url == kwargs["url"]
    assert article.content_text == "Original article body."
    assert article.stage == "discovered" and article.content_extent == "full"
