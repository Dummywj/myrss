import json
from datetime import timedelta

import pytest
from sqlalchemy import event, select

from myrss.auth import digest
from myrss.db import engine
from myrss.markdown_export import to_markdown
from myrss.models import ApiToken, Article, ArticleState, Group, Subscription, User, now


def rpc(client, auth, method, **params):
    response = client.post(
        "/mcp",
        headers=auth,
        json={
            "jsonrpc": "2.0",
            "id": 0,
            "method": method,
            "params": params,
        },
    )
    assert response.status_code == 200
    assert response.headers["content-type"] == "application/json"
    payload = response.json()
    assert payload["id"] == 0 and payload["jsonrpc"] == "2.0"
    return payload


def call(client, auth, name, **arguments):
    result = rpc(client, auth, "tools/call", name=name, arguments=arguments)["result"]
    assert not result["isError"], result
    assert json.loads(result["content"][0]["text"]) == result["structuredContent"]
    return result["structuredContent"]


def test_auth(client, auth, db):
    for headers in ({}, {"Authorization": "Bearer invalid"}):
        response = client.post("/mcp", headers=headers, json={})
        assert response.status_code == 401
        assert response.headers["www-authenticate"] == "Bearer"
    db.scalar(select(ApiToken)).revoked_at = now()
    db.commit()
    assert client.post("/mcp", headers=auth, json={}).status_code == 401
    assert client.delete("/mcp", headers=auth).status_code == 401


def test_transport(client, auth, monkeypatch):
    from myrss.config import settings

    assert client.get("/mcp", headers=auth).status_code == 405
    assert client.get("/mcp", headers=auth).headers["allow"] == "POST, DELETE"
    response = client.delete("/mcp", headers=auth)
    assert response.status_code == 204 and not response.content
    for name in ("initialized", "cancelled"):
        response = client.post(
            "/mcp", headers=auth, json={"jsonrpc": "2.0", "method": "notifications/" + name}
        )
        assert response.status_code == 202 and not response.content
    for version in ("2024-11-05", "2025-03-26", "2025-06-18", "future"):
        result = rpc(client, auth, "initialize", protocolVersion=version)["result"]
        assert result["protocolVersion"] == ("2025-06-18" if version == "future" else version)
        assert "tools" in result["capabilities"]
    for accept in ("text/event-stream", "application/json, text/event-stream"):
        assert rpc(client, {**auth, "Accept": accept}, "ping")["result"] == {}
    for name in ("resources", "prompts"):
        assert rpc(client, auth, name + "/list")["result"] == {name: []}
    assert client.get("/mcp", headers={**auth, "Origin": "https://evil.invalid"}).status_code == 403
    assert (
        client.post(
            "/mcp", headers={**auth, "MCP-Protocol-Version": "unknown"}, json={}
        ).status_code
        == 400
    )
    monkeypatch.setattr(settings(), "request_limit", 1)
    assert client.post("/mcp", headers=auth, json={}).status_code == 429


def test_rpc_errors(client, auth, monkeypatch):
    for data, code in (("[", -32700), ("[]", -32600), ("{}", -32600)):
        response = client.post(
            "/mcp", headers={**auth, "Content-Type": "application/json"}, content=data
        )
        assert response.json()["error"]["code"] == code
    assert rpc(client, auth, "write")["error"]["code"] == -32601
    for name, args in (
        ("write", {}),
        ("get_article", {}),
        ("mark_articles_read", {"article_ids": []}),
        ("mark_articles_read", {"article_ids": [" "]}),
        ("mark_articles_read", {"article_ids": ["id"] * 51}),
        ("mark_articles_read", {"article_ids": ["id"], "is_read": "false"}),
        ("mark_articles_read", {"article_ids": ["id"], "is_starred": False}),
        ("search_articles", {"query": " "}),
        ("list_articles", {"limit": 51}),
        ("list_articles", {"since": "yesterday"}),
        ("list_articles", {"is_read": "false"}),
        ("list_groups", {"owner_id": "other"}),
    ):
        assert rpc(client, auth, "tools/call", name=name, arguments=args)["error"]["code"] == -32602

    def fail(*args):
        raise RuntimeError("sensitive")

    monkeypatch.setattr("myrss.mcp_tools.groups", fail)
    error = rpc(client, auth, "tools/call", name="list_groups")["error"]
    assert error["code"] == -32603 and "sensitive" not in str(error)


def test_tools(client, auth):
    tools = rpc(client, auth, "tools/list")["result"]["tools"]
    assert {t["name"] for t in tools} == {
        "list_groups",
        "list_subscriptions",
        "list_articles",
        "search_articles",
        "get_article",
        "mark_articles_read",
    }
    for tool in tools:
        assert tool["annotations"] == dict(
            readOnlyHint=tool["name"] != "mark_articles_read",
            destructiveHint=False,
            idempotentHint=True,
            openWorldHint=False,
        )
        schema = tool["inputSchema"]
        assert schema["type"] == "object" and schema["additionalProperties"] is False
        assert set(schema.get("required", [])) <= schema["properties"].keys()


@pytest.fixture
def library(db, translated_article, monkeypatch):
    monkeypatch.setenv("MYRSS_EMBEDDING_BASE_URL", "")
    sub = db.scalar(select(Subscription))
    group = Group(owner_id=sub.owner_id, name="News")
    other = User(name="second")
    db.add_all([group, other])
    db.flush()
    sub.group_id = group.id
    translated_article.title = "Example recent"
    translated_article.published_at = now() - timedelta(days=1)
    old = Article(
        feed_id=sub.feed_id,
        title="Example old",
        summary="",
        dedupe_key="old",
        published_at=now() - timedelta(days=14),
        content_text="A" * 51000,
    )
    hidden = Article(
        feed_id=sub.feed_id,
        title="Example hidden",
        summary="",
        dedupe_key="hidden",
        stage="discovered",
    )
    db.add_all([old, hidden, ApiToken(owner_id=other.id, name="second", digest=digest("second"))])
    db.flush()
    db.add(ArticleState(owner_id=sub.owner_id, article_id=old.id, is_read=True, is_starred=True))
    db.commit()
    return group, sub, translated_article, old, hidden


def test_catalog(client, auth, library):
    group, sub, *_ = library
    assert call(client, auth, "list_groups")["items"] == [
        dict(
            id=group.id,
            name="News",
            managed=False,
            parent_id=None,
            subscription_count=1,
            unread_count=1,
        )
    ]
    for filters in (
        {"group_name": "NEWS"},
        {"group_id": group.id},
        {"paused": False},
        {"only_with_unread": True},
    ):
        items = call(client, auth, "list_subscriptions", **filters)["items"]
        assert len(items) == 1 and items[0]["id"] == sub.id and items[0]["unread_count"] == 1
    assert not call(client, auth, "list_subscriptions", paused=True)["items"]


def test_mark_articles_read(client, auth, library):
    _, _, recent, old, _ = library

    def check_unread(*ids):
        for name in ("list_groups", "list_subscriptions"):
            assert call(client, auth, name)["items"][0]["unread_count"] == len(ids)
        page = call(client, auth, "list_articles", is_read=False)
        assert [item["id"] for item in page["items"]] == list(ids)

    check_unread(recent.id)
    result = call(client, auth, "mark_articles_read", article_ids=[recent.id])
    assert result["updated_count"] == 1 and result["is_read"] is True
    (item,) = result["items"]
    assert item["article_id"] == recent.id and item["updated_at"]
    assert item["is_read"] is True and item["is_starred"] is False
    check_unread()

    for read in (False, False, True, True):
        result = call(
            client,
            auth,
            "mark_articles_read",
            article_ids=[old.id, recent.id, old.id],
            is_read=read,
        )
        assert result["updated_count"] == 2 and result["is_read"] is read
        items = result["items"]
        assert [item["article_id"] for item in items] == [old.id, recent.id]
        assert [item["is_starred"] for item in items] == [True, False]
        assert all(item["is_read"] is read and item["updated_at"] for item in items)
        check_unread(*([] if read else [recent.id, old.id]))


def test_mark_articles_read_atomicity(client, auth, db, library):
    _, _, recent, old, hidden = library
    other = db.scalar(select(User).where(User.name == "second"))
    db.add(ArticleState(owner_id=other.id, article_id=recent.id, is_starred=True))
    db.commit()
    second = {"Authorization": "Bearer second"}
    for headers, invalid in ((auth, "missing"), (auth, hidden.id), (second, old.id)):
        result = rpc(
            client,
            headers,
            "tools/call",
            name="mark_articles_read",
            arguments={"article_ids": [recent.id, invalid]},
        )["result"]
        assert result["isError"] and result["structuredContent"]["error"] == "not_found"
        assert not call(client, headers, "get_article", article_id=recent.id)["is_read"]

    call(client, second, "mark_articles_read", article_ids=[recent.id])
    assert call(client, second, "get_article", article_id=recent.id)["is_read"]
    assert not call(client, auth, "get_article", article_id=recent.id)["is_read"]


def test_articles(client, auth, library):
    group, sub, recent, old, _ = library
    for filters in (
        {"group_name": "news"},
        {"group_id": group.id},
        {"feed_name": "FEED"},
        {"subscription_id": sub.id},
        {"group_id": group.id, "subscription_id": sub.id},
    ):
        page = call(client, auth, "list_articles", **filters)
        assert page["total_returned"] == 2
        assert page["items"][0]["group_name"] == "News"
        assert "content_html" not in page["items"][0]
    for filters in (
        {"days": 7},
        {"since": (now() - timedelta(days=4)).isoformat()},
        {"is_read": False},
        {"is_starred": False},
    ):
        assert [a["id"] for a in call(client, auth, "list_articles", **filters)["items"]] == [
            recent.id
        ]
    first = call(client, auth, "list_articles", limit=1)
    second = call(client, auth, "list_articles", cursor=first["next_cursor"])
    assert second["next_cursor"] is None and second["items"][0]["id"] == old.id
    assert second["items"][0]["is_read"] and second["items"][0]["is_starred"]


def test_search_and_isolation(client, auth, library):
    group, sub, recent, old, hidden = library
    hits = call(
        client,
        auth,
        "search_articles",
        query="Example",
        feed_name="Feed",
        group_name="news",
        is_starred=True,
    )
    assert hits["search_mode"] == "lexical"
    assert [a["id"] for a in hits["items"]] == [old.id]
    assert hits["items"][0]["score"] > 0 and hits["items"][0]["snippet"]
    other = {"Authorization": "Bearer second"}
    for name in ("list_groups", "list_subscriptions", "list_articles", "search_articles"):
        args = {"query": "Example"} if name == "search_articles" else {}
        assert call(client, other, name, **args)["items"] == []
    for headers, ident in ((other, recent.id), (auth, hidden.id), (auth, "missing")):
        result = rpc(
            client, headers, "tools/call", name="get_article", arguments={"article_id": ident}
        )
        assert result["result"]["isError"]
    for args in ({"subscription_id": sub.id}, {"group_id": group.id}):
        assert rpc(client, other, "tools/call", name="list_articles", arguments=args)["result"][
            "isError"
        ]


def test_shared_feed_does_not_share_state_or_source_names(client, db, library):
    _, sub, _, old, _ = library
    other = db.scalar(select(User).where(User.name == "second"))
    db.add(
        Subscription(
            owner_id=other.id,
            feed_id=sub.feed_id,
            display_title="Other",
            next_refresh_at=now(),
            paused=True,
        )
    )
    db.commit()
    headers = {"Authorization": "Bearer second"}
    item = call(client, headers, "get_article", article_id=old.id)
    assert item["subscription_title"] == "Other" and item["group_name"] is None
    assert not item["is_read"] and not item["is_starred"]
    subs = call(client, headers, "list_subscriptions", paused=True, only_with_unread=True)
    assert subs["items"][0]["unread_count"] == 2
    assert call(client, headers, "search_articles", query="Example", is_starred=True)["items"] == []


def test_detail_markdown_and_stale_translation(client, auth, db, library):
    article = library[2]
    article.content_html = "<h2>Updated</h2><blockquote><p>Quote</p></blockquote>"
    db.commit()
    item = call(client, auth, "get_article", article_id=article.id)
    assert item["content_markdown"] == "## Updated\n\n> Quote"
    assert not item["has_translation"]


def test_detail(client, auth, library):
    _, _, recent, old, _ = library

    def read(article=recent, **args):
        return call(client, auth, "get_article", article_id=article.id, **args)

    zh = read()
    assert zh["language_returned"] == "zh" and zh["content_markdown"] == "中文正文"
    assert zh["ai_summary_markdown"] == "中文总结。"
    assert read(language="original")["content_markdown"] == "Original"
    assert (
        read(language="both")["content_markdown"]
        == "## 中文\n\n中文正文\n\n## Original\n\nOriginal"
    )
    assert read(include_ai_summary=False)["ai_summary_markdown"] is None
    first = read(old, max_chars=2)
    assert first["language_returned"] == "original" and not first["has_translation"]
    assert first["truncated"] and first["next_offset"] == 1000 and first["total_chars"] == 51000
    last = read(old, offset=first["next_offset"], max_chars=90000)
    assert last["content_markdown"] == "A" * 50000 and last["next_offset"] is None


def test_read_only(client, auth, library):
    writes = []

    def record(conn, cursor, statement, *args):
        if not statement.lstrip().upper().startswith("SELECT"):
            writes.append(statement.split()[:3])

    event.listen(engine(), "before_cursor_execute", record)
    try:
        for name, args in (
            ("list_groups", {}),
            ("list_subscriptions", {}),
            ("list_articles", {}),
            ("search_articles", {"query": "Example"}),
            ("get_article", {"article_id": library[2].id}),
        ):
            call(client, auth, name, **args)
    finally:
        event.remove(engine(), "before_cursor_execute", record)
    assert writes == [["INSERT", "INTO", "rate_limits"]] * 5


def test_markdown():
    markup = """<h1>Title</h1><p><strong>Bold</strong> <em>italic</em> <code>x</code></p>
    <ul><li>One<ol><li>Two</li></ol></li></ul><blockquote><p>Quote</p></blockquote>
    <pre><code>a &lt; b\n  c</code></pre><hr><a href="/a">Link</a>
    <table><tr><th>A</th></tr><tr><td>B|C</td></tr></table>
    <img alt="pic" src="/x"><style>ignore</style><script>ignore</script>"""
    md = to_markdown(markup)
    for expected in (
        "# Title",
        "**Bold** *italic* `x`",
        "- One\n  1. Two",
        "> Quote",
        "```\na < b\n  c\n```",
        "---",
        "[Link](/a)",
        "| A |\n| --- |\n| B\\|C |",
        "![pic](/x)",
    ):
        assert expected in md
    assert "ignore" not in md
    assert to_markdown("<p>broken") == "broken"
    assert to_markdown(None, "fallback") == "fallback"
    assert to_markdown("<p></p>", "fallback") == "fallback"
