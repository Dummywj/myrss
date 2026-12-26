import json
import re
from io import BytesIO

import pytest
from sqlalchemy import select

from myrss import translation as tr
from myrss import translation_prompts as prompts
from myrss.ai_summary import ensure_ai_summary
from myrss.config import Settings
from myrss.github_digest import TrendingProject, generate_copy
from myrss.models import TranslationBudget
from myrss.translation import credentials as translation_credentials
from myrss.translation_dom import prepare


@pytest.fixture
def config(monkeypatch):
    monkeypatch.setenv("MYRSS_TRANSLATION_BACKEND", "openai")
    value = Settings(
        _env_file=None, translation_backend="openai",
        openai_base_url="https://provider.example/v1/", openai_api_key="configured-key",
        openai_model="example-model", openai_enable_thinking=False, translation_daily_usd=20,
    )
    monkeypatch.setattr(tr, "settings", lambda: value)
    return value


def test_openai_credentials(config, monkeypatch):
    monkeypatch.setenv("OPENAI_API_KEY", "openai-key")
    monkeypatch.setenv("DASHSCOPE_API_KEY", "dashscope-key")
    assert translation_credentials() == "configured-key"
    config.openai_api_key = None
    assert translation_credentials() == "openai-key"
    monkeypatch.setenv("OPENAI_API_KEY", "")
    assert translation_credentials() == "dashscope-key"
    monkeypatch.delenv("DASHSCOPE_API_KEY")
    assert translation_credentials() is None


@pytest.mark.parametrize(("env_value", "expected"), [("false", False), ("true", True), ("null", None)])
def test_openai_thinking_from_environment(monkeypatch, env_value, expected):
    monkeypatch.setenv("MYRSS_OPENAI_ENABLE_THINKING", env_value)
    assert Settings(_env_file=None).openai_enable_thinking is expected


def _reply(value, *, finish_reason="stop", usage=None, raw=False):
    return BytesIO(json.dumps({
        "choices": [{
            "finish_reason": finish_reason,
            "message": {"content": value if raw else json.dumps(value)},
        }],
        "usage": usage,
    }).encode())


@pytest.mark.parametrize(("task", "prompt", "context", "user_fragments", "result", "max_tokens", "thinking"), [
    ("_article_brief", prompts.PREPASS_SYSTEM_PROMPT,
     {"article_title": "Example <Title>", "feed_name": "Test Feed"},
     ("<title>Example &lt;Title&gt;</title>", "<source>Test Feed</source>", "<text>Example</text>"),
     {"register_and_tone": "资讯", "glossary": [{"source": "Test", "target": "测试", "note": "术语"}]},
     4096, False),
    ("_review_patch", prompts.REFLECT_SYSTEM_PROMPT,
     {"article_brief": "<article_brief>Brief</article_brief>", "source_blocks": [], "draft_blocks": []},
     ("<article_brief>Brief</article_brief>", "<source_blocks>\n[]", "<draft_blocks>\n[]"),
     {"patches": [{"index": 0, "revised_text": "修改", "reason": "术语"}]}, 8192, False),
    ("_title_batch", prompts.TITLE_PROMPT, {},
     ('{"titles": [{"index": 0, "title": "Example"}]}',),
     {"titles": [{"index": 0, "title_zh": "标题"}]}, 4096, True),
    ("_summary_batch", prompts.SUMMARY_PROMPT, {},
     ('{"summaries": [{"index": 0, "summary": "Example"}]}',),
     {"summaries": [{"index": 0, "summary_zh": "摘要"}]}, 4096, None),
    ("_ai_summary", prompts.AI_SUMMARY_PROMPT, {"article_title": "Example Title"},
     ('{"title": "Example Title", "text": "Example"}',),
     {"summary_html": "<p>中文总结</p>"}, 4096, False),
    ("_github_digest", prompts.HAIKU_PREAMBLE + prompts.GITHUB_DIGEST_PROMPT,
     {"source_text": '[{"repo": "a/b"}]', "_github_digest_retry_error": "bad row"},
     ('{"candidates": [{"repo": "a/b"}], "validation_error": "bad row"}',),
     {"hook": "榜单", "projects": [
         {"repo": "a/b", "headline": "标题", "blurb": "正文", "audience": "读者", "try_steps": ["说明"]},
     ]}, 8192, False),
    ("_body", prompts.BATCH_TRANSLATE_SYSTEM_PROMPT, {"previous_zh": "前文", "article_title": "Example"},
     ("<title>Example</title>", "<previous_zh>\n前文\n</previous_zh>", '"source_text": "Example"'),
     {"blocks": [{"index": 0, "translated_text": "正文"}]}, 8192, False),
])
def test_openai_payload_and_response(config, monkeypatch, task, prompt, context, user_fragments,
                                     result, max_tokens, thinking):
    config.openai_enable_thinking = thinking
    fence = chr(96) * 3
    counts = []

    def check_shape(shape, response):
        if isinstance(response, dict):
            assert shape.keys() == response.keys()
            for name, value in response.items():
                check_shape(shape[name], value)
        elif isinstance(response, list):
            assert len(shape) == 1
            check_shape(shape[0], response[0])
        else:
            assert shape == ("integer" if isinstance(response, int) else "string")

    def urlopen(request, timeout):
        assert request.full_url == "https://provider.example/v1/chat/completions"
        assert request.get_header("Authorization") == "Bearer test-key"
        assert request.get_header("Content-type") == "application/json"
        assert request.get_header("User-agent") == "myrss/0.1"
        payload = json.loads(request.data)
        assert payload["model"] == "example-model"
        assert payload["temperature"] == 0
        assert payload["response_format"] == {"type": "json_object"}
        assert payload["max_tokens"] == max_tokens
        if thinking is None:
            assert "enable_thinking" not in payload
        else:
            assert payload["enable_thinking"] is thinking
        system, user = payload["messages"]
        assert (system["role"], user["role"]) == ("system", "user")
        assert system["content"].startswith(prompt)
        instruction = system["content"][len(prompt):]
        assert "JSON object" in instruction
        shape, _ = json.JSONDecoder().raw_decode(instruction[instruction.index("{"):])
        check_shape(shape, result)
        for fragment in user_fragments:
            assert fragment in user["content"]
        return _reply(f" {fence}JSON\n{json.dumps(result)}\n{fence} ", raw=True, usage={
            "prompt_tokens": 21, "completion_tokens": 5,
            "prompt_tokens_details": {"cached_tokens": 13}, "prompt_cache_hit_tokens": 0,
        })

    monkeypatch.setattr(tr, "urlopen", urlopen)
    batch = [{"index": 0, "source_text": "Example", task: True, **context}]
    assert tr.request_batch_openai(batch, "test-key", counts.append) == result
    assert counts == [{
        "provider": "openai", "prompt_tokens": 21, "completion_tokens": 5, "prompt_cache_hit_tokens": 13,
    }]


@pytest.mark.parametrize(("cache_usage", "cached", "completion"), [
    ({"prompt_tokens_details": {"cached_tokens": 2000}}, 2000, 300),
    ({"provider": "openai", "prompt_cache_hit_tokens": 2000}, 2000, 13000),
    ({"prompt_tokens_details": {"cached_tokens": 4000}}, 0, 300),
])
def test_openai_budget_settles_cached_input(db, config, monkeypatch, cache_usage, cached, completion):
    config.openai_input_usd_per_million = 2
    config.openai_cache_hit_usd_per_million = 0.5
    config.openai_output_usd_per_million = 7
    batch = [{"index": 0, "source_text": "Example"}]
    payload = tr._openai_payload(batch, config)
    expected_reservation = (len(json.dumps(payload, ensure_ascii=False).encode()) * 2 + 8192 * 7) / 1_000_000
    assert tr.request_cost(batch) == pytest.approx(expected_reservation)

    def sender(batch, key, usage_callback):
        assert db.scalar(select(TranslationBudget)).reserved_usd == pytest.approx(expected_reservation)
        usage_callback({"prompt_tokens": 3000, "completion_tokens": completion, **cache_usage})
        return {}

    monkeypatch.setattr(tr, "request_batch_openai", sender)
    assert tr.budgeted_request(batch, "test-key") == {}
    db.expire_all()
    assert db.scalar(select(TranslationBudget)).reserved_usd == pytest.approx(
        ((3000 - cached) * 2 + cached * 0.5 + completion * 7) / 1_000_000,
    )


def _drafts(user_text):
    blocks = json.loads(user_text.split("<blocks>\n", 1)[1].split("\n</blocks>", 1)[0])
    return {"blocks": [
        {"index": row["index"], "translated_text": re.sub(
            r"(\[\[N\d+\]\]).*?(\[\[/N\d+\]\])", r"\g<1>初稿\g<2>", row["source_text"], flags=re.S,
        )}
        for row in blocks
    ]}


@pytest.mark.parametrize("sender", [None, tr.budgeted_request, tr.limited_request])
def test_openai_document_uses_three_stage_harness(config, monkeypatch, sender):
    config.translation_prepass_enabled = True
    config.translation_prepass_min_chars = 1200
    config.translation_reflect_mode = "always"
    config.translation_batch_chars = 4000
    _, rows, _ = prepare("<p>" + "Example English sentence. " * 90 + "</p>" +
                         "<p>" + "Another English sentence. " * 90 + "</p>")
    seen = []

    def urlopen(request, timeout):
        system, user = [m["content"] for m in json.loads(request.data)["messages"]]
        if system.startswith(prompts.PREPASS_SYSTEM_PROMPT):
            seen.append("brief")
            assert "<source>Test Feed</source>" in user
            return _reply({"register_and_tone": "技术报道", "glossary": []})
        assert "技术报道" in user
        if system.startswith(prompts.REFLECT_SYSTEM_PROMPT):
            seen.append("review")
            assert '"translated_text": "[[N0]]初稿[[/N0]]"' in user
            return _reply({"patches": [{"index": 0, "revised_text": "[[N0]]复核稿[[/N0]]"}]})
        assert system.startswith(prompts.BATCH_TRANSLATE_SYSTEM_PROMPT)
        drafts = _drafts(user)
        assert len(drafts["blocks"]) == 1
        index = drafts["blocks"][0]["index"]
        seen.append(index)
        assert ("<previous_zh>\n初稿\n</previous_zh>" in user) == (index == 1)
        return _reply(drafts)

    monkeypatch.setattr(tr, "urlopen", urlopen)
    result = tr.translate_document(rows, "test-key", "Example Title", sender, feed_name="Test Feed")
    assert seen == ["brief", 0, 1, "review"]
    assert [row["translated_text"] for row in result] == ["复核稿", "初稿"]


@pytest.mark.parametrize("failure", ["malformed", "incomplete", "missing_content"])
def test_openai_retries_split_batches_and_bills_failed_attempts(db, config, monkeypatch, failure):
    config.translation_prepass_enabled = False
    config.translation_reflect_mode = "off"
    config.openai_input_usd_per_million = 2
    config.openai_cache_hit_usd_per_million = 1
    config.openai_output_usd_per_million = 4
    _, rows, _ = prepare("<p>First English sentence.</p><p>Second English sentence.</p>")
    calls, pauses = [], []
    usage = {"prompt_tokens": 1500, "completion_tokens": 100, "prompt_cache_hit_tokens": 500}

    def urlopen(request, timeout):
        drafts = _drafts(json.loads(request.data)["messages"][1]["content"])
        indices = [row["index"] for row in drafts["blocks"]]
        calls.append(indices)
        if len(indices) == 2:
            if failure == "malformed":
                return _reply("invalid JSON", raw=True, usage=usage)
            if failure == "missing_content":
                return _reply(None, raw=True, usage=usage)
            return _reply(drafts, finish_reason="length", usage=usage)
        return _reply(drafts, usage=usage)

    monkeypatch.setattr(tr, "urlopen", urlopen)
    monkeypatch.setattr(tr.time, "sleep", pauses.append)
    result = tr.translate_document(rows, "test-key", "Example Title")
    assert [row["translated_text"] for row in result] == ["初稿", "初稿"]
    assert calls == [[0, 1], [0, 1], [0, 1], [0], [1]]
    assert pauses == [1, 2]
    actual = (1000 * 2 + 500 + 100 * 4) / 1_000_000
    assert db.scalar(select(TranslationBudget)).reserved_usd == pytest.approx(len(calls) * actual)


def test_ai_summary_uses_openai(config, monkeypatch, translated_article, db):
    monkeypatch.setattr(tr, "credentials", lambda: "test-key")
    summary = {"summary_html": "<p>本文介绍了技术文章的主要观点。</p>"}

    def urlopen(request, timeout):
        assert request.get_header("Authorization") == "Bearer test-key"
        assert json.loads(request.data)["messages"][0]["content"].startswith(prompts.AI_SUMMARY_PROMPT)
        return _reply(summary)

    monkeypatch.setattr(tr, "urlopen", urlopen)
    assert ensure_ai_summary(translated_article.id, force=True) == "done"
    db.refresh(translated_article)
    assert translated_article.ai_summary_html == summary["summary_html"]
    assert db.scalar(select(TranslationBudget)) is not None


@pytest.mark.parametrize("dry_run", [True, False])
def test_github_digest_uses_openai(config, monkeypatch, db, dry_run):
    monkeypatch.setattr(tr, "credentials", lambda: "test-key")
    result = {"hook": "榜单播报", "projects": [{
        "repo": "a/b", "headline": "一款开发工具", "blurb": "这个项目为开发团队提供实用工具。" * 6,
        "audience": "开发者", "try_steps": [],
    }]}

    def urlopen(request, timeout):
        assert request.get_header("Authorization") == "Bearer test-key"
        assert json.loads(request.data)["messages"][0]["content"].startswith(
            prompts.HAIKU_PREAMBLE + prompts.GITHUB_DIGEST_PROMPT,
        )
        return _reply(result)

    monkeypatch.setattr(tr, "urlopen", urlopen)
    assert generate_copy([TrendingProject("a/b", "b", "https://github.com/a/b")], dry_run=dry_run) == result
    assert (db.scalar(select(TranslationBudget)) is None) == dry_run
