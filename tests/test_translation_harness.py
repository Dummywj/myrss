import io
import json
from contextlib import contextmanager
from pathlib import Path
from urllib.error import HTTPError, URLError

import pytest
from lxml import html
from sqlalchemy import select

from myrss import translation as tr
from myrss import translation_prompts as prompts
from myrss.config import Settings
from myrss.models import TranslationBudget
from myrss.translation import credentials as translation_credentials
from myrss.translation_dom import MARKER, prepare, render


@pytest.fixture
def config(monkeypatch):
    monkeypatch.delenv("MYRSS_TRANSLATION_THINKING_EFFORT", raising=False)
    value = Settings(_env_file=None, translation_backend="haiku", haiku_transport="api",
                     claude_model="haiku", anthropic_model=None)
    monkeypatch.setattr(tr, "settings", lambda: value)
    return value


@pytest.fixture
def empty_credentials(config, monkeypatch, tmp_path):
    for name in ("ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_BASE_URL"):
        monkeypatch.delenv(name, raising=False)
    config.anthropic_api_key = None
    config.anthropic_base_url = None
    config.claude_settings = None
    config.chat_claude_settings = None
    expanduser = Path.expanduser

    def expand(path):
        if path == Path("~/.claude/settings.json"):
            return tmp_path / ".claude" / "settings.json"
        return expanduser(path)

    read_text = Path.read_text

    def read(path, *args, **kwargs):
        if path == Path("/etc/claude-code/managed-settings.json"):
            path = tmp_path / "managed.json"
        if not path.is_relative_to(tmp_path):
            raise FileNotFoundError
        return read_text(path, *args, **kwargs)

    monkeypatch.setattr(Path, "expanduser", expand)
    monkeypatch.setattr(Path, "read_text", read)


def test_credentials_fill_independent_gaps_in_priority_order(config, empty_credentials, monkeypatch, tmp_path):
    private = tmp_path / "explicit.json"
    private.write_text(json.dumps({"env": {"ANTHROPIC_AUTH_TOKEN": "explicit-token"}}))
    config.claude_settings = str(private)
    chat = tmp_path / "chat.json"
    chat.write_text(json.dumps({"env": {"ANTHROPIC_BASE_URL": "https://chat.example"}}))
    config.chat_claude_settings = str(chat)
    (tmp_path / "managed.json").write_text(json.dumps({
        "env": {"ANTHROPIC_API_KEY": "managed-key", "ANTHROPIC_BASE_URL": "https://managed.example"},
    }))
    home = tmp_path / ".claude" / "settings.json"
    home.parent.mkdir()
    home.write_text(json.dumps({"env": {"ANTHROPIC_AUTH_TOKEN": "home-token"}}))

    assert tr.anthropic_credentials() == ("explicit-token", "https://chat.example")
    monkeypatch.setenv("ANTHROPIC_API_KEY", "env-key")
    monkeypatch.setenv("ANTHROPIC_AUTH_TOKEN", "env-token")
    monkeypatch.setenv("ANTHROPIC_BASE_URL", "https://env.example")
    assert tr.anthropic_credentials() == ("env-key", "https://env.example")
    explicit = Settings(_env_file=None, anthropic_api_key="configured-key",
                        anthropic_base_url="https://configured.example")
    config.anthropic_api_key, config.anthropic_base_url = explicit.anthropic_api_key, explicit.anthropic_base_url
    assert tr.anthropic_credentials() == ("configured-key", "https://configured.example")
    config.anthropic_api_key = config.anthropic_base_url = None
    monkeypatch.delenv("ANTHROPIC_API_KEY")
    monkeypatch.delenv("ANTHROPIC_BASE_URL")
    assert tr.anthropic_credentials() == ("env-token", "https://chat.example")
    monkeypatch.delenv("ANTHROPIC_AUTH_TOKEN")
    private.write_text("invalid JSON")
    chat.write_text('{"env": []}')
    assert tr.anthropic_credentials() == ("managed-key", "https://managed.example")
    (tmp_path / "managed.json").unlink()
    assert tr.anthropic_credentials() == ("home-token", "https://api.anthropic.com")
    home.unlink()
    assert tr.anthropic_credentials() == (None, "https://api.anthropic.com")


def test_missing_key_skips_haiku_api(config, empty_credentials, monkeypatch):
    monkeypatch.setattr(
        tr, "urlopen", lambda *a, **k: pytest.fail("uncredentialed request reached transport"),
    )
    with pytest.raises(ValueError, match="credentials are unavailable"):
        tr.request_batch_haiku([{"index": 0, "source_text": "Hello"}], "claude-cli")


def test_haiku_credentials_gate(config, empty_credentials, monkeypatch):
    assert translation_credentials() is None
    monkeypatch.setenv("ANTHROPIC_API_KEY", "env-key")
    assert translation_credentials() == "env-key"
    config.haiku_transport = "cli"
    assert translation_credentials() == "claude-cli"


@pytest.mark.parametrize(("alias", "expected"), [
    ("haiku", "claude-haiku-5-5"), ("sonnet", "claude-sonnet-5-5"), ("opus", "claude-opus-5-5"),
    ("claude-haiku-4-5-20251001", "claude-haiku-4-5-20251001"),
])
def test_model_aliases(config, alias, expected):
    config.claude_model = alias
    assert tr.resolve_anthropic_model() == expected
    config.anthropic_model = "gateway/model"
    assert tr.resolve_anthropic_model() == "gateway/model"


@pytest.mark.parametrize(("task", "schema", "max_tokens", "effort", "result"), [
    ("_article_brief", prompts.PREPASS_TOOL_SCHEMA, 4096, "low",
     {"register_and_tone": "科技", "glossary": []}),
    ("_body", prompts.BATCH_TRANSLATE_TOOL_SCHEMA, 12000, None,
     {"blocks": [{"index": 1, "translated_text": "[[N1]]中文[[/N1]]"}]}),
    ("_review_patch", prompts.REFLECT_TOOL_SCHEMA, 8192, "low", {"patches": []}),
    ("_title_batch", prompts.TITLE_TOOL_SCHEMA, 4096, None, {"titles": [{"index": 1, "title_zh": "标题"}]}),
    ("_summary_batch", prompts.SUMMARY_TOOL_SCHEMA, 4096, None,
     {"summaries": [{"index": 1, "summary_zh": "摘要"}]}),
    ("_ai_summary", prompts.AI_SUMMARY_TOOL_SCHEMA, 4096, "low", {"summary_html": "<p>总结</p>"}),
    ("_github_digest", prompts.GITHUB_DIGEST_TOOL_SCHEMA, 8192, "low", {"hook": "榜单", "projects": []}),
])
def test_anthropic_tasks(config, monkeypatch, task, schema, max_tokens, effort, result):
    config.translation_thinking_effort = "low"
    config.translation_batch_thinking_effort = "none"
    monkeypatch.setattr(tr, "anthropic_credentials", lambda: ("test-key", "https://gateway.example/"))
    source_rows = [{"index": 1, "source_text": "[[N1]]English[[/N1]]"}]
    draft_rows = [{"index": 1, "translated_text": "[[N1]]草稿[[/N1]]"}]
    brief = "<article_brief>科技</article_brief>"
    row = {
        "index": 1, "article_title": "Headline", "feed_name": "Source",
        "source_text": "[]" if task == "_github_digest" else source_rows[0]["source_text"],
        "source_blocks": source_rows, "draft_blocks": draft_rows, "article_brief": brief,
        "previous_zh": "上一批", "_github_digest_retry_error": "Invalid project",
    }
    if task != "_body":
        row[task] = True
    calls = []
    usage = {"input_tokens": 100, "cache_creation_input_tokens": 30, "cache_read_input_tokens": 5, "output_tokens": 25}

    def respond(request, timeout):
        calls.append(json.loads(request.data))
        assert request.full_url == "https://gateway.example/v1/messages"
        assert request.get_method() == "POST"
        assert request.get_header("X-api-key") == "test-key"
        assert request.get_header("Anthropic-version") == "2023-06-01"
        assert request.get_header("Content-type") == "application/json"
        assert request.get_header("User-agent") == "myrss/0.1"
        assert timeout == 120
        return io.BytesIO(json.dumps({
            "stop_reason": "tool_use",
            "content": [
                {"type": "text", "text": "Ignore"},
                {"type": "tool_use", "name": "other", "input": {}},
                {"type": "tool_use", "name": schema["name"], "input": result},
                {"type": "tool_use", "name": schema["name"], "input": {}},
            ],
            "usage": usage,
        }).encode())

    monkeypatch.setattr(tr, "urlopen", respond)
    counts = []
    assert tr.request_batch_haiku([row], "claude-cli", counts.append) == result
    assert counts == [{**usage, "provider": "anthropic"}]
    payload, = calls
    assert payload["model"] == "claude-haiku-5-5"
    assert payload["tools"] == [schema]
    assert payload["tools"][0]["description"].strip()
    assert payload["tool_choice"] == {"type": "tool", "name": schema["name"]}
    assert payload["max_tokens"] == max_tokens
    assert payload["system"][0]["cache_control"] == {"type": "ephemeral"}
    if effort:
        assert payload["thinking"] == {"type": "adaptive"}
        assert payload["output_config"] == {"effort": effort}
    else:
        assert "thinking" not in payload and "output_config" not in payload
    parts = payload["messages"][0]["content"]
    if task == "_body":
        assert parts[0] == {"type": "text", "text": brief, "cache_control": {"type": "ephemeral"}}
        assert parts[1] == {"type": "text", "text": (
            f"<previous_zh>\n上一批\n</previous_zh>\n<blocks>\n{json.dumps(source_rows)}\n</blocks>"
        )}
    elif task == "_review_patch":
        assert parts == [
            {"type": "text", "text": brief, "cache_control": {"type": "ephemeral"}},
            {"type": "text", "text": (
                f"<source_blocks>\n{json.dumps(source_rows)}\n</source_blocks>\n\n"
                f"<draft_blocks>\n{json.dumps(draft_rows, ensure_ascii=False)}\n</draft_blocks>"
            )},
        ]
    else:
        assert len(parts) == 1 and "cache_control" not in parts[0]
        content = parts[0]["text"]
        if task == "_article_brief":
            assert "<title>Headline</title>\n<source>Source</source>" in content
        elif task == "_github_digest":
            assert json.loads(content) == {"candidates": [], "validation_error": "Invalid project"}


def test_translation_context_includes_previous_source_and_translation(config):
    text = tr._anthropic_user_content("_body", [{
        "index": 0, "source_text": "[[N0]]The second result.[[/N0]]",
        "previous_context": "The first result.", "previous_zh": "第一项结果。",
    }], {"index": 0, "source_text": "[[N0]]The second result.[[/N0]]",
         "previous_context": "The first result.", "previous_zh": "第一项结果。"})[0]["text"]
    assert "<previous_source>\nThe first result.\n</previous_source>" in text
    assert "<previous_zh>\n第一项结果。\n</previous_zh>" in text


def test_invalid_nested_slots_get_one_targeted_haiku_repair(config):
    source = '<p>Before <a href="/spec">the memory model</a> matters.</p>'
    _, rows, _ = prepare(source)
    calls = []

    def sender(batch, key):
        if batch[0].get("_review_patch"):
            calls.append("repair")
            return {"patches": [{
                "index": 0,
                "revised_text": "[[N0]]此前提[[/N0]][[N1]]内存模型[[/N1]][[N2]]很重要。[[/N2]]",
                "reason": "占位符顺序错误",
            }]}
        calls.append("body")
        return {"blocks": [{
            "index": 0,
            "translated_text": "[[N2]]很重要[[/N2]][[N0]]此前提[[/N0]][[N1]]内存模型[[/N1]]",
        }]}

    translated = tr.translate_document(rows, "key", "Nested guide", sender=sender)
    assert calls == ["body", "repair"]
    assert tr.status(translated) == "done"
    rendered = html.fragment_fromstring(render(source, translated), create_parent="div")
    link, = rendered.xpath(".//a")
    assert link.get("href") == "/spec"
    assert "内存模型" in "".join(link.itertext())


def test_rejected_marker_repair_keeps_article_untranslated(config, monkeypatch):
    _, rows, _ = prepare("<p>Before <strong>the result</strong> matters.</p>")
    calls = []
    monkeypatch.setattr(tr.time, "sleep", lambda _: None)

    def sender(batch, key):
        if batch[0].get("_review_patch"):
            calls.append("repair")
            return {"patches": [{"index": 0, "revised_text": "[[N99]]坏修复[[/N99]]", "reason": "错误"}]}
        calls.append("body")
        return {"blocks": [{
            "index": 0,
            "translated_text": "[[N2]]很重要[[/N2]][[N0]]此前提[[/N0]][[N1]]结果[[/N1]]",
        }]}

    translated = tr.translate_document(rows, "key", "Nested guide", sender=sender)
    assert calls == ["body", "repair", "body", "body"]
    assert tr.status(translated) == "failed"
    assert all(row["translated_text"] is None for row in translated)
    assert all(not row.get("translated_marked") for row in translated)


def test_linked_slot_metadata_survives_harness_serialization(config):
    _, rows, _ = prepare('<p>See <a href="/guide">the <em>compiler guide</em></a> now.</p>')
    assert rows[0]["linked_slots"] == [1, 2]
    wire_row = tr._marked_source_rows(rows)[0]
    assert wire_row["linked_slots"] == [1, 2]
    assert tr.request_data([wire_row])["blocks"][0]["linked_slots"] == [1, 2]
    fragments = tr._split_marked_block(rows[0]["marked_source"], 1000, rows[0]["linked_slots"])
    assert all(fragment["linked_slots"] == [int(MARKER.search(fragment["marked_source"])[2])]
               for fragment in fragments if "linked_slots" in fragment)


@pytest.mark.parametrize("translation", [
    "[[N0]]在 2042 年发布[[/N0]]",
    "[[N0]]在 2025 年发布 2025[[/N0]]",
    "[[N0]]版本 2025[[/N0]][[N1]]有 3.2 倍提升[[/N1]]",
])
def test_translation_rejects_changed_omitted_repeated_or_moved_numbers(config, translation):
    source = "[[N0]]Released in 2025[[/N0]][[N1]]with a 3.2.1 improvement[[/N1]]"
    batch = [{"index": 0, "source_text": source}]
    with pytest.raises(ValueError, match="numbers changed or moved"):
        tr.validate({"blocks": [{"index": 0, "translated_text": translation}]}, batch)


def test_translation_preserves_number_sequences(config):
    source = "[[N0]]Released in 2025[[/N0]][[N1]]with a 3.2x improvement[[/N1]]"
    batch = [{"index": 0, "source_text": source}]
    value = "[[N0]]于 2025 年发布[[/N0]][[N1]]提升了 3.2x[[/N1]]"
    assert tr.validate({"blocks": [{"index": 0, "translated_text": value}]}, batch)[0] == value


def test_translation_allows_reordered_date_components_and_keeps_versions(config):
    source = "[[N0]]Published 2025-03-12[[/N0]][[N1]]in version 3.2.1[[/N1]]"
    batch = [{"index": 0, "source_text": source}]
    value = "[[N0]]于 3 月 12 日（2025 年）发布[[/N0]][[N1]]版本为 3.2.1[[/N1]]"
    assert tr.validate({"blocks": [{"index": 0, "translated_text": value}]}, batch)[0] == value


def test_translation_allows_localizing_units_without_changing_digits(config):
    source = "[[N0]]throughput improved 3.2x[[/N0]]"
    value = "[[N0]]吞吐量提升了 3.2 倍[[/N0]]"
    assert tr.validate({"blocks": [{"index": 0, "translated_text": value}]},
                       [{"index": 0, "source_text": source}])[0] == value


def test_translation_prompt_resolves_ambiguous_words_from_context(config):
    assert "结合完整句子、文章主题和搭配判断词义" in prompts.BATCH_TRANSLATE_SYSTEM_PROMPT
    assert "书名优先采用公认的官方中文名" in prompts.BATCH_TRANSLATE_SYSTEM_PROMPT
    assert "book leave" not in prompts.BATCH_TRANSLATE_SYSTEM_PROMPT


@pytest.mark.parametrize("code", [400, 401, 403, 404])
def test_permanent_provider_4xx_stops_document_without_retries(config, code):
    _, rows, _ = prepare("<p>First paragraph.</p><p>Second paragraph.</p>")
    calls = []

    def sender(batch, key):
        calls.append(batch)
        raise HTTPError("https://gateway.example", code, "provider", None, None)

    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert len(calls) == 1
    assert tr.status(translated) == "failed"
    assert all(row["translated_text"] is None for row in translated)
    assert all(not row.get("translated_marked") for row in translated)


@pytest.mark.parametrize("code", [408, 429, 500, 503])
def test_transient_provider_errors_retry_before_succeeding(config, monkeypatch, code):
    _, rows, _ = prepare("<p>First paragraph.</p>")
    calls, delays = [], []

    def sender(batch, key):
        calls.append(batch)
        if len(calls) == 1:
            raise HTTPError("https://gateway.example", code, "provider", None, None)
        return _drafts(batch)

    monkeypatch.setattr(tr.time, "sleep", delays.append)
    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert len(calls) == 2
    assert delays == [1]
    assert tr.status(translated) == "done"


def test_exhausted_rate_limit_does_not_split_or_repeat_the_document(config, monkeypatch):
    _, rows, _ = prepare("<p>First paragraph.</p><p>Second paragraph.</p>")
    calls, delays = [], []

    def sender(batch, key):
        calls.append(batch)
        raise HTTPError("https://gateway.example", 429, "provider", None, None)

    monkeypatch.setattr(tr.time, "sleep", delays.append)
    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert len(calls) == 3
    assert delays == [1, 2]
    assert tr.status(translated) == "failed"
    assert all(row["translated_text"] is None for row in translated)


@pytest.mark.parametrize(("stop_reason", "block"), [
    ("max_tokens", {"type": "tool_use", "name": "submit_translations", "input": {}}),
    ("tool_use", {"type": "tool_use", "name": "submit_translations", "input": "truncated"}),
    ("end_turn", {"type": "text", "text": "{}"}),
])
def test_incomplete_anthropic_responses_still_report_usage(config, monkeypatch, stop_reason, block):
    monkeypatch.setattr(tr, "anthropic_credentials", lambda: ("test-key", "https://gateway.example"))
    monkeypatch.setattr(tr, "urlopen", lambda *a, **k: io.BytesIO(json.dumps({
        "stop_reason": stop_reason, "content": [None, block], "usage": {"output_tokens": 100},
    }).encode()))
    usage = []
    with pytest.raises(ValueError, match="incomplete response"):
        tr.request_batch_haiku([{"index": 0, "source_text": "Hello"}], None, usage.append)
    assert usage == [{"provider": "anthropic", "output_tokens": 100}]


def test_default_effort_and_batch_override_apply_to_the_right_stage(config, monkeypatch):
    config.translation_batch_thinking_effort = "medium"
    monkeypatch.setattr(tr, "anthropic_credentials", lambda: (None, "https://gateway.example"))

    def respond(request, timeout):
        assert request.get_header("X-api-key") == "supplied-key"
        payload = json.loads(request.data)
        name = payload["tool_choice"]["name"]
        if name == "submit_translations":
            assert payload["thinking"] == {"type": "adaptive"}
            assert payload["output_config"] == {"effort": "medium"}
            parts = payload["messages"][0]["content"]
            assert len(parts) == 1 and "cache_control" not in parts[0]
            assert parts[0]["text"].startswith("<title>Title</title>\n<source>Source</source>\n<blocks>")
        else:
            assert name == "submit_article_brief"
            assert "thinking" not in payload and "output_config" not in payload
        return io.BytesIO(json.dumps({"content": [{"type": "tool_use", "name": name, "input": {}}]}).encode())

    monkeypatch.setattr(tr, "urlopen", respond)
    row = {"index": 0, "source_text": "Hello", "article_title": "Title", "feed_name": "Source"}
    tr.request_batch_haiku([row], "supplied-key")
    tr.request_batch_haiku([{**row, "_article_brief": True}], "supplied-key")


@pytest.mark.parametrize("error", [
    *[HTTPError("https://gateway.example", code, "provider", {"Retry-After": "0.25"}, None)
      for code in (429, 502, 503, 504, 529)],
    URLError("transient"), TimeoutError(), ConnectionResetError(),
])
def test_limited_request_retries_outside_gate(monkeypatch, error):
    inside = False
    attempts, delays = [], []

    @contextmanager
    def gate():
        nonlocal inside
        assert not inside
        inside = True
        try:
            yield
        finally:
            inside = False

    def request(batch, key):
        assert inside
        attempts.append(batch)
        if len(attempts) == 1:
            raise error
        return "translated"

    def sleep(delay):
        assert not inside
        delays.append(delay)

    monkeypatch.setattr(tr, "gate", gate)
    monkeypatch.setattr(tr, "budgeted_request", request)
    monkeypatch.setattr(tr, "backoff_sleep", sleep)
    monkeypatch.setattr(tr.random, "uniform", lambda a, b: 0)
    assert tr.limited_request([], "test-key") == "translated"
    assert len(attempts) == 2
    assert delays == [0.25 if isinstance(error, HTTPError) else 5]


@pytest.mark.parametrize("code", [401, 529])
def test_limited_request_propagates_permanent_error_or_exhausts_retries(monkeypatch, code):
    calls, delays = [], []

    def fail(batch, key):
        calls.append(batch)
        raise HTTPError("https://gateway.example", code, "provider", None, None)

    monkeypatch.setattr(tr, "budgeted_request", fail)
    monkeypatch.setattr(tr, "backoff_sleep", delays.append)
    monkeypatch.setattr(tr.random, "uniform", lambda a, b: 0)
    with pytest.raises(HTTPError):
        tr.limited_request([], "test-key")
    assert len(calls) == (6 if code == 529 else 1)
    assert delays == ([5, 10, 20, 40, 80] if code == 529 else [])


@pytest.mark.parametrize("output_tokens", [1000, 13000])
def test_anthropic_budget_settles_both_directions(db, monkeypatch, config, output_tokens):
    config.anthropic_input_usd_per_million = 2
    config.anthropic_cache_write_usd_per_million = 3
    config.anthropic_cache_read_usd_per_million = 0.5
    config.anthropic_output_usd_per_million = 7

    def sender(batch, key, usage_callback):
        assert db.scalar(select(TranslationBudget)).reserved_usd == pytest.approx(tr.request_cost(batch))
        usage_callback({
            "provider": "anthropic", "input_tokens": 500, "cache_creation_input_tokens": 1000,
            "cache_read_input_tokens": 2000, "output_tokens": output_tokens,
        })
        return {}

    monkeypatch.setattr(tr, "request_batch_haiku", sender)
    batch = [{"index": 0, "source_text": "Hello"}]
    tr.budgeted_request(batch, "test-key")
    actual = (500 * 2 + 1000 * 3 + 2000 * 0.5 + output_tokens * 7) / 1_000_000
    db.expire_all()
    assert db.scalar(select(TranslationBudget)).reserved_usd == pytest.approx(actual)
    assert (actual < tr.request_cost(batch)) == (output_tokens == 1000)


def test_prepass_excerpt_samples_plain_text_from_head_middle_tail():
    source = "A" * 4500 + "B" * 500 + "C" * 1500 + "D" * 3500 + "E" * 1500
    center = len(source) // 2 - 750
    blocks = [{"source_text": source, "marked_source": "[[N0]]ignored[[/N0]]"}]
    assert tr.extract_prepass_excerpt(blocks) == "\n...\n".join((source[:4500], source[center:center + 1500], source[-1500:]))
    assert tr.extract_prepass_excerpt([{"source_text": "Head"}, {"source_text": "Tail"}]) == "Head\n\nTail"


def test_article_brief_sanitizes_entries_and_renders():
    assert prompts.PREPASS_TOOL_SCHEMA["input_schema"]["properties"]["glossary"]["minItems"] == 0
    brief = tr.validate_article_brief({
        "register_and_tone": " 技" * 501,
        "glossary": [
            None, {}, {"source": "empty", "target": " "},
            {"source": " GPU ", "target": "GPU", "note": " 英文惯用 "},
            {"source": "gpu", "target": " duplicate "},
            *[{"source": str(i), "target": str(i)} for i in range(39)],
        ],
    })
    assert len(brief["register_and_tone"]) == 400
    assert [entry["source"] for entry in brief["glossary"]] == ["GPU", *map(str, range(19))]
    assert brief["glossary"][0] == {"source": "GPU", "target": "GPU", "note": "英文惯用"}
    rendered = tr.render_article_brief("A & B", "Source", brief)
    assert rendered.startswith("<article_brief>\n<title>A &amp; B</title>\n<source>Source</source>")
    assert "GPU → GPU　英文惯用" in rendered


def _drafts(batch):
    return {"blocks": [
        {"index": row["index"], "translated_text": tr.SLOT.sub(r"[[N\1]]初稿[[/N\1]]", row["source_text"])}
        for row in batch
    ]}


def test_resumed_translation_restores_context_from_completed_prefix(config):
    first_source, second_source = "First " * 160, "Second " * 120
    _, rows, _ = prepare(f"<p>{first_source}</p><p>{second_source}</p><p>Pending.</p><p>Later.</p>")
    first_zh, second_zh = "甲" * 500, "乙" * 500
    for index, translated in ((0, first_zh), (1, second_zh), (3, "后续译文")):
        rows[index]["translated_marked"] = f"[[N{index}]]{translated}[[/N{index}]]"
    requests = []

    def sender(batch, key):
        requests.extend(batch)
        return _drafts(batch)

    translated = tr.translate_document(rows, "key", "Title", sender)
    request, = requests
    previous_zh = f"{first_zh} {second_zh}"[-800:]
    previous_source = " ".join(row["source_text"] for row in rows[:2])[-1500:]
    assert request["index"] == 2
    assert request["previous_zh"] == previous_zh
    assert request["previous_context"] == previous_source
    assert request["previous_zh"] == previous_zh
    assert translated[2]["translated_text"] == "初稿"


def test_harness_auto_stages_and_marker_free_batch_context(config, monkeypatch):
    config.translation_batch_chars = 1000
    config.translation_prepass_min_chars = 1200
    config.translation_reflect_mode = "long"
    config.translation_reflect_min_chars = 8000
    _, rows, _ = prepare("<p>" + ("English prose. " * 65 + "</p><p>") * 9 + "</p>")
    calls = []

    def sender(batch, key):
        first = batch[0]
        calls.append(batch)
        if first.get("_article_brief"):
            assert first["feed_name"] == "Source"
            assert not MARKER.search(first["source_text"])
            return {"register_and_tone": "研究稿", "glossary": []}
        if first.get("_review_patch"):
            assert "<register_and_tone>研究稿</register_and_tone>" in first["article_brief"]
            return {"patches": []}
        assert len(batch) == 1
        assert "<source>Source</source>" in first["article_brief"]
        if first["index"] > 0:
            assert first["previous_zh"] == "初稿"
            assert not MARKER.search(first["previous_context"])
        return _drafts(batch)

    monkeypatch.setattr(tr, "limited_request", sender)
    translated = tr.translate_document(rows, "test-key", "Title", sender=sender, feed_name="Source")
    assert all(row["translated_text"] == "初稿" for row in translated)
    assert [len(batch[0]["source_blocks"]) for batch in calls if batch[0].get("_review_patch")] == [6, 3]
    assert len({batch[0]["article_brief"] for batch in calls[1:]}) == 1


def test_custom_sender_keeps_legacy_batches_and_does_not_auto_prepass_or_reflect(config):
    config.translation_batch_chars = 1000
    config.translation_prepass_min_chars = 0
    config.translation_reflect_mode = "always"
    _, rows, _ = prepare("<p>English sentence.</p>" * 36)

    def sender(batch, key):
        assert len(batch) == 36
        return _drafts(batch)

    assert all(row["translated_text"] == "初稿" for row in tr.translate_document(rows, "key", "Title", sender))


def test_harness_caps_small_block_count(config, monkeypatch):
    config.translation_prepass_enabled = False
    config.translation_reflect_mode = "always"
    _, rows, _ = prepare("<p>English sentence.</p>" * 36)
    sizes = []

    def sender(batch, key):
        if batch[0].get("_review_patch"):
            sizes.append(("review", len(batch[0]["source_blocks"])))
            return {"patches": []}
        sizes.append(("body", len(batch)))
        return _drafts(batch)

    monkeypatch.setattr(tr, "budgeted_request", sender)
    tr.translate_document(rows, "key", "Title", enable_prepass=False)
    assert sizes == [("body", 30), ("body", 6), ("review", 35), ("review", 1)]


def test_prepass_soft_failure_and_reflection_patch_validation(config):
    _, rows, _ = prepare("<p>First sentence.</p><p>Second sentence.</p><p>Third sentence.</p>")
    seen = []

    def sender(batch, key):
        first = batch[0]
        if first.get("_article_brief"):
            seen.append("prepass")
            raise URLError("provider unreachable")
        if first.get("_review_patch"):
            seen.append("review")
            assert first["article_brief"] == "<title>Title</title>\n<source>Source</source>"
            return {"patches": [
                None,
                {"index": 0, "revised_text": "[[N1]]错标记[[/N1]]", "reason": "bad marker"},
                {"index": 1, "revised_text": "[[N1]]修改[[/N1]]", "reason": "omission"},
                {"index": 2, "revised_text": "[[N2]]<script>HTML</script>[[/N2]]", "reason": "bad HTML"},
                {"index": 99, "revised_text": "越界", "reason": "bad index"},
            ]}
        seen.append("body")
        assert not first["article_brief"] and first["feed_name"] == "Source"
        return _drafts(batch)

    translated = tr.translate_document(
        rows, "key", "Title", sender, feed_name="Source", enable_prepass=True, enable_reflect=True,
    )
    assert seen == ["prepass", "body", "review"]
    assert [row["translated_text"] for row in translated] == ["初稿", "修改", "初稿"]


@pytest.mark.parametrize("error", [URLError("network"), ValueError("parse"), tr.BudgetExceeded()])
def test_reflection_shard_failure_preserves_earlier_valid_patches(config, error):
    _, rows, _ = prepare("<p>English sentence.</p>" * 71)
    review_count = 0

    def sender(batch, key):
        nonlocal review_count
        if batch[0].get("_review_patch"):
            review_count += 1
            if review_count == 2:
                raise error
            return {"patches": [{"index": 0, "revised_text": "[[N0]]修改[[/N0]]", "reason": "omission"}]}
        return _drafts(batch)

    translated = tr.translate_document(rows, "key", "Title", sender, enable_reflect=True)
    assert review_count == 2
    assert translated[0]["translated_text"] == "修改"
    assert translated[0]["translated_marked"] == "[[N0]]修改[[/N0]]"
    assert all(row["translated_text"] == "初稿" for row in translated[1:])
    assert not any(row.get("budget_exhausted") for row in translated)


@pytest.mark.parametrize("stage", ["prepass", "body", "invalid_body"])
def test_no_reflection_when_stage_one_or_two_cannot_complete(config, monkeypatch, stage):
    monkeypatch.setattr(tr.time, "sleep", lambda _: None)
    _, rows, _ = prepare("<p>English sentence.</p>" * 2)
    calls = []

    def sender(batch, key):
        assert not batch[0].get("_review_patch")
        if batch[0].get("_article_brief"):
            calls.append("prepass")
            if stage == "prepass":
                raise tr.BudgetExceeded()
            return {"register_and_tone": "研究稿", "glossary": []}
        calls.append("body")
        if stage == "body":
            raise tr.BudgetExceeded()
        return {"blocks": []}

    translated = tr.translate_document(rows, "key", "Title", sender, enable_prepass=True, enable_reflect=True)
    assert calls == {
        "prepass": ["prepass"], "body": ["prepass", "body"],
        "invalid_body": ["prepass"] + ["body"] * 9,
    }[stage]
    assert all(row.get("budget_exhausted", False) == (stage != "invalid_body") for row in translated)


@pytest.mark.parametrize("reject_fragment", [False, True])
def test_oversized_dom_block_respects_api_batch_limit(config, monkeypatch, reject_fragment):
    config.translation_batch_chars = 1000
    config.translation_prepass_enabled = False
    config.translation_reflect_mode = "off"
    monkeypatch.setattr(tr.time, "sleep", lambda _: None)
    _, rows, _ = prepare("<p>" + "English sentence. " * 250 + "<b>Read more</b></p>")
    assert len(rows) == 1 and len(rows[0]["marked_source"]) > config.translation_batch_chars
    seen = []

    def sender(batch, key):
        assert sum(len(row["source_text"]) for row in batch) <= config.translation_batch_chars
        seen.append(batch)
        if reject_fragment and any(row["index"] == 1 for row in batch):
            return {"blocks": []}
        return _drafts(batch)

    monkeypatch.setattr(tr, "budgeted_request", sender)
    translated, = tr.translate_document(rows, "key", "Title")
    assert len(seen) > 1
    if reject_fragment:
        assert not translated.get("translated_marked")
        assert translated["translated_text"] is None
    else:
        assert MARKER.findall(translated["translated_marked"]) == MARKER.findall(rows[0]["marked_source"])
        assert translated["translated_text"].count("初稿") > 3
