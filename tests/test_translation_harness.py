import io
import json
from contextlib import contextmanager
from pathlib import Path
from urllib.error import HTTPError, URLError

import pytest
from sqlalchemy import select

from myrss import translation as tr
from myrss import translation_prompts as prompts
from myrss.config import Settings
from myrss.models import TranslationBudget
from myrss.translation import credentials as translation_credentials
from myrss.translation_dom import MARKER, prepare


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


def _settle_cost(db, monkeypatch, usage):
    def sender(batch, key, usage_callback):
        usage_callback({"provider": "anthropic", **usage})
        return {}

    monkeypatch.setattr(tr, "request_batch_haiku", sender)
    tr.budgeted_request([{"index": 0, "source_text": "Hello"}], "test-key")
    db.expire_all()
    return db.scalar(select(TranslationBudget)).reserved_usd


def test_anthropic_settle_uses_haiku55_prices(db, monkeypatch, config):
    usage = {"input_tokens": 1000, "cache_creation_input_tokens": 2000,
             "cache_read_input_tokens": 3000, "output_tokens": 500}
    assert _settle_cost(db, monkeypatch, usage) == pytest.approx(
        (1000 * 0.10 + 2000 * 0.125 + 3000 * 0.01 + 500 * 0.50) / 1_000_000)


def test_anthropic_settle_long_context_multiplies_all_categories(db, monkeypatch, config):
    usage = {"input_tokens": 1000, "cache_creation_input_tokens": 2000,
             "cache_read_input_tokens": 100_000, "output_tokens": 500}
    assert _settle_cost(db, monkeypatch, usage) == pytest.approx(
        5 * (1000 * 0.10 + 2000 * 0.125 + 100_000 * 0.01 + 500 * 0.50) / 1_000_000)


def test_anthropic_reservation_covers_large_payload_settlement(db, monkeypatch, config):
    batch = [{"index": 0, "source_text": "x" * 150_000}]
    reserved = tr.request_cost(batch)
    assert reserved >= 5 * 150_000 * 0.10 / 1_000_000
    assert reserved >= tr.anthropic_cost(120_000, 0, 0, 8192, config)


def test_prepass_excerpt_samples_plain_text_from_head_middle_tail():
    source = "A" * 4500 + "B" * 500 + "C" * 1500 + "D" * 3500 + "E" * 1500
    center = len(source) // 2 - 750
    blocks = [{"source_text": source, "marked_source": "[[N0]]ignored[[/N0]]"}]
    assert tr.extract_prepass_excerpt(blocks) == "\n...\n".join((source[:4500], source[center:center + 1500], source[-1500:]))
    assert tr.extract_prepass_excerpt([{"source_text": "Head"}, {"source_text": "Tail"}]) == "Head\n\nTail"


def test_article_brief_sanitizes_entries_and_renders():
    assert prompts.PREPASS_TOOL_SCHEMA["input_schema"]["properties"]["glossary"]["minItems"] == 0
    assert prompts.PREPASS_TOOL_SCHEMA["input_schema"]["properties"]["glossary"]["maxItems"] == 35
    brief = tr.validate_article_brief({
        "register_and_tone": " 技" * 501,
        "glossary": [
            None, {}, {"source": "empty", "target": " "},
            {"source": " GPU ", "target": "GPU", "note": " 英文惯用 "},
            {"source": "gpu", "target": " duplicate "},
            *[{"source": str(i), "target": str(i)} for i in range(45)],
        ],
    })
    assert len(brief["register_and_tone"]) == 400
    assert [entry["source"] for entry in brief["glossary"]] == ["GPU", *map(str, range(34))]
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
    assert request["previous_context"] == f"{previous_source}\nPrevious Chinese: {previous_zh}"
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


def test_prompts_enforce_hardware_jargon_anti_hallucination_and_metaphor_rules():
    body = prompts.BATCH_TRANSLATE_SYSTEM_PROMPT
    for token in (
        "专有名词基本原则", "die-to-die", "IO die", "CCD", "SP7", "loaded latency",
        "add bandwidth", "Add 带宽", "满载延迟", "负载延迟", "单路", "加载延迟", "加法带宽", "水池",
        "反实体幻觉", "一律保留英文原文", "双关/隐喻小标题",
    ):
        assert token in body
    prepass = prompts.PREPASS_SYSTEM_PROMPT
    for token in ("0~35 条", "loaded latency", "SP7", "人名", "公司名", "target = source"):
        assert token in prepass
    assert prompts.PREPASS_TOOL_SCHEMA["input_schema"]["properties"]["glossary"]["maxItems"] == 35
    assert "跨段落漂移" in prompts.REFLECT_SYSTEM_PROMPT
    assert "双关/隐喻小标题" in prompts.REFLECT_SYSTEM_PROMPT
    assert "先在 reason 中" in prompts.REFLECT_SYSTEM_PROMPT
    assert "再在 revised_text 中" in prompts.REFLECT_SYSTEM_PROMPT


def test_reflect_tool_schema_places_reason_before_revised_text():
    patch_schema = prompts.REFLECT_TOOL_SCHEMA["input_schema"]["properties"]["patches"]["items"]
    assert list(patch_schema["properties"]) == ["index", "reason", "revised_text"]
    assert patch_schema["required"] == ["index", "reason", "revised_text"]
    shape = tr._json_shape(prompts.REFLECT_TOOL_SCHEMA["input_schema"])
    assert list(shape["patches"][0].keys()) == ["index", "reason", "revised_text"]
    payload = tr._openai_payload(
        [{
            "_review_patch": True,
            "article_brief": "<article_brief>科技</article_brief>",
            "source_blocks": [{"index": 0, "source_text": "[[N0]]How Many Pools?[[/N0]]"}],
            "draft_blocks": [{"index": 0, "translated_text": "[[N0]]需要几个内存池？[[/N0]]"}],
        }],
        Settings(_env_file=None, translation_backend="openai", openai_model="qwen3.8-flash"),
    )
    system_prompt = payload["messages"][0]["content"]
    assert '{"patches": [{"index": "integer", "reason": "string", "revised_text": "string"}]}' in system_prompt


def test_long_reflect_triggers_on_multibatch_below_min_chars(config, monkeypatch):
    config.translation_batch_chars = 2000
    config.translation_prepass_enabled = False
    config.translation_reflect_mode = "long"
    config.translation_reflect_min_chars = 8000
    # ~4800 chars: below 8000 min_chars, but spans 3 batches at batch_chars=2000.
    _, multi_rows, _ = prepare("<p>" + ("English architecture prose. " * 60 + "</p><p>") * 3 + "</p>")
    total_multi = sum(len(row["source_text"]) for row in multi_rows)
    assert 2000 < total_multi < 8000
    stages = []

    def sender(batch, key):
        stages.append("review" if batch[0].get("_review_patch") else "body")
        return {"patches": []} if batch[0].get("_review_patch") else _drafts(batch)

    monkeypatch.setattr(tr, "limited_request", sender)
    tr.translate_document(multi_rows, "key", "Title", sender=sender)
    assert stages.count("body") > 1 and "review" in stages

    # Single-batch article below min_chars should still skip reflect.
    _, single_rows, _ = prepare("<p>" + "Short English sentence. " * 20 + "</p>")
    stages.clear()
    tr.translate_document(single_rows, "key", "Title", sender=sender)
    assert stages == ["body"]

    # Reflect mode "off" suppresses reflect even for multi-batch articles.
    config.translation_reflect_mode = "off"
    stages.clear()
    tr.translate_document(multi_rows, "key", "Title", sender=sender)
    assert "review" not in stages


def test_prepass_failure_logs_sanitized_http_detail_and_records_prepass_ok(config, caplog):
    _, rows, _ = prepare("<p>First sentence.</p><p>Second sentence.</p>")
    secret_body = io.BytesIO(json.dumps({
        "error": {
            "type": "invalid_request_error",
            "code": "bad_param",
            "message": "Auth Bearer sk-secret-12345 failed at https://api.example.com/v1?api_key=leak",
        },
    }).encode())

    def failing_prepass(batch, key):
        if batch[0].get("_article_brief"):
            raise HTTPError(
                "https://secret.example.com/v1?token=should-not-appear",
                400, "Bad Request", None, secret_body,
            )
        return _drafts(batch)

    with caplog.at_level("WARNING", logger=tr.log.name):
        failed_out = tr.translate_document(
            rows, "key", "Title", failing_prepass, enable_prepass=True, enable_reflect=False,
        )
    assert failed_out.prepass_ok is False
    record = next(r for r in caplog.records if "translation_prepass_failed" in r.getMessage())
    message = record.getMessage()
    assert "error_type=HTTPError" in message
    assert "http_status=400" in message
    assert "invalid_request_error" in message and "bad_param" in message
    for leaked in ("sk-secret-12345", "should-not-appear", "https://api.example.com", "https://secret.example.com"):
        assert leaked not in message

    def succeeding_prepass(batch, key):
        if batch[0].get("_article_brief"):
            return {"register_and_tone": "芯片分析", "glossary": []}
        return _drafts(batch)

    ok_out = tr.translate_document(
        rows, "key", "Title", succeeding_prepass, enable_prepass=True, enable_reflect=False,
    )
    assert ok_out.prepass_ok is True

    skipped_out = tr.translate_document(
        rows, "key", "Title", succeeding_prepass, enable_prepass=False, enable_reflect=False,
    )
    assert skipped_out.prepass_ok is False


@pytest.mark.parametrize("prepass_succeeds", [True, False])
def test_translate_one_and_run_translation_persist_prepass_ok(db, config, monkeypatch, prepass_succeeds):
    from myrss.models import Article, Feed

    config.translation_prepass_min_chars = 0
    config.translation_reflect_mode = "off"
    feed = Feed(feed_url="https://example.com/chip-feed", title="Chips")
    db.add(feed)
    db.flush()
    body = "<p>The researchers benchmarked memory bandwidth across dual IO dies and multiple CCD links.</p>"
    a1 = Article(feed_id=feed.id, dedupe_key="a1", title="Chip Analysis", summary="",
                 content_html=body, content_text=body, content_source="feed")
    a2 = Article(feed_id=feed.id, dedupe_key="a2", title="Second Chip Analysis", summary="",
                 content_html=body, content_text=body, content_source="feed")
    db.add_all([a1, a2])
    db.commit()

    def sender(batch, key):
        first = batch[0]
        if first.get("_title_batch"):
            return {"titles": [{"index": row["index"], "title_zh": "芯片分析"} for row in batch]}
        if first.get("_article_brief"):
            if not prepass_succeeds:
                raise URLError("prepass down")
            return {"register_and_tone": "硬核评测", "glossary": []}
        return _drafts(batch)

    monkeypatch.setattr(tr, "limited_request", sender)
    monkeypatch.setattr(tr, "budgeted_request", sender)
    assert tr.translate_one(a1.id, "key") == "done"
    assert tr.run_translation("prepass-meta-test", 0, key="key")["done"] == 1
    db.refresh(a1)
    db.refresh(a2)
    assert a1.translation["prepass_ok"] is prepass_succeeds
    assert a2.translation["prepass_ok"] is prepass_succeeds


def test_redo_optional_title_and_summary_retranslation_and_rollback(db, monkeypatch, tmp_path):
    from myrss.models import Article, Feed

    feed = Feed(feed_url="https://example.com/redo-feed", title="Chips")
    db.add(feed)
    db.flush()
    body = "<p>The researchers benchmarked memory bandwidth across dual IO dies and multiple CCD links.</p>"
    article = Article(
        feed_id=feed.id, dedupe_key="redo-1",
        title="Venice SoC Architecture", title_zh="旧标题",
        summary="A detailed look at Venice memory bandwidth and latency.", summary_zh="旧摘要",
        content_html=body, content_html_zh="<p>旧正文</p>",
        content_text=body, content_source="feed",
        translation={"fingerprint": "old", "lang": "zh-CN", "status": "done", "blocks": []},
    )
    db.add(article)
    db.commit()
    monkeypatch.setattr(tr, "credentials", lambda: "test-key")
    monkeypatch.setattr(tr.time, "sleep", lambda _: None)

    def make_sender(*, fail_title=False, fail_body=False, fail_summary=False):
        def sender(batch, key):
            first = batch[0]
            if first.get("_title_batch"):
                if fail_title:
                    raise ValueError("title failure")
                return {"titles": [{"index": r["index"], "title_zh": "新标题"} for r in batch]}
            if first.get("_summary_batch"):
                if fail_summary:
                    raise ValueError("summary failure")
                return {"summaries": [{"index": r["index"], "summary_zh": "新摘要"} for r in batch]}
            if fail_body:
                return {"blocks": []}
            return _drafts(batch)
        return sender

    # Default redo keeps title_zh and summary_zh untouched.
    monkeypatch.setattr(tr, "limited_request", make_sender())
    assert tr.redo([article.id], tmp_path / "default") == {article.id: "done"}
    db.refresh(article)
    assert article.title_zh == "旧标题"
    assert article.summary_zh == "旧摘要"
    assert "初稿" in article.content_html_zh

    # Rollback when summary fails (even after title and body succeeded).
    old_body_html = article.content_html_zh
    old_translation = article.translation
    monkeypatch.setattr(tr, "limited_request", make_sender(fail_summary=True))
    assert tr.redo([article.id], tmp_path / "fail-summary", redo_title=True, redo_summary=True) == {
        article.id: "failed",
    }
    db.refresh(article)
    assert article.title_zh == "旧标题"
    assert article.summary_zh == "旧摘要"
    assert article.content_html_zh == old_body_html
    assert article.translation == old_translation

    # Rollback when title fails.
    monkeypatch.setattr(tr, "limited_request", make_sender(fail_title=True))
    assert tr.redo([article.id], tmp_path / "fail-title", redo_title=True, redo_summary=True) == {
        article.id: "failed",
    }
    db.refresh(article)
    assert article.title_zh == "旧标题"
    assert article.summary_zh == "旧摘要"

    # Rollback when body fails.
    monkeypatch.setattr(tr, "limited_request", make_sender(fail_body=True))
    assert tr.redo([article.id], tmp_path / "fail-body", redo_title=True, redo_summary=True) == {
        article.id: "failed",
    }
    db.refresh(article)
    assert article.title_zh == "旧标题"
    assert article.summary_zh == "旧摘要"

    # Full redo with title and summary succeeds.
    monkeypatch.setattr(tr, "limited_request", make_sender())
    assert tr.redo([article.id], tmp_path / "full", redo_title=True, redo_summary=True) == {
        article.id: "done",
    }
    db.refresh(article)
    assert article.title_zh == "新标题"
    assert article.summary_zh == "新摘要"
    backup = json.loads((tmp_path / "full" / f"{article.id}.json").read_text())
    assert backup["title_zh"] == "旧标题" and backup["summary_zh"] == "旧摘要"


def test_cli_translation_redo_forwards_title_and_summary_flags(monkeypatch, capsys):
    import sys

    from myrss import cli

    captured = []

    def fake_redo(articles, backup_dir, *, redo_title=False, redo_summary=False):
        captured.append((articles, backup_dir, redo_title, redo_summary))
        return {articles[0]: "done"}

    monkeypatch.setattr(tr, "redo", fake_redo)
    monkeypatch.setattr(sys, "argv", [
        "myrss", "translation-redo", "art-1", "--backup-dir", "/tmp/b",
        "--redo-title", "--redo-summary",
    ])
    cli.main()
    assert json.loads(capsys.readouterr().out) == {"art-1": "done"}
    assert captured == [(["art-1"], "/tmp/b", True, True)]

    captured.clear()
    monkeypatch.setattr(sys, "argv", ["myrss", "translation-redo", "art-2", "--backup-dir", "/tmp/b2"])
    cli.main()
    assert json.loads(capsys.readouterr().out) == {"art-2": "done"}
    assert captured == [(["art-2"], "/tmp/b2", False, False)]


def test_sanitize_html_drops_style_and_script_bodies():
    from myrss.display import sanitize_html

    raw = (
        "<section>"
        "<style>[data-hydrating] [data-word] { opacity: 1 !important; }</style>"
        "<script>window.__boot = true;</script>"
        "<p>Visible prose.</p>"
        "</section>"
    )
    cleaned = sanitize_html(raw, "https://example.com/")
    assert "Visible prose." in cleaned
    assert "data-hydrating" not in cleaned
    assert "opacity" not in cleaned
    assert "__boot" not in cleaned


def test_non_translatable_and_name_list_blocks_never_trigger_partial_failure(config):
    from myrss.translation_dom import render, validate_markers

    css_text = (
        "[data-hydrating] [data-word], [data-hydrating] [data-prompt] { opacity: 1 !important; } "
        "[data-hydrating] [data-response] li::marker { color: inherit !important; }"
    )
    chart_text = (
        "\nOpus 5.6\n\n50%\nOpus 5.5\n\n28%\n\n0%\n25%\n50%\n75%\n100%\n\n"
        "Opus 5.6\n\n50%\nOpus 5.5\n\n28%\n\n0%\n25%\n50%\n75%\n100%\n"
    )
    weather_text = (
        "00:00: 45°; 01:00: 45°; 02:00: 45°; 03:00: 45°; 04:00: 45°; "
        "23:00: 44°41°44°51°54°6am9am12pm3pm6pm9pm12am3am"
    )
    selector_text = "section.hero"
    affiliations = (
        "Alex Allain (Anthropic), Alessandro Chiesa (EPFL, StarkWare), "
        "Miranda Christ (MIT, RESI), Rahul Dalal (Anthropic), "
        "Ben Mayer (Anthropic Fellows Program, MIT), Guy Weissenberg (EPFL)"
    )
    acknowledgments_zh_punct = (
        "Tamara Alrwais、Keir Bradwell、Tess Cotter、Adam Farina、"
        "Johannes Hermle、Nadav Tadelis、Jack Clark。"
    )
    credit_with_initial = "ISRAEL G. VARGAS"
    source_path = "scarf/costume.py"

    # All non-prose / name-list / credit / path forms pass validate() directly.
    for idx, sample in enumerate((
        css_text, chart_text, weather_text, selector_text, affiliations,
        acknowledgments_zh_punct, credit_with_initial, source_path,
    )):
        marked = f"[[N{idx}]]{sample}[[/N{idx}]]"
        out = tr.validate(
            {"blocks": [{"index": idx, "translated_text": marked}]},
            [{"index": idx, "source_text": marked}],
        )
        assert out[idx]

    # Genuine untranslated English prose still fails validate().
    prose = "[[N0]]The researchers found that long contexts help models improve quickly.[[/N0]]"
    with pytest.raises(ValueError, match="translation is not Chinese"):
        tr.validate({"blocks": [{"index": 0, "translated_text": prose}]}, [{"index": 0, "source_text": prose}])

    # SDLC idx 113 pattern: punctuation-only slot ": " before <code> can be absorbed into adjacent slot.
    sdlc_src = (
        "[[N210]]Crawl[[/N210]][[N211]]: Engineers run checks.[[/N211]]"
        "[[N212]]Walk[[/N212]][[N213]]: [[/N213]][[N214]] tells Claude to run tests.[[/N214]]"
    )
    sdlc_absorbed = (
        "[[N210]]爬行期[[/N210]][[N211]]：工程师执行检查。[[/N211]]"
        "[[N212]]行走期：[[/N212]][[N213]][[/N213]][[N214]]让 Claude 运行测试。[[/N214]]"
    )
    assert validate_markers(sdlc_src, sdlc_absorbed)[213] == ""

    # Strictly non-translatable blocks auto-passthrough in translate_document without LLM calls.
    body_html = (
        f"<section>{css_text}</section>"
        f"<figure><div>{chart_text}</div></figure>"
        f"<div><span>{selector_text}</span></div>"
        f"<div>{weather_text}</div>"
        f"<p>Actual English sentence to translate.</p>"
    )
    _, rows, _ = prepare(body_html)
    seen_indices = []

    def sender(batch, key):
        seen_indices.extend(r["index"] for r in batch)
        return _drafts(batch)

    translated = tr.translate_document(rows, "key", "Title", sender)
    assert tr.status(translated) == "done"
    assert len(seen_indices) == 1  # Only the single real prose block hit the LLM.
    rendered = render(body_html, translated)
    assert "opacity: 1 !important" in rendered and "section.hero" in rendered and "初稿" in rendered


def test_pipeline_requeue_failed_and_cli_retry(db, monkeypatch, capsys):
    import sys

    from myrss import cli, pipeline
    from myrss.models import Article, Feed

    feed = Feed(feed_url="https://example.com/retry-feed", title="Blog")
    db.add(feed)
    db.flush()
    partial = Article(
        feed_id=feed.id, dedupe_key="p1", title="Partial", summary="",
        content_html="<p>Hello world.</p>", content_text="Hello world.", content_source="feed",
        stage="failed_permanent", stage_attempts=9,
        stage_error={"code": "translation_partial", "message": "翻译未完成"},
    )
    paywall = Article(
        feed_id=feed.id, dedupe_key="p2", title="Paywall", summary="",
        content_html="<p>Subscribe.</p>", content_text="Subscribe.", content_source="feed",
        stage="failed_permanent", stage_attempts=9,
        stage_error={"code": "paywalled", "message": "需要订阅"},
    )
    published = Article(
        feed_id=feed.id, dedupe_key="p3", title="Published", summary="",
        content_html="<p>Done.</p>", content_text="Done.", content_source="feed",
        stage="published",
    )
    db.add_all([partial, paywall, published])
    db.commit()

    with pytest.raises(ValueError, match="--article-id or --error-code"):
        pipeline.requeue_failed()

    preview = pipeline.requeue_failed(error_code="translation_partial", dry_run=True)
    assert preview == {"dry_run": True, "matched": [partial.id], "requeued": []}
    db.refresh(partial)
    assert partial.stage == "failed_permanent"

    applied = pipeline.requeue_failed(error_code="translation_partial")
    assert applied == {"dry_run": False, "matched": [partial.id], "requeued": [partial.id]}
    db.refresh(partial)
    db.refresh(paywall)
    db.refresh(published)
    assert partial.stage == "discovered" and partial.stage_attempts == 0 and partial.stage_error is None
    assert paywall.stage == "failed_permanent"
    assert published.stage == "published"

    monkeypatch.setattr(sys, "argv", ["myrss", "pipeline-retry", "--article-id", paywall.id, "--dry-run"])
    cli.main()
    assert json.loads(capsys.readouterr().out) == {
        "dry_run": True, "matched": [paywall.id], "requeued": [],
    }
