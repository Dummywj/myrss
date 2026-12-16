import json
import math
import struct
import threading
import time
from datetime import timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from types import SimpleNamespace

import pytest
from sqlalchemy import delete, select

from myrss.cli import main
from myrss.config import settings
from myrss.models import (
    Article,
    ArticleFeed,
    ArticleSearchChunk,
    ArticleState,
    Feed,
    Group,
    Subscription,
    User,
    now,
)
from myrss.search import LexicalQuery, body_chunks, prepare_chunks, tokenize
from myrss.search_embeddings import QueryVectors, chunk_vectors, query_vectors, request_embeddings
from myrss.search_index import SearchIndexer, backfill, status

SEARCH = "/api/v1/articles/search"


@pytest.fixture(autouse=True)
def isolate_search(monkeypatch):
    monkeypatch.setenv("MYRSS_EMBEDDING_BASE_URL", "")
    monkeypatch.setenv("MYRSS_EMBEDDING_API_KEY", "")
    monkeypatch.setenv("MYRSS_EMBEDDING_MODEL", "qwen3-embedding:0.6b")
    monkeypatch.setenv("MYRSS_EMBEDDING_DIMENSIONS", "512")
    settings.cache_clear()
    query_vectors.entries.clear()
    chunk_vectors.version = None
    chunk_vectors.entries.clear()


@pytest.fixture
def articles_for(db, auth):
    owner = db.scalar(select(User).where(User.name == "test"))
    feed = Feed(feed_url="https://example.test/owned")
    db.add(feed)
    db.flush()
    sub = Subscription(owner_id=owner.id, feed_id=feed.id, display_title="Owned",
                       next_refresh_at=now())
    db.add(sub)

    def create(title, **fields):
        article = Article(**{
            "title": title, "summary": "", "dedupe_key": title, "feed_id": feed.id,
            "stage": "published", "published_at": now(), **fields,
        })
        db.add(article)
        db.flush()
        return article

    return SimpleNamespace(owner=owner, feed=feed, sub=sub, create=create)


@pytest.fixture
def embedding_endpoint(monkeypatch):
    calls = []

    def embed(text):
        if "Unrelated" in text:
            return [0, 3, 10]
        if "Coastal tides" in text:
            return [4, 3, 10]
        return [3, 0, 10]

    provider = SimpleNamespace(calls=calls, status=200, delay=0, embed=embed)

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            calls.append((self.path, self.headers.get("Authorization"), payload))
            if provider.delay:
                time.sleep(provider.delay)
            self.send_response(provider.status)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if provider.status == 200:
                response = {"data": [
                    {"index": i, "embedding": provider.embed(text)}
                    for i, text in reversed(list(enumerate(payload["input"])))
                ]}
                try:
                    self.wfile.write(json.dumps(response).encode())
                except BrokenPipeError:
                    pass

        def log_message(self, *_):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    worker = threading.Thread(target=server.serve_forever, kwargs={"poll_interval": 0.01})
    worker.start()
    provider.base_url = f"http://127.0.0.1:{server.server_port}"
    monkeypatch.setenv("MYRSS_EMBEDDING_BASE_URL", provider.base_url)
    monkeypatch.setenv("MYRSS_EMBEDDING_DIMENSIONS", "2")
    monkeypatch.setenv("MYRSS_EMBEDDING_QUERY_TIMEOUT", "0.1")
    monkeypatch.setenv("MYRSS_EMBEDDING_INDEX_TIMEOUT", "1")
    settings.cache_clear()
    try:
        yield provider
    finally:
        server.shutdown()
        server.server_close()
        worker.join()


def ids(result):
    return [item["article"]["id"] for item in result["items"]]


def search(client, auth, q, **params):
    response = client.get(SEARCH, params={"q": q, **params}, headers=auth)
    assert response.status_code == 200, response.text
    return response.json()


def test_prepare_bilingual_chunks_and_fingerprints():
    intro = ("前言包含架构设计和 <em>HBM4</em>。 " * 22).strip()
    middle = ("下一段介绍 18A-P 与互连标准。 " * 25).strip()
    article = Article(
        title="HBM4 &amp; Jalapeño", title_zh="高带宽显存",
        summary="<b>English</b> summary", summary_zh="中文摘要",
        ai_summary_html="<p>AI <strong>总结</strong></p><script>hidden summary</script>",
        content_html_zh=f"<p>{intro}</p><p>{middle}</p><p>正文结尾</p><style>hidden</style>",
        content_html="<p>Original-only text</p>", content_text="Fallback",
    )
    chunks = prepare_chunks(article)
    assert chunks == prepare_chunks(article)
    assert chunks[0].kind == "summary"
    assert chunks[0].content == (
        "高带宽显存\n\nHBM4 & Jalapeño\n\nAI 总结\n\n中文摘要\n\nEnglish summary"
    )
    assert "HBM4" in chunks[1].content
    assert "18A-P" in chunks[-1].content and "正文结尾" in chunks[-1].content
    assert all(450 <= len(chunk.content) <= 650 for chunk in chunks[1:-1])
    assert all(chunk.kind == "body" for chunk in chunks[1:])
    assert "hidden" not in "".join(chunk.content for chunk in chunks)
    assert "Original-only" not in "".join(chunk.content for chunk in chunks)
    assert len(chunks[0].fingerprint) == 64
    article.ai_summary_html = "<p>  AI <b>总结</b>  </p>"
    assert chunks[0].fingerprint == prepare_chunks(article)[0].fingerprint
    article.content_html_zh = "<script>ignored</script>"
    assert prepare_chunks(article)[1].content == "Original-only text"
    article.content_html = None
    assert prepare_chunks(article)[1].content == "Fallback"
    first, second = body_chunks(["甲" * 470, "乙" * 400])
    assert first == "甲" * 470
    assert second.startswith("甲" * 78 + "\n\n")


def test_prepare_chunks_caps_large_raw_summary():
    article = Article(
        title_zh="中文标题", title="English title", summary="原始摘要" * 12500,
        summary_zh="中文摘要", ai_summary_html="<p>AI 摘要</p>",
    )

    summary = prepare_chunks(article)[0].content

    assert len(summary) <= 1500
    assert "中文标题" in summary
    assert "English title" in summary
    assert "AI 摘要" in summary


def test_terms_and_snippet_offsets():
    assert tokenize("Jalapeño HBM4/18A-P 半导体") == {
        "jalapeno", "hbm4/18a-p", "半导体", "半导", "导体",
    }
    query = LexicalQuery("Jalapeno 18A-P 半导体")
    snippet, highlights = query.snippet("Jalapeño 激光半导体采用 18A-P")
    assert snippet == "Jalapeño 激光半导体采用 18A-P"
    assert highlights == ["Jalapeño", "半导体", "18A-P"]
    assert not LexicalQuery("HBM4").matches("HBM4X")[0]
    assert LexicalQuery("HBM4").matches("HBM4/18A-P")[0]


def test_published_fallback_and_plain_snippets(client, db, auth, articles_for):
    article = articles_for.create(
        "HBM4 and Jalapeño", title_zh="芯片制造",
        summary="<i>Semiconductor sector</i>", summary_zh="高带宽显存",
        ai_summary_html="<p>人工智能</p><script>Invisible</script>",
        content_text=f"{'intro ' * 45}<b>18A-P</b> interconnect {'details ' * 40}",
        content_html_zh="<p>这段译文有光互连。</p>",
    )
    db.commit()
    for query, source in (
        ("Jalapeno", "title"), ("芯片制造", "title"), ("semiconductor", "summary"),
        ("显存", "summary"), ("人工智能", "summary"), ("18A-P", "body"),
    ):
        response = search(client, auth, f" {query} ")
        assert set(response) == {"query", "mode", "total", "has_more", "items"}
        assert response["query"] == query and response["mode"] == "lexical"
        assert ids(response) == [article.id]
        hit = response["items"][0]
        assert hit["match_source"] == source
        assert set(hit) == {"article", "snippet", "highlights", "match_source", "score"}
        assert isinstance(hit["score"], float)
        assert hit["highlights"] and all(term in hit["snippet"] for term in hit["highlights"])
        assert "<" not in hit["snippet"]
        if source == "body":
            assert 90 <= len(hit["snippet"]) <= 150 and hit["snippet"][0] == "…"
    assert search(client, auth, "Invisible")["total"] == 0
    listing = client.get("/api/v1/articles", headers=auth).json()
    assert search(client, auth, "HBM4")["items"][0]["article"] == listing["items"][0]
    backfill(lexical_only=True)
    assert search(client, auth, "光互连")["items"][0]["match_source"] == "body"


@pytest.mark.parametrize("params", [
    {}, {"q": ""}, {"q": " \u3000 "}, {"q": "x" * 201}, {"q": "x", "limit": 0},
    {"q": "x", "limit": 51}, {"q": "x", "offset": -1}, {"q": "x", "sort": "bad"},
    {"q": "x", "is_read": "bad"},
])
def test_validation(client, auth, params):
    assert client.get(SEARCH, params=params, headers=auth).status_code == 422


def test_auth_filters_latest_relevance_and_pagination(client, db, auth, articles_for):
    assert client.get(SEARCH, params={"q": "Orchid"}).status_code == 401
    root = Group(owner_id=articles_for.owner.id, name="root")
    other_user = User(name="other")
    hidden_feed = Feed(feed_url="https://example.test/hidden")
    outside_feed = Feed(feed_url="https://example.test/outside")
    db.add_all([root, other_user, hidden_feed, outside_feed])
    db.flush()
    child = Group(owner_id=articles_for.owner.id, name="child", parent_id=root.id)
    foreign_group = Group(owner_id=other_user.id, name="foreign")
    db.add_all([child, foreign_group])
    db.flush()
    articles_for.sub.group_id = child.id
    outside_sub = Subscription(
        owner_id=articles_for.owner.id, feed_id=outside_feed.id, display_title="Outside",
        next_refresh_at=now(),
    )
    foreign_sub = Subscription(
        owner_id=other_user.id, feed_id=hidden_feed.id, display_title="Foreign",
        next_refresh_at=now(),
    )
    db.add_all([outside_sub, foreign_sub])
    first = articles_for.create("Orchid branch", published_at=now() - timedelta(days=2))
    second = articles_for.create(
        "New summary", summary="Orchid branch", feed_id=hidden_feed.id,
        published_at=now(),
    )
    db.add(ArticleFeed(article_id=second.id, feed_id=articles_for.feed.id))
    outside = articles_for.create(
        "Outside", summary="Orchid branch", feed_id=outside_feed.id, published_at=None,
    )
    starred = articles_for.create(
        "Saved", summary="Orchid branch", feed_id=hidden_feed.id,
        published_at=now() - timedelta(days=1),
    )
    hidden = articles_for.create("Orchid branch hidden", feed_id=hidden_feed.id)
    unpublished = articles_for.create("Orchid branch draft", stage="processed")
    for article, owner, read, star in (
        (first, articles_for.owner, True, True), (starred, articles_for.owner, False, True),
        (hidden, other_user, False, True), (unpublished, articles_for.owner, True, True),
    ):
        db.add(ArticleState(article_id=article.id, owner_id=owner.id, is_read=read, is_starred=star))
    db.commit()

    query = "Orchid branch"
    assert search(client, auth, f"{' ' * 12}{'x' * 200} ")["query"] == "x" * 200
    default = search(client, auth, query)
    assert ids(default) == [first.id, second.id, starred.id, outside.id]
    assert default["total"] == 4 and not default["has_more"]
    assert default["items"][2]["article"]["subscription_id"] is None
    page = search(client, auth, query, sort="latest", limit=2)
    assert ids(page) == [second.id, starred.id] and page["has_more"] and page["total"] == 4
    page = search(client, auth, query, sort="latest", limit=2, offset=2)
    assert ids(page) == [first.id, outside.id] and not page["has_more"]
    assert search(client, auth, query, offset=30)["items"] == []
    assert ids(search(client, auth, query, group_id=root.id)) == [first.id, second.id]
    assert ids(search(client, auth, query, subscription_id=outside_sub.id)) == [outside.id]
    assert ids(search(client, auth, query, group_id=root.id, is_read=False)) == [second.id]
    assert ids(search(client, auth, query, is_read=True)) == [first.id]
    assert ids(search(client, auth, query, is_starred=True)) == [first.id, starred.id]
    assert ids(search(client, auth, query, is_starred=False)) == [second.id, outside.id]
    assert ids(search(client, auth, query, group_id=root.id, is_starred=True)) == [first.id]
    for params, code in (
        ({"group_id": foreign_group.id}, 404), ({"subscription_id": foreign_sub.id}, 404),
        ({"group_id": root.id, "subscription_id": outside_sub.id}, 422),
    ):
        response = client.get(SEARCH, params={"q": query, **params}, headers=auth)
        assert response.status_code == code


def test_hybrid_semantic_only_rrf_and_cache(client, db, auth, articles_for, embedding_endpoint):
    lexical = articles_for.create("Orchid Unrelated")
    both = articles_for.create("Garden", summary="Orchid")
    semantic = articles_for.create("Coastal tides", summary="An article about the seashore.")
    db.commit()
    assert backfill() == {"scanned": 3, "updated": 3, "embedded": 3, "skipped": 0, "failed": 0}
    payload = db.scalar(select(ArticleSearchChunk.embedding)
                        .where(ArticleSearchChunk.article_id == semantic.id))
    vector = struct.unpack("<2f", payload)
    assert vector == pytest.approx((0.8, 0.6)) and math.hypot(*vector) == pytest.approx(1.0)
    assert all(path == "/v1/embeddings" and key is None
               for path, key, _ in embedding_endpoint.calls)
    response = search(client, auth, "Orchid")
    assert response["mode"] == "hybrid"
    assert ids(response) == [both.id, lexical.id, semantic.id]
    assert [hit["score"] for hit in response["items"]] == pytest.approx(
        [1 / 61 + 1 / 62, 1 / 61, 1 / 62]
    )
    last = response["items"][-1]
    assert last["highlights"] == [] and last["match_source"] == "summary"
    assert last["snippet"] == "Coastal tides An article about the seashore."
    call_count = len(embedding_endpoint.calls)
    assert search(client, auth, "Orchid") == response
    assert len(embedding_endpoint.calls) == call_count
    assert db.get(Article, semantic.id).stage == "published"


@pytest.mark.parametrize("failure", ["timeout", "server", "invalid"])
def test_provider_failure_falls_back_to_lexical(
    client, db, auth, articles_for, embedding_endpoint, caplog, failure,
):
    article = articles_for.create("Orchid")
    db.commit()
    assert backfill()["embedded"] == 1
    if failure == "timeout":
        embedding_endpoint.delay = 0.3
    elif failure == "server":
        embedding_endpoint.status = 503
    else:
        embedding_endpoint.embed = lambda _: [1]
    response = search(client, auth, "Orchid")
    assert ids(response) == [article.id] and response["mode"] == "lexical"
    assert "search_query_embedding_failed" in caplog.text


def test_no_eligible_vectors_skip_provider(client, db, auth, articles_for, embedding_endpoint):
    feed = Feed(feed_url="https://example.test/unsubscribed")
    db.add(feed)
    db.flush()
    articles_for.create("Hidden Orchid", feed_id=feed.id)
    db.commit()
    assert backfill()["embedded"] == 1
    call_count = len(embedding_endpoint.calls)
    result = search(client, auth, "Orchid")
    assert result["total"] == 0 and result["mode"] == "lexical"
    assert len(embedding_endpoint.calls) == call_count


def test_model_change_removals_and_stale_vectors(
    client, db, auth, articles_for, embedding_endpoint, monkeypatch,
):
    article = articles_for.create("Coastal tides", content_html="<p>Ocean currents</p>")
    db.commit()
    backfill()
    assert ids(search(client, auth, "Orchid")) == [article.id]
    assert len(chunk_vectors.entries) == 2
    article.title = "Unrelated"
    article.content_html = None
    article.content_text = "New body text"
    db.commit()
    assert search(client, auth, "Orchid")["total"] == 0
    assert search(client, auth, "New body")["mode"] == "lexical"
    assert backfill()["embedded"] == 2
    assert search(client, auth, "Orchid")["mode"] == "hybrid"
    article.content_text = None
    db.commit()
    assert backfill()["embedded"] == 0
    result = search(client, auth, "Orchid")
    assert result["mode"] == "hybrid" and result["total"] == 0
    assert len(chunk_vectors.entries) == 1
    monkeypatch.setenv("MYRSS_EMBEDDING_MODEL", "text-embedding-v4")
    settings.cache_clear()
    assert search(client, auth, "Orchid")["mode"] == "lexical"
    assert backfill()["embedded"] == 1
    assert search(client, auth, "Orchid")["mode"] == "hybrid"
    db.execute(delete(Article).where(Article.id == article.id))
    db.commit()
    assert not list(db.scalars(select(ArticleSearchChunk)))


def test_vector_cache_refreshes_older_update(client, db, auth, articles_for, embedding_endpoint):
    older = articles_for.create("Unrelated")
    newer = articles_for.create("Coastal tides")
    db.commit()
    backfill()
    first = db.scalar(select(ArticleSearchChunk).where(ArticleSearchChunk.article_id == older.id))
    second = db.scalar(select(ArticleSearchChunk).where(ArticleSearchChunk.article_id == newer.id))
    first.updated_at = now() - timedelta(hours=2)
    second.updated_at = now()
    db.commit()
    assert ids(search(client, auth, "Orchid")) == [newer.id]
    first.updated_at += timedelta(hours=1)
    first.embedding = struct.pack("<2f", 1.0, 0.0)
    db.commit()
    assert ids(search(client, auth, "Orchid")) == [older.id, newer.id]


def test_partial_index_retry_and_force(db, articles_for, embedding_endpoint, monkeypatch):
    article = articles_for.create("Orchid", content_html="<p>Growth and flowering</p>")
    db.commit()
    assert backfill(lexical_only=True)["updated"] == 1
    assert not embedding_endpoint.calls
    monkeypatch.setattr("myrss.search_index.EMBEDDING_BATCH_SIZE", 1)
    embedding_endpoint.embed = lambda text: [3, 0] if "Orchid" in text else [0]
    assert backfill() == {"scanned": 1, "updated": 1, "embedded": 1, "skipped": 0, "failed": 1}
    assert status(db)["pending_articles"] == 1
    embedding_endpoint.embed = lambda _: [3, 0]
    assert backfill()["embedded"] == 1
    assert backfill()["scanned"] == 0
    assert backfill(force=True, lexical_only=True)["skipped"] == 1
    assert backfill(force=True)["embedded"] == 2
    assert status(db)["pending_articles"] == 0
    assert status(db)["compatible_embeddings"] == 2
    db.refresh(article)
    assert article.stage == "published" and article.search_chunks_current


def test_indexer_discards_embeddings_if_article_changes(db, articles_for, monkeypatch):
    article = articles_for.create("Original")
    db.commit()
    monkeypatch.setenv("MYRSS_EMBEDDING_BASE_URL", "http://unused.test")
    monkeypatch.setenv("MYRSS_EMBEDDING_DIMENSIONS", "2")
    settings.cache_clear()

    def change_article(config, inputs, *, timeout):
        assert inputs == ["Original"] and timeout == config.embedding_index_timeout
        article.title = "Replacement"
        db.commit()
        return [(1.0, 0.0)]

    monkeypatch.setattr("myrss.search_index.request_embeddings", change_article)
    assert backfill()["skipped"] == 1
    assert db.scalar(select(ArticleSearchChunk.id)) is None
    assert backfill(lexical_only=True)["updated"] == 1
    only_chunk = db.scalar(select(ArticleSearchChunk))
    assert only_chunk.content == "Replacement" and only_chunk.embedding is None
    assert db.get(Article, article.id).stage == "published"


def test_background_lane_and_retry(db, articles_for, embedding_endpoint, monkeypatch):
    article = articles_for.create("Orchid")
    draft = articles_for.create("Draft", stage="processed")
    db.commit()
    embedding_endpoint.status = 503
    indexer = SearchIndexer()
    clock = SimpleNamespace(value=100.0)
    monkeypatch.setattr("myrss.search_index.time", SimpleNamespace(monotonic=lambda: clock.value))
    try:
        indexer.tick()
        first = indexer.future
        assert first.result(timeout=5)["failed"] == 1
        indexer.tick()
        assert indexer.future is None
        assert indexer.next_run == 160.0
        assert len(embedding_endpoint.calls) == 1
        assert db.scalar(select(ArticleSearchChunk.article_id)) == article.id
        embedding_endpoint.status = 200
        clock.value = indexer.next_run
        indexer.tick()
        assert indexer.future.result(timeout=5)["embedded"] == 1
        assert not db.scalar(select(ArticleSearchChunk.id).where(
            ArticleSearchChunk.article_id == draft.id,
        ))
    finally:
        indexer.shutdown()


def test_bailian_style_base_auth_and_query_cache(embedding_endpoint, monkeypatch):
    monkeypatch.setenv("MYRSS_EMBEDDING_BASE_URL", embedding_endpoint.base_url + "/compatible-mode/v1/")
    monkeypatch.setenv("MYRSS_EMBEDDING_API_KEY", "synthetic-test-key")
    settings.cache_clear()
    config = settings()
    assert request_embeddings(config, ["Coastal tides", "Unrelated"], timeout=1) == [
        (0.8, 0.6), (0.0, 1.0),
    ]
    path, key, payload = embedding_endpoint.calls[-1]
    assert path == "/compatible-mode/v1/embeddings"
    assert key == "Bearer synthetic-test-key"
    assert payload["encoding_format"] == "float"
    cache = QueryVectors()
    clock = SimpleNamespace(value=0.0)
    monkeypatch.setattr("myrss.search_embeddings.time",
                        SimpleNamespace(monotonic=lambda: clock.value))
    monkeypatch.setattr("myrss.search_embeddings.QUERY_CACHE_SIZE", 2)
    cache.get(config, "one")
    cache.get(config, "two")
    cache.get(config, "one")
    cache.get(config, "three")
    assert len(embedding_endpoint.calls) == 4
    assert [key[-1] for key in cache.entries] == ["one", "three"]
    clock.value = 300
    cache.get(config, "one")
    assert len(embedding_endpoint.calls) == 5


def test_cli_status_backfill_query(db, articles_for, capsys, monkeypatch):
    article = articles_for.create("Orchid")
    db.commit()
    for args, field, expected in (
        (["status"], "pending_articles", 1),
        (["backfill", "--limit", "1", "--lexical-only"], "updated", 1),
        (["backfill", "--lexical-only"], "scanned", 0),
        (["query", " Orchid ", "--limit", "1"], "total", 1),
    ):
        monkeypatch.setattr("sys.argv", ["myrss", "search", *args])
        main()
        output = json.loads(capsys.readouterr().out)
        assert output[field] == expected
    assert output["items"][0]["article_id"] == article.id and output["query"] == "Orchid"
