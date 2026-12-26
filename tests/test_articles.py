from datetime import timedelta

import pytest
from sqlalchemy import event, select

from myrss.db import engine
from myrss.models import Article, ArticleFeed, ArticleState, Feed, Group, Subscription, User, now
from myrss.service import cursor_encode


@pytest.fixture
def chronological_articles(db, auth):
    owner_id = db.scalar(select(User.id))
    feed = Feed(feed_url="https://example.com/chronological")
    db.add(feed)
    db.flush()
    stamp = now()
    db.add(
        Subscription(
            owner_id=owner_id, feed_id=feed.id, display_title="Feed", next_refresh_at=stamp
        )
    )
    for article_id, published_at in (
        ("a", stamp - timedelta(days=1)),
        ("b", stamp - timedelta(days=1)),
        ("c", None),
        ("d", stamp),
        ("e", None),
    ):
        db.add(
            Article(
                id=article_id,
                feed_id=feed.id,
                dedupe_key=article_id,
                title=article_id,
                summary="Summary",
                published_at=published_at,
            )
        )
    db.flush()
    for article_id in ("b", "d", "e"):
        db.add(ArticleState(owner_id=owner_id, article_id=article_id, is_read=True))
    db.commit()


def test_article_detail_appends_ai_summary(client, auth, translated_article):
    response = client.get(f"/api/v1/articles/{translated_article.id}", headers=auth)
    assert response.status_code == 200
    payload = response.json()
    assert payload["generation_model"] is None
    assert payload["content_html_zh"] == (
        f'{translated_article.content_html_zh}<section data-ai-summary="1">'
        f"<h2>AI 总结</h2>{translated_article.ai_summary_html}</section>"
    )


def test_articles_sort_by_publication_time(client, auth, chronological_articles):
    response = client.get("/api/v1/articles", headers=auth)
    assert response.status_code == 200
    items = response.json()["items"]
    assert [(item["id"], item["is_read"]) for item in items] == [
        ("d", True),
        ("a", False),
        ("b", True),
        ("c", False),
        ("e", True),
    ]

    unread = client.get("/api/v1/articles", headers=auth, params={"is_read": False})
    assert unread.status_code == 200
    assert [item["id"] for item in unread.json()["items"]] == ["a", "c"]


def test_article_subscription_selection_includes_primary_and_secondary_feeds(
    client, auth, db, translated_article
):
    owner_id = db.scalar(select(User.id))
    primary = db.scalar(select(Subscription))
    primary.id = "sub-z"
    group = Group(id="group", owner_id=owner_id, name="Secondary feeds")
    secondary_feed = Feed(feed_url="https://example.com/secondary")
    unrelated_feed = Feed(feed_url="https://example.com/unrelated")
    db.add_all([group, secondary_feed, unrelated_feed])
    db.flush()
    db.add_all(
        [
            ArticleFeed(article_id=translated_article.id, feed_id=secondary_feed.id),
            Subscription(
                id="sub-a", owner_id=owner_id, feed_id=secondary_feed.id, group_id=group.id,
                display_title="Secondary", next_refresh_at=now(),
            ),
            Subscription(
                id="sub-0", owner_id=owner_id, feed_id=unrelated_feed.id, group_id=group.id,
                display_title="Unrelated", next_refresh_at=now(),
            ),
        ]
    )
    db.commit()

    url = "/api/v1/articles"
    for params, subscription in (
        ({}, "sub-a"),
        ({"group_id": group.id}, "sub-a"),
        ({"subscription_id": primary.id}, primary.id),
    ):
        response = client.get(url, headers=auth, params=params)
        assert response.status_code == 200
        assert [(item["id"], item["subscription_id"]) for item in response.json()["items"]] == [
            (translated_article.id, subscription)
        ]
    detail = client.get(f"{url}/{translated_article.id}", headers=auth)
    assert detail.status_code == 200
    assert detail.json()["subscription_id"] == "sub-a"


def test_marking_page_tail_as_read_preserves_cursor(client, auth, chronological_articles):
    first = client.get("/api/v1/articles", headers=auth, params={"limit": 2}).json()
    tail = first["items"][-1]
    assert tail["id"] == "a" and tail["is_read"] is False
    response = client.patch("/api/v1/articles/a/state", headers=auth, json={"is_read": True})
    assert response.status_code == 200
    assert response.json()["is_read"] is True

    pages = [first]
    for _ in range(2):
        cursor = pages[-1]["next_cursor"]
        assert cursor
        response = client.get(
            "/api/v1/articles", headers=auth, params={"limit": 2, "cursor": cursor}
        )
        assert response.status_code == 200
        pages.append(response.json())

    assert [item["id"] for page in pages for item in page["items"]] == ["d", "a", "b", "c", "e"]
    assert pages[-1]["next_cursor"] is None


def test_previous_article_cursor_version_is_rejected(client, auth, db):
    stamp = now().isoformat()
    cursor = cursor_encode(
        [db.scalar(select(User.id)), "articles", None, None, None, None],
        {"v": 2, "state": None, "upper": stamp, "published": stamp, "read": False, "id": "a"},
    )
    response = client.get("/api/v1/articles", headers=auth, params={"cursor": cursor})
    assert response.status_code == 400
    assert response.json()["code"] == "invalid_cursor"


@pytest.mark.parametrize(
    "summary,is_stub,body",
    [
        ("<p>Regular summary.</p>", False, "正文🙂" * 12000),
        ('<p><a href="https://example.com">Read more</a></p>', True, "正文🙂" * 12000),
        ("<p>Article URL: https://example.com</p>", True, None),
    ],
)
def test_articles_select_only_list_fields_and_stub_excerpts(
    client, auth, db, translated_article, summary, is_stub, body
):
    translated_article.content_source = "web"
    translated_article.content_extent = "full"
    translated_article.content_text = body
    translated_article.summary = summary
    db.commit()
    statements = []

    def record(conn, cursor, statement, params, context, executemany):
        if statement.startswith("SELECT") and "FROM articles" in statement:
            statements.append(statement)

    event.listen(engine(), "before_cursor_execute", record)
    try:
        response = client.get("/api/v1/articles", headers=auth)
    finally:
        event.remove(engine(), "before_cursor_execute", record)

    assert response.status_code == 200
    (item,) = response.json()["items"]
    assert item["summary"] == ((body or "")[:2000] if is_stub else summary)
    assert len(statements) == (2 if is_stub else 1)
    assert "articles.content_text" not in statements[0]
    for statement in statements:
        for field in ("content_html", "content_html_zh", "translation", "ai_summary_html"):
            assert f"articles.{field}" not in statement
    if is_stub:
        assert "substr(articles.content_text," in statements[1]
