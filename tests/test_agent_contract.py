import copy
import json
from pathlib import Path

import pytest
from pydantic import ValidationError

from myrss.agent_contract import BrowserResult, BrowserTask, validate_result

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture
def messages():
    task = BrowserTask.model_validate_json((ROOT / "examples/browser-agent-task.json").read_bytes())
    result = json.loads((ROOT / "examples/browser-agent-result.json").read_bytes())
    return task, result


def validate(task, result, observations=None):
    return validate_result(
        json.dumps(result, ensure_ascii=False).encode(),
        task,
        {"obs_001"} if observations is None else observations,
    )


def test_text_and_image_order(messages):
    task, result = messages
    parsed = validate(task, result)
    assert [b.type for b in parsed.items[0].blocks] == ["text", "media", "text"]
    assert parsed.items[0].plain_text() == "这是页面中读取到的第一段正文。\n\n这是图片后面的正文。"
    assert parsed.assets[0].width is None


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("task_id", "wrong"),
        ("target_url", "https://other.example/"),
        ("final_url", "https://other.example/"),
        ("schema_version", "2.0"),
        ("status", "unknown"),
        ("cookie", "secret"),
    ],
)
def test_rejects_wrong_envelope(messages, field, value):
    task, result = messages
    result[field] = value
    with pytest.raises(ValueError):
        validate(task, result)


@pytest.mark.parametrize(
    "url",
    [
        "file:///etc/passwd",
        "data:image/png;base64,123",
        "http://127.0.0.1/x",
        "http://169.254.169.254/latest",
        "https://user:pass@example.com/",
        "/relative",
        "https://example.com:8080/",
    ],
)
def test_disallowed_asset_urls(messages, url):
    task, result = messages
    result["assets"][0]["url"] = url
    with pytest.raises(ValidationError):
        validate(task, result)


def test_missing_and_unused_media(messages):
    task, result = messages
    result["items"][0]["blocks"][1]["asset_id"] = "missing"
    with pytest.raises(ValueError):
        validate(task, result)
    result["items"][0]["blocks"].pop(1)
    with pytest.raises(ValueError):
        validate(task, result)


def test_evidence_must_be_recorded(messages):
    task, result = messages
    with pytest.raises(ValueError, match="evidence"):
        validate(task, result, set())
    result["items"][0]["evidence_ids"] = ["invented"]
    with pytest.raises(ValueError, match="observation"):
        validate(task, result)


def test_list_summary_is_not_detail_full_text(messages):
    task, result = messages
    result["items"][0]["content_extent"] = "summary"
    with pytest.raises(ValueError):
        validate(task, result)
    result["page_type"] = "list"
    validate(task, result)
    result["items"][0]["content_extent"] = "none"
    with pytest.raises(ValueError):
        validate(task, result)
    result["items"][0]["blocks"] = []
    result["assets"] = []
    validate(task, result)


def test_partial_and_login_results(messages):
    task, result = messages
    result["status"] = "partial"
    result["stop_reason"] = "budget_exceeded"
    with pytest.raises(ValueError):
        validate(task, result)
    result["issues"] = [{"code": "budget_exceeded", "message": "达到滚动上限", "item_id": None}]
    validate(task, result)
    result["status"] = "requires_login"
    result["stop_reason"] = "login_required"
    result["items"], result["assets"] = [], []
    result["issues"] = [
        {"code": "login_required", "message": "请在 Chrome 中重新登录", "item_id": None}
    ]
    validate(task, result)


def test_budgets_and_duplicate_ids(messages):
    task, result = messages
    task.policy.max_output_bytes = 1024
    result["items"][0]["blocks"][0]["text"] = "x" * 2000
    with pytest.raises(ValueError, match="byte budget"):
        validate(task, result)
    task.policy.max_output_bytes = 2097152
    task.policy.max_items = 1
    second = copy.deepcopy(result["items"][0])
    second["id"] = "item_2"
    result["items"].append(second)
    with pytest.raises(ValueError, match="item limit"):
        validate(task, result)
    second["id"] = "item_1"
    with pytest.raises(ValueError, match="unique"):
        validate(task, result)


def test_rejects_code_fences_and_duplicate_json_keys(messages):
    task, result = messages
    raw = json.dumps(result).encode()
    with pytest.raises(ValueError):
        validate_result(b"```json\n" + raw + b"\n```", task, {"obs_001"})
    with pytest.raises(ValueError, match="Duplicate"):
        validate_result(b'{"task_id":"one","task_id":"two"}', task, {"obs_001"})


def test_default_port_equivalent_origin(messages):
    task, result = messages
    result["final_url"] = "https://EXAMPLE.com:443/posts/1"
    validate(task, result)


def test_publication_time_requires_explicit_timezone(messages):
    task, result = messages
    for value in [1760000000, "2026-11-02T10:00:00"]:
        result["items"][0]["published_at"] = value
        with pytest.raises(ValueError):
            validate(task, result)
    result["items"][0]["published_at"] = "2026-11-02T10:00:00+08:00"
    validate(task, result)


def test_schemas_match_models():
    for name, model in [("task", BrowserTask), ("result", BrowserResult)]:
        schema = json.loads((ROOT / f"contracts/browser-agent-{name}.schema.json").read_text())
        assert schema.pop("$schema") == "https://json-schema.org/draft/2020-12/schema"
        assert schema == model.model_json_schema()
