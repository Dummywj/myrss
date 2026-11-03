import json
from pathlib import Path

import pytest

from myrss.agent_contract import (
    ContractViolation,
    FeedTarget,
    build_feed_tasks,
    validate_feed_result,
)

ROOT = Path(__file__).resolve().parents[1]


def setup_task():
    target = FeedTarget(platform="zhihu", creator_id="user-1", url="https://www.zhihu.com/people/user-1")
    return build_feed_tasks("collect", [target], since="2026-01-01T00:00:00+08:00", known_urls=["https://example.com/old"], known_item_ids=["old"], limits={"max_items": 4, "max_pages": 2, "timeout_seconds": 30})[0]


def payload(task):
    return {"schema_version": "1.0", "task_id": task.task_id, "status": "ok", "reason": "扫描完成", "stop_reason": "end_of_list", "pages_visited": 1, "items": [{"title": "新内容", "published_at": "2026-01-02T10:00:00+08:00", "author": "作者", "summary": "简介", "url": "https://example.com/new", "platform_item_id": "new", "content_type": "article"}]}


def test_builder_splits_multi_creator():
    targets = [FeedTarget(platform="zhihu", creator_id=f"u{i}", url=f"https://www.zhihu.com/people/u{i}") for i in range(2)]
    tasks = build_feed_tasks("x", targets)
    assert len(tasks) == 2 and tasks[0].target != tasks[1].target


def test_feed_result_accepts_valid_and_rejects_old_or_known():
    task = setup_task()
    assert len(validate_feed_result(json.dumps(payload(task)).encode(), task).items) == 1
    for key, value in [("published_at", "2026-01-01T00:00:00+08:00"), ("url", "https://example.com/old"), ("platform_item_id", "old")]:
        candidate = payload(task)
        candidate["items"][0][key] = value
        with pytest.raises(ContractViolation):
            validate_feed_result(json.dumps(candidate).encode(), task)


def test_single_target_task_and_schemas():
    task = setup_task()
    assert isinstance(task.target, FeedTarget)
    for name, model in [("task", type(task)), ("result", __import__("myrss.agent_contract", fromlist=["FeedResult"]).FeedResult)]:
        schema = json.loads((ROOT / f"contracts/browser-feed-{name}.schema.json").read_text())
        assert schema.pop("$schema") == "https://json-schema.org/draft/2020-12/schema"
        assert schema == model.model_json_schema()
