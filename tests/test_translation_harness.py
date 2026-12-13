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
from myrss.models import Article, Feed, TranslationBudget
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
    ("_inline_recovery", prompts.INLINE_RECOVERY_TOOL_SCHEMA, 8192, "low",
     {"translations": []}),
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
        "recovery_context": {"paragraphs": []},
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
                None,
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
    if task == "_inline_recovery":
        assert payload["system"][0]["text"] == prompts.INLINE_RECOVERY_PROMPT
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
    elif task == "_inline_recovery":
        assert parts == [
            {"type": "text", "text": brief, "cache_control": {"type": "ephemeral"}},
            {"type": "text", "text": json.dumps(row["recovery_context"], ensure_ascii=False)},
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
        if batch[0].get("_inline_recovery"):
            calls.append("repair")
            return {"translations": [{"index": 0, "slots": [
                {"slot_id": 0, "translated_text": "此前提"},
                {"slot_id": 1, "translated_text": "内存模型"},
                {"slot_id": 2, "translated_text": "很重要。"},
            ]}]}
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
        if batch[0].get("_inline_recovery"):
            calls.append("repair")
            return {"translations": [{"index": 0, "slots": [
                {"slot_id": 99, "translated_text": "坏修复"},
            ]}]}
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


def test_inline_recovery_rejects_number_changes_and_non_haiku_backend(config):
    _, rows, _ = prepare("<p>Version <strong>12</strong> remains current.</p>")
    calls = []

    def sender(batch, key):
        if batch[0].get("_inline_recovery"):
            calls.append("recovery")
            return {"translations": [{"index": 0, "slots": [
                {"slot_id": 0, "translated_text": "版本"},
                {"slot_id": 1, "translated_text": "13"},
                {"slot_id": 2, "translated_text": "仍然有效。"},
            ]}]}
        if batch[0].get("_review_patch"):
            calls.append("legacy_review")
            return {"patches": []}
        calls.append("body")
        return {"blocks": [{
            "index": 0,
            "translated_text": "[[N0]]版本[[/N0]][[N1]]12[[/N1]]",
        }]}

    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert calls == ["body", "recovery", "body", "body"]
    assert tr.status(translated) == "failed"

    config.translation_backend = "deepseek"
    calls.clear()
    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert "recovery" not in calls
    assert tr.status(translated) == "failed"


def test_pure_number_failure_and_malformed_envelope_do_not_recover(config):
    _, rows, _ = prepare("<p>Version <strong>12</strong> remains current.</p>")
    calls = []

    def wrong_number(batch, key):
        calls.append("body")
        return {"blocks": [{
            "index": batch[0]["index"],
            "translated_text": (
                "[[N0]]版本[[/N0]][[N1]]13[[/N1]][[N2]]仍然有效。[[/N2]]"
            ),
        }]}

    translated = tr.translate_document(rows, "key", "Title", sender=wrong_number)
    assert calls == ["body"] * 3
    assert tr.status(translated) == "failed"

    calls.clear()

    def malformed(batch, key):
        calls.append("body")
        return {"blocks": []}

    translated = tr.translate_document(rows, "key", "Title", sender=malformed)
    assert calls == ["body"] * 3
    assert tr.status(translated) == "failed"


@pytest.mark.parametrize("corruption", ["reordered", "duplicate", "extra", "marker_payload"])
def test_inline_recovery_rejects_unsafe_slot_rows(config, corruption):
    _, rows, _ = prepare("<p>Begin <a href='/x'>the detail</a> now.</p>")
    calls = []

    def sender(batch, key):
        first = batch[0]
        if first.get("_inline_recovery"):
            calls.append("recovery")
            paragraph, = first["recovery_context"]["paragraphs"]
            slots = [{"slot_id": row["slot_id"], "translated_text": "中文"}
                     for row in paragraph["source_slots"]]
            if corruption == "reordered":
                slots.reverse()
            elif corruption == "duplicate":
                slots[-1]["slot_id"] = slots[0]["slot_id"]
            elif corruption == "extra":
                slots.append({"slot_id": 999, "translated_text": "多余"})
            else:
                slots[1]["translated_text"] = "[[N999]]嵌入标记"
            return {"translations": [{"index": paragraph["index"], "slots": slots}]}
        calls.append("body")
        return {"blocks": [{"index": first["index"],
                            "translated_text": "[[N999]]损坏[[/N999]]"}]}

    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert calls == ["body", "recovery", "body", "body"]
    assert tr.status(translated) == "failed"


def test_structural_and_number_failure_keeps_valid_batch_sibling(config):
    source = ('<p>Use <a href="/guide">the guide</a> today.</p>'
              '<p>Version <a href="/version">12</a> remains current.</p>')
    _, rows, _ = prepare(source)
    calls = []

    def sender(batch, key):
        first = batch[0]
        if first.get("_inline_recovery"):
            calls.append("recovery")
            paragraph, = first["recovery_context"]["paragraphs"]
            return {"translations": [{"index": paragraph["index"], "slots": [
                {"slot_id": slot["slot_id"],
                 "translated_text": "13" if "12" in slot["source_text"] else "中文"}
                for slot in paragraph["source_slots"]
            ]}]}
        calls.append("body")
        responses = []
        for row in batch:
            if row["index"] == 1:
                responses.append({"index": 1, "translated_text": "[[N0]]版本[[/N0]]"})
            else:
                responses.extend(_drafts([row])["blocks"])
        return {"blocks": responses}

    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert calls == ["body", "recovery", "body", "body"]
    assert translated[0]["translated_marked"]
    assert not translated[1].get("translated_marked")
    assert tr.status(translated) == "partial"


def test_partial_inline_recovery_retries_only_the_unrecovered_structural_block(config):
    _, rows, _ = prepare(
        "<p>The researchers published the results.</p>"
        "<p>The team confirmed the hypothesis.</p>"
        "<p>The reviewers approved the final report.</p>"
    )
    calls = []

    def sender(batch, key):
        first = batch[0]
        if first.get("_inline_recovery"):
            paragraphs = first["recovery_context"]["paragraphs"]
            calls.append(("recovery", [row["index"] for row in paragraphs]))
            recovered, = paragraphs[:1]
            slot, = recovered["source_slots"]
            return {"translations": [{"index": recovered["index"], "slots": [
                {"slot_id": slot["slot_id"], "translated_text": "团队证实了这一假设。"},
            ]}]}
        indices = [row["index"] for row in batch]
        calls.append(("body", indices))
        if indices == [0, 1, 2]:
            return {"blocks": [
                {"index": 0, "translated_text": "[[N0]]研究人员发布了结果。[[/N0]]"},
                {"index": 1, "translated_text": "[[N99]]损坏[[/N99]]"},
                {"index": 2, "translated_text": "[[N99]]损坏[[/N99]]"},
            ]}
        return {"blocks": [{"index": 2, "translated_text": (
            "[[N2]]审稿人批准了最终报告。[[/N2]]"
        )}]}

    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert calls == [
        ("body", [0, 1, 2]), ("recovery", [1, 2]), ("body", [2]),
    ]
    assert tr.status(translated) == "done"
    assert translated[0]["translated_marked"] == "[[N0]]研究人员发布了结果。[[/N0]]"
    assert translated[1]["translated_marked"] == "[[N1]]团队证实了这一假设。[[/N1]]"
    assert translated[2]["translated_marked"] == "[[N2]]审稿人批准了最终报告。[[/N2]]"


def test_structural_blocks_split_after_retries_when_recovery_budget_is_exhausted(config):
    _, rows, _ = prepare(
        "<p>The research team published its results.</p>"
        "<p>The researchers confirmed the final hypothesis.</p>"
    )
    targets = {row["index"]: row for row in rows}
    calls = []

    def sender(batch, key):
        calls.append([row["index"] for row in batch])
        return {"blocks": [
            {"index": row["index"],
             "translated_text": "[[N999]]损坏[[/N999]]" if len(batch) > 1 else
             f"[[N{row['index']}]]中文译文。[[/N{row['index']}]]"}
            for row in batch
        ]}

    recovery_budget = {
        "remaining": 0, "provider_failure_seen": False, "transport_split_used": False,
        "enabled": True,
    }
    batch = tr._marked_source_rows(rows)
    tr._translate_document_batch_haiku(
        batch, "key", sender, targets, "", recovery_budget, True,
    )
    assert calls == [[0, 1]] * 3 + [[0], [1]]
    assert targets[0]["translated_text"] == "中文译文。"
    assert targets[1]["translated_text"] == "中文译文。"


def test_persistent_singleton_structure_failure_stays_bounded(config):
    _, rows, _ = prepare("<p>The research team published its results.</p>")
    calls = []

    def sender(batch, key):
        calls.append("recovery" if batch[0].get("_inline_recovery") else "body")
        if batch[0].get("_inline_recovery"):
            return {"translations": []}
        return {"blocks": [{"index": 0, "translated_text": "[[N99]]损坏[[/N99]]"}]}

    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert calls == ["body", "recovery", "body", "body"]
    assert tr.status(translated) == "failed"
    assert not translated[0].get("translated_marked")

def test_inline_recovery_preserves_chinese_context_and_original_markup(config):
    source = ('<p class="lead">We now analyze '
              '<a href="/impact" title="impact">the direct '
              '<em data-kind="term">impact</em></a> after measuring 12 units.</p>')
    _, rows, _ = prepare(source)
    calls = []

    def sender(batch, key):
        first = batch[0]
        if first.get("_inline_recovery"):
            calls.append("recovery")
            paragraph, = first["recovery_context"]["paragraphs"]
            assert [slot["linked"] for slot in paragraph["source_slots"]] == [False, True, True, False]
            return {"translations": [{
                "index": 0,
                "slots": [
                    {"slot_id": 0, "translated_text": "我们现在分析"},
                    {"slot_id": 1, "translated_text": "直接"},
                    {"slot_id": 2, "translated_text": "影响"},
                    {"slot_id": 3, "translated_text": "，测量了 12 个单位后。"},
                ],
            }]}
        calls.append("body")
        return {"blocks": [{
            "index": first["index"],
            "translated_text": (
                "[[N3]]，测量了 12 个单位后[[/N3]][[N0]]现在分析[[/N0]]"
                "[[N1]]直接[[/N1]][[N2]]影响[[/N2]]"
            ),
        }]}

    translated = tr.translate_document(rows, "key", "Impact", sender=sender)
    assert calls == ["body", "recovery"]
    assert tr.status(translated) == "done"
    rendered = html.fragment_fromstring(render(source, translated), create_parent="div")
    paragraph, = rendered.xpath("./p")
    assert paragraph.get("class") == "lead"
    link, = rendered.xpath(".//a")
    emphasis, = rendered.xpath(".//em")
    assert link.attrib == {"href": "/impact", "title": "impact"}
    assert emphasis.get("data-kind") == "term"
    assert "直接" in "".join(link.itertext()) and "影响" in "".join(emphasis.itertext())
    assert render(source, translated) == (
        '<p class="lead">我们现在分析<a href="/impact" title="impact">直接'
        '<em data-kind="term">影响</em></a>，测量了 12 个单位后。</p>'
    )


def test_inline_recovery_is_bounded_for_near_complete_long_checkpoint(config):
    content = "".join(
        "<p>The result links <a href='/x'>details</a> clearly.</p>" for _ in range(138)
    )
    _, rows, _ = prepare(content)
    for row in rows[:120]:
        row["translated_marked"] = tr.SLOT.sub(
            lambda match: f"[[N{match[1]}]]中文[[/N{match[1]}]]", row["marked_source"],
        )
        row["translated_text"] = "中文" * len(tr.SLOT.findall(row["marked_source"]))
    calls = {"body": 0, "recovery": 0}

    def sender(batch, key):
        if batch[0].get("_inline_recovery"):
            calls["recovery"] += 1
            return {"translations": [{
                "index": paragraph["index"],
                "slots": [{"slot_id": slot["slot_id"], "translated_text": "中文"}
                          for slot in paragraph["source_slots"]],
            } for paragraph in batch[0]["recovery_context"]["paragraphs"]]}
        calls["body"] += 1
        return {"blocks": [{
            "index": row["index"],
            "translated_text": "[[N999]]损坏标记[[/N999]]",
        } for row in batch]}

    translated = tr.translate_document(rows, "key", "Long article", sender=sender)
    assert calls["body"] == 1
    assert calls["recovery"] == 1
    assert sum(bool(row.get("translated_marked")) for row in translated) == 138
    assert tr.status(translated) == "done"


def test_translate_one_resumes_near_complete_checkpoint_with_inline_recovery(
    db, config, monkeypatch,
):
    config.translation_prepass_enabled = False
    config.translation_reflect_mode = "off"
    content = "".join(
        '<p>The result links <a href="/details" title="details">details</a> clearly.</p>'
        for _ in range(138)
    )
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key="inline-recovery", title="Impact study",
                      content_html=content, summary="Research summary")
    db.add(article)
    db.flush()
    _, checkpoint, _ = prepare(content)
    for row in checkpoint[:136]:
        row["translated_marked"] = tr.SLOT.sub(
            lambda match: f"[[N{match[1]}]]中文[[/N{match[1]}]]", row["marked_source"],
        )
        row["translated_text"] = tr.SLOT.sub("中文", row["translated_marked"])
    article.translation = {
        "fingerprint": tr.dom_fingerprint(content), "lang": "zh-CN",
        "status": "partial", "blocks": checkpoint,
    }
    db.commit()
    calls = {"title": 0, "body": 0, "recovery": 0}

    def sender(batch, key):
        first = batch[0]
        if first.get("_title_batch"):
            calls["title"] += 1
            return {"titles": [{"index": row["index"], "title_zh": "影响研究"}
                               for row in batch]}
        if first.get("_inline_recovery"):
            calls["recovery"] += 1
            return {"translations": [{
                "index": paragraph["index"],
                "slots": [{"slot_id": slot["slot_id"], "translated_text": "中文"}
                          for slot in paragraph["source_slots"]],
            } for paragraph in first["recovery_context"]["paragraphs"]]}
        calls["body"] += 1
        return {"blocks": [{
            "index": row["index"], "translated_text": "[[N999]]结构损坏[[/N999]]",
        } for row in batch]}

    monkeypatch.setattr(tr, "limited_request", sender)
    assert tr.translate_one(article.id, "key") == "done"
    db.refresh(article)
    assert calls == {"title": 0, "body": 1, "recovery": 1}
    assert article.translation["status"] == "done"
    assert article.content_html_zh.count('href="/details"') == 138
    assert 'title="details"' in article.content_html_zh
    assert tr.dom_fingerprint(article.content_html) == article.translation["fingerprint"]


def test_translate_one_preserves_successes_when_recovery_budget_exhausts_then_resumes(
    db, config, monkeypatch,
):
    config.translation_prepass_enabled = False
    config.translation_reflect_mode = "off"
    content = ('<p>The researchers compare system behavior and record the first result.</p>'
               '<p>Middle <a href="/middle">linked text</a> continues for the research team.</p>'
               '<p>Last <a href="/last">linked text</a> continues with the final result.</p>')
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key="inline-resume", title="Title",
                      content_html=content, summary="Research summary")
    db.add(article)
    db.flush()
    _, checkpoint, _ = prepare(content)
    checkpoint[0]["translated_marked"] = "[[N0]]已完成。[[/N0]]"
    checkpoint[0]["translated_text"] = "已完成。"
    article.translation = {
        "fingerprint": tr.dom_fingerprint(content), "lang": "zh-CN",
        "status": "partial", "blocks": checkpoint,
    }
    db.commit()
    calls = []
    interrupt = True

    def sender(batch, key):
        nonlocal interrupt
        first = batch[0]
        if first.get("_inline_recovery"):
            calls.append("recovery")
            if interrupt:
                interrupt = False
                raise tr.BudgetExceeded()
            pytest.fail("completed source blocks should not request recovery on resume")
        calls.append("body")
        response = []
        for row in batch:
            if row["index"] == 2 and interrupt:
                translated = "[[N999]]damaged[[/N999]]"
            else:
                translated = tr.SLOT.sub(
                    lambda match: f"[[N{match[1]}]]中文[[/N{match[1]}]]", row["source_text"],
                )
            response.append({"index": row["index"], "translated_text": translated})
        return {"blocks": response}

    monkeypatch.setattr(tr, "limited_request", sender)
    assert tr.translate_one(article.id, "key") == "partial"
    db.refresh(article)
    saved = article.translation["blocks"]
    assert article.content_html_zh is None
    assert saved[0]["translated_text"] == "已完成。"
    assert saved[1]["translated_text"] == "中文中文中文"
    assert not saved[2].get("translated_marked")
    assert calls == ["body", "recovery"]

    assert tr.translate_one(article.id, "key") == "done"
    db.refresh(article)
    assert calls == ["body", "recovery", "body"]
    assert article.content_html_zh.count("href=") == 2


@pytest.mark.parametrize("failure", [
    URLError("provider unavailable"),
    TimeoutError("provider timeout"),
    tr.ProviderResponseError("provider refusal"),
])
def test_translate_one_persists_prior_batches_after_terminal_provider_error(
    db, config, monkeypatch, failure,
):
    config.translation_batch_chars = 1000
    config.translation_prepass_enabled = False
    config.translation_reflect_mode = "off"
    paragraph = "The researchers explain how the system works and why its results matter. " * 5
    content = "".join(f"<p>{paragraph}</p>" for _ in range(3))
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key="transport-resume", title="Title",
                      content_html=content, summary="Research summary")
    db.add(article)
    db.commit()
    calls = []
    terminal = True

    def sender(batch, key):
        nonlocal terminal
        calls.append([row["index"] for row in batch])
        if terminal and len(calls) == 2:
            terminal = False
            raise failure
        return _drafts(batch)

    monkeypatch.setattr(tr, "limited_request", sender)
    assert tr.translate_one(article.id, "key") == "partial"
    db.refresh(article)
    saved = article.translation["blocks"]
    assert saved[0].get("translated_marked")
    assert saved[1].get("translated_marked")
    assert not saved[2].get("translated_marked")
    assert calls == [[0, 1], [2]]

    calls.clear()
    assert tr.translate_one(article.id, "key") == "done"
    db.refresh(article)
    assert calls == [[2]]


def test_malformed_singleton_keeps_other_checkpoints_and_restores_link_slots(db, config, monkeypatch):
    paragraph = "The researchers explain how the system works and why its results matter. " * 8
    content = (f"<p>{paragraph}</p>"
               f"<p>{paragraph}<a href='/guide'>version 12</a> remains current.</p>"
               f"<p>{paragraph}</p>")
    _, blocks, _ = prepare(content)
    tr._store_translation(blocks[0], "[[N0]]已保存的段落。[[/N0]]")
    for block in blocks:
        del block["linked_slots"]
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(
        feed_id=feed.id, dedupe_key="malformed-resume", title="Title", content_html=content,
        summary="Research summary",
        translation={"fingerprint": tr.dom_fingerprint(content), "status": "partial", "blocks": blocks},
    )
    db.add(article)
    db.commit()
    config.translation_batch_chars = 1000
    config.translation_prepass_enabled = False
    config.translation_reflect_mode = "off"
    calls = []
    malformed = True

    def dispatch(batch, key):
        row, = batch
        calls.append(row["index"])
        if row["index"] == 1:
            assert row["linked_slots"] == [2]
            if malformed:
                raise tr.MalformedProviderResponse("invalid JSON")
            return {"blocks": [{"index": 1, "translated_text": (
                "[[N1]]研究人员解释了系统原理。[[/N1]]"
                "[[N2]]12 版[[/N2]][[N3]]仍然有效。[[/N3]]"
            )}]}
        return _drafts(batch)

    monkeypatch.setattr(tr, "budgeted_request", dispatch)
    monkeypatch.setattr(tr.time, "sleep", lambda _: None)
    assert tr.translate_one(article.id, "key") == "partial"
    db.refresh(article)
    saved = article.translation["blocks"]
    assert calls == [1, 1, 1, 2]
    assert saved[0]["translated_marked"] == "[[N0]]已保存的段落。[[/N0]]"
    assert saved[2]["translated_marked"]
    assert article.content_html_zh is None

    calls.clear()
    malformed = False
    assert tr.translate_one(article.id, "key") == "done"
    db.refresh(article)
    assert calls == [1]
    assert '<a href="/guide">12 版</a>' in article.content_html_zh
    assert article.translation["blocks"][2]["translated_marked"] == saved[2]["translated_marked"]


@pytest.mark.parametrize("failure", [
    HTTPError("https://gateway.example", 429, "rate limited", None, None),
    TimeoutError("provider timeout"),
    tr.ProviderResponseError("refusal"),
])
def test_provider_failures_never_trigger_inline_recovery(config, monkeypatch, failure):
    _, rows, _ = prepare("<p>Outside <a href='/x'>linked text</a> inside.</p>")
    calls = []
    monkeypatch.setattr(tr.time, "sleep", lambda _: None)

    def sender(batch, key):
        calls.append("recovery" if batch[0].get("_inline_recovery") else "body")
        raise failure

    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    expected_body_calls = 1 if isinstance(failure, tr.ProviderResponseError) else 3
    assert calls == ["body"] * expected_body_calls
    assert "recovery" not in calls
    assert tr.status(translated) == "failed"


def test_mixed_provider_failure_history_disables_structural_recovery(config, monkeypatch):
    _, rows, _ = prepare("<p>Outside <a href='/x'>linked text</a> inside.</p>")
    calls = []
    monkeypatch.setattr(tr.time, "sleep", lambda _: None)

    def sender(batch, key):
        if batch[0].get("_inline_recovery"):
            calls.append("recovery")
            return {"patches": []}
        calls.append("body")
        if len(calls) == 1:
            raise TimeoutError("provider timeout")
        return {"blocks": [{
            "index": batch[0]["index"],
            "translated_text": "[[N99]]结构损坏[[/N99]]",
        }]}

    translated = tr.translate_document(rows, "key", "Title", sender=sender)
    assert calls == ["body", "body", "body"]
    assert tr.status(translated) == "failed"


def test_limited_request_rate_limit_is_not_retried_by_document_harness(config, monkeypatch):
    _, rows, _ = prepare("<p>Outside <a href='/x'>linked text</a> inside.</p>")
    requests = []

    def limited_sender(batch, key):
        requests.append(batch)
        raise HTTPError("https://gateway.example", 429, "rate limited", None, None)

    monkeypatch.setattr(tr, "budgeted_request", limited_sender)
    monkeypatch.setattr(tr, "backoff_sleep", lambda _: None)
    translated = tr.translate_document(rows, "key", "Title", sender=tr.limited_request)
    assert len(requests) == 6
    assert tr.status(translated) == "failed"


@pytest.mark.parametrize("failure", [
    HTTPError("https://gateway.example", 429, "rate limited", None, None),
    TimeoutError("provider timeout"),
])
def test_limited_body_transport_history_fuses_later_structural_recovery(
    config, monkeypatch, failure,
):
    _, rows, _ = prepare("<p>Before <a href='/x'>linked words</a> after.</p>")
    dispatches = []
    monkeypatch.setattr(tr, "backoff_sleep", lambda _: None)

    def budgeted(batch, key):
        first = batch[0]
        dispatches.append("recovery" if first.get("_inline_recovery") else "body")
        if len(dispatches) == 1:
            raise failure
        return {"blocks": [{
            "index": row["index"], "translated_text": "[[N999]]坏标记[[/N999]]",
        } for row in batch]}

    monkeypatch.setattr(tr, "budgeted_request", budgeted)
    translated = tr.translate_document(rows, "key", "Title", sender=tr.limited_request)
    assert dispatches == ["body"] * 4
    assert tr.status(translated) == "failed"


@pytest.mark.parametrize("failure", [
    HTTPError("https://gateway.example", 429, "rate limited", None, None),
    TimeoutError("provider timeout"),
])
def test_limited_recovery_has_one_gated_provider_dispatch(config, monkeypatch, failure):
    _, rows, _ = prepare("<p>Before <a href='/x'>linked words</a> after.</p>")
    dispatches = []
    monkeypatch.setattr(tr, "backoff_sleep", lambda _: None)

    def budgeted(batch, key):
        first = batch[0]
        dispatches.append("recovery" if first.get("_inline_recovery") else "body")
        if first.get("_inline_recovery"):
            raise failure
        return {"blocks": [{
            "index": row["index"], "translated_text": "[[N999]]坏标记[[/N999]]",
        } for row in batch]}

    monkeypatch.setattr(tr, "budgeted_request", budgeted)
    translated = tr.translate_document(rows, "key", "Title", sender=tr.limited_request)
    assert dispatches == ["body", "recovery"]
    assert tr.status(translated) == "failed"


def test_prepass_transport_failure_fuses_later_inline_recovery(config, monkeypatch):
    config.translation_prepass_min_chars = 0
    config.translation_reflect_mode = "off"
    _, rows, _ = prepare("<p>Before <a href='/x'>linked words</a> after.</p>")
    dispatches = []
    monkeypatch.setattr(tr, "backoff_sleep", lambda _: None)

    def budgeted(batch, key):
        first = batch[0]
        kind = "prepass" if first.get("_article_brief") else (
            "recovery" if first.get("_inline_recovery") else "body"
        )
        dispatches.append(kind)
        if kind == "prepass" and dispatches.count("prepass") == 1:
            raise HTTPError("https://gateway.example", 429, "rate limited", None, None)
        if kind == "prepass":
            return {"register_and_tone": "研究稿", "glossary": []}
        if kind == "recovery":
            return {"translations": []}
        return {"blocks": [{
            "index": row["index"], "translated_text": "[[N999]]损坏[[/N999]]",
        } for row in batch]}

    monkeypatch.setattr(tr, "budgeted_request", budgeted)
    translated = tr.translate_document(
        rows, "key", "Title", sender=tr.limited_request, enable_prepass=True,
    )
    assert dispatches == ["prepass", "prepass", "body", "body", "body"]
    assert tr.status(translated) == "failed"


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
def test_translation_rejects_changed_omitted_and_repeated_numbers(config, translation):
    source = "[[N0]]Released in 2025[[/N0]][[N1]]with a 3.2.1 improvement[[/N1]]"
    batch = [{"index": 0, "source_text": source}]
    with pytest.raises(ValueError, match="block numbers changed"):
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


@pytest.mark.parametrize(("stop_reason", "block", "error"), [
    ("max_tokens", {"type": "tool_use", "name": "submit_translations", "input": {}},
     tr.TruncatedProviderResponse),
    ("tool_use", {"type": "tool_use", "name": "submit_translations", "input": "truncated"},
     tr.MalformedProviderResponse),
    ("end_turn", {"type": "text", "text": "{}"}, tr.MalformedProviderResponse),
])
def test_incomplete_anthropic_responses_still_report_usage(
    config, monkeypatch, stop_reason, block, error,
):
    monkeypatch.setattr(tr, "anthropic_credentials", lambda: ("test-key", "https://gateway.example"))
    monkeypatch.setattr(tr, "urlopen", lambda *a, **k: io.BytesIO(json.dumps({
        "stop_reason": stop_reason, "content": [block], "usage": {"output_tokens": 100},
    }).encode()))
    usage = []
    with pytest.raises(error):
        tr.request_batch_haiku([{"index": 0, "source_text": "Hello"}], None, usage.append)
    assert usage == [{"provider": "anthropic", "output_tokens": 100}]


def test_anthropic_refusal_wins_over_tool_data(config, monkeypatch):
    monkeypatch.setattr(tr, "anthropic_credentials", lambda: ("test-key", "https://gateway.example"))
    monkeypatch.setattr(tr, "urlopen", lambda *a, **k: io.BytesIO(json.dumps({
        "stop_reason": "refusal",
        "content": [{"type": "tool_use", "name": "submit_translations",
                     "input": {"blocks": [{"index": 0, "translated_text": "中文"}]}}],
    }).encode()))
    with pytest.raises(tr.ProviderRefusal, match="provider refusal"):
        tr.request_batch_haiku([{"index": 0, "source_text": "Hello"}], None)


def test_explicit_prepass_refusal_stops_document(config):
    _, rows, _ = prepare("<p>The researchers published the results.</p>")
    calls = []

    def sender(batch, key):
        calls.append(batch)
        raise tr.ProviderRefusal("provider refusal")

    translated = tr.translate_document(rows, "key", "Title", sender=sender, enable_prepass=True)
    assert len(calls) == 1 and calls[0][0]["_article_brief"]
    assert tr.status(translated) == "failed"


def test_anthropic_rejects_responses_without_a_matching_tool(config, monkeypatch):
    monkeypatch.setattr(tr, "anthropic_credentials", lambda: ("test-key", "https://gateway.example"))
    monkeypatch.setattr(tr, "urlopen", lambda *a, **k: io.BytesIO(json.dumps({
        "content": [None, {"type": "text", "text": "ignored"},
                    {"type": "tool_use", "name": "unexpected_tool", "input": {}}],
    }).encode()))
    with pytest.raises(tr.MalformedProviderResponse, match="tool envelope"):
        tr.request_batch_haiku([{"index": 0, "source_text": "Hello"}], None)


@pytest.mark.parametrize("stop_reason", ["tool_use", "end_turn", None])
def test_anthropic_preserves_legacy_first_tool_compatibility(config, monkeypatch, stop_reason):
    monkeypatch.setattr(tr, "anthropic_credentials", lambda: ("test-key", "https://gateway.example"))
    response = {"content": [
        None,
        {"type": "text", "text": "ignored"},
        {"type": "tool_use", "name": "other", "input": {}},
        {"type": "tool_use", "name": "submit_translations", "input": {"blocks": ["first"]}},
        {"type": "tool_use", "name": "submit_translations", "input": {"blocks": ["later"]}},
    ]}
    if stop_reason is not None:
        response["stop_reason"] = stop_reason
    monkeypatch.setattr(tr, "urlopen", lambda *a, **k: io.BytesIO(json.dumps(response).encode()))
    assert tr.request_batch_haiku([{"index": 0, "source_text": "Hello"}], None) == {
        "blocks": ["first"],
    }


def test_anthropic_first_matching_tool_with_bad_input_is_malformed(config, monkeypatch):
    monkeypatch.setattr(tr, "anthropic_credentials", lambda: ("test-key", "https://gateway.example"))
    monkeypatch.setattr(tr, "urlopen", lambda *a, **k: io.BytesIO(json.dumps({
        "content": [
            {"type": "tool_use", "name": "submit_translations", "input": "invalid"},
            {"type": "tool_use", "name": "submit_translations", "input": {"blocks": []}},
        ],
    }).encode()))
    with pytest.raises(tr.MalformedProviderResponse, match="invalid provider tool input"):
        tr.request_batch_haiku([{"index": 0, "source_text": "Hello"}], None)


def test_haiku_cli_timeout_is_a_provider_failure(config, monkeypatch):
    import subprocess

    config.haiku_transport = "cli"

    def timeout(*args, **kwargs):
        raise subprocess.TimeoutExpired("claude", 300)

    monkeypatch.setattr(tr.subprocess, "run", timeout)
    with pytest.raises(tr.ProviderResponseError, match="CLI timeout"):
        tr.request_batch_haiku([{"index": 0, "source_text": "Hello"}], "claude-cli")


def test_cli_timeout_does_not_multiply_title_requests(config, monkeypatch):
    config.haiku_transport = "cli"
    calls = []

    def budgeted(batch, key):
        calls.append(batch)
        raise tr.ProviderTimeout("CLI timeout")

    monkeypatch.setattr(tr, "budgeted_request", budgeted)
    monkeypatch.setattr(tr, "backoff_sleep", lambda _: None)
    with pytest.raises(tr.ProviderTimeout, match="CLI timeout"):
        tr.limited_request([{"index": 0, "source_text": "A title", "_title_batch": True}], "claude-cli")
    assert len(calls) == 1


def test_haiku_cli_inline_recovery_uses_plain_structured_slots(config, monkeypatch):
    import subprocess

    config.haiku_transport = "cli"
    recovery_context = {"paragraphs": [{
        "index": 4, "paragraph": "Read <guide> today.",
        "source_slots": [{"slot_id": 2, "source_text": "Read ", "linked": False}],
    }]}
    output = {"translations": [{"index": 4, "slots": [
        {"slot_id": 2, "translated_text": "阅读"},
    ]}]}
    calls = []

    def respond(argv, **kwargs):
        calls.append((argv, kwargs))
        return subprocess.CompletedProcess(
            argv, 0,
            stdout=json.dumps({"result": json.dumps(output, ensure_ascii=False),
                               "stop_reason": "end_turn"}),
        )

    monkeypatch.setattr(tr.subprocess, "run", respond)
    batch = [{"_inline_recovery": True, "recovery_context": recovery_context}]
    assert tr.request_batch_haiku(batch, "claude-cli") == output
    argv, kwargs = calls[0]
    assert "submit_inline_recovery" in argv[argv.index("--system-prompt") + 1]
    assert json.loads(kwargs["input"]) == recovery_context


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
        return io.BytesIO(json.dumps({
            "stop_reason": "tool_use", "content": [{"type": "tool_use", "name": name, "input": {}}],
        }).encode())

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
