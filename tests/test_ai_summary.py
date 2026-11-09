import pytest

from myrss.ai_summary import validate_summary


def test_summary_typography():
    assert validate_summary({"summary_html": "<p>这是一篇介绍AI的简短文章,有两个要点。</p>"}, "x" * 200)


@pytest.mark.parametrize("value", [
    {"summary_html": "<script>这是一篇恶意文章</script>"},
    {"summary_html": '<p onclick="bad()">这是一篇恶意文章。</p>'},
    {"summary_html": "<p>抱歉，我无法提供总结。</p>"},
    {"summary_html": "<p>English without Chinese.</p>"},
    {"summary_html": "<p>短</p>"},
    {"other": "无效"},
])
def test_summary_rejects(value):
    with pytest.raises(ValueError):
        validate_summary(value, "x" * 500)


def test_summary_generation_retries_and_preserves_body(db, monkeypatch):
    from myrss.ai_summary import ensure_ai_summary
    from myrss.models import Article, Feed
    feed = Feed(feed_url="https://example.com/rss")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key="one", title="The article", summary="test",
                      content_html="<p>The original article.</p>", content_html_zh="<p>原文译文。</p>",
                      content_text="The original article.")
    db.add(article)
    db.commit()
    calls = []
    def request(*args, **kwargs):
        calls.append(1)
        return {"summary_html": "<p>抱歉，我无法提供总结。</p>" if len(calls) == 1 else "<p>本文介绍了原始文章的主要观点。</p>"}
    monkeypatch.setattr("myrss.ai_summary.budgeted_request", request)
    monkeypatch.setattr("myrss.ai_summary.time.sleep", lambda _: None)
    assert ensure_ai_summary(article.id) == "done"
    db.refresh(article)
    assert article.content_html_zh == "<p>原文译文。</p>"
    assert article.ai_summary_html == "<p>本文介绍了原始文章的主要观点。</p>"
    assert len(calls) == 2
    assert ensure_ai_summary(article.id) == "done"
    assert len(calls) == 2


def test_publish_requires_ai_summary(db):
    from myrss.models import Article
    from myrss.pipeline import publish_violations
    from myrss.translation_dom import fingerprint
    body = "<p>This is the original article about building new tools for the people who read the news.</p>"
    article = Article(title="中文标题", title_zh="中文标题", summary="中文摘要", summary_zh="中文摘要",
                      content_html=body, content_html_zh="<p>中文译文。</p>", content_source="feed",
                      content_extent="full", translation={"status": "done", "fingerprint": fingerprint(body)})
    assert "ai_summary_missing" in publish_violations(article, False)
    article.ai_summary_html = "<p>文章讨论了新闻阅读工具。</p>"
    assert "ai_summary_missing" not in publish_violations(article, False)


def test_ai_summary_haiku_cli_contract(monkeypatch):
    import json
    from types import SimpleNamespace

    from myrss.translation import request_batch_haiku
    calls = []
    def run(args, **kwargs):
        calls.append((args, kwargs))
        return SimpleNamespace(returncode=0, stdout=json.dumps({
            "result": '{"summary_html":"<p>这是一篇简短的中文总结。</p>"}', "total_cost_usd": 0.01}))
    monkeypatch.setattr("myrss.translation.subprocess.run", run)
    result = request_batch_haiku([{"_ai_summary": True, "source_text": "Original article",
                                    "article_title": "Title"}], "cli")
    assert "summary_html" in result
    args, kwargs = calls[0]
    assert args[args.index("--tools") + 1] == ""
    assert "Summarize" in args[args.index("--system-prompt") + 1]
    assert json.loads(kwargs["input"])["text"] == "Original article"
