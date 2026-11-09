"""Independent scorer regression checks; no model or browser endpoints."""

import importlib.util
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location(
    "model_eval_runner", ROOT / "scripts/model_eval/run.py"
)
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)
CASES = json.loads((ROOT / "tests/fixtures/model_eval/cases.json").read_text())


def response(case):
    return dict(
        schema_version="1.0",
        task_id=case["id"],
        status="ok",
        reason="",
        stop_reason=case["expected_stop"],
        pages_visited=case["expected_pages"],
        items=case["expected_items"],
    )


def test_oracle_pass_and_missing_items_reduce_all_field_scores():
    case = CASES[2]
    raw = response(case)
    result = runner.score(case, json.dumps(raw))
    assert result["valid"] and result["recall_hits"] == 2
    assert all(n == 2 for n in result["field_hits"].values())
    raw["items"] = raw["items"][:1]
    result = runner.score(case, json.dumps(raw))
    assert result["recall_hits"] == 1 and result["field_denominator"] == 2
    assert all(n == 1 for n in result["field_hits"].values())


def test_exact_since_equality_rejected_and_wrong_task_rejected():
    case = CASES[2]
    raw = response(case)
    raw["items"] = [dict(raw["items"][0], published_at=case["task"]["since"])]
    result = runner.score(case, json.dumps(raw))
    assert not result["valid"] and not result["boundary_compliant"]
    raw = response(case)
    raw["task_id"] = "other-task"
    assert not runner.score(case, json.dumps(raw))["valid"]


def test_semantic_field_accuracy_independent_of_contract():
    case = CASES[2]
    raw = json.loads(json.dumps(response(case)))
    raw["items"][0]["author"] = "wrong author"
    result = runner.score(case, json.dumps(raw))
    assert result["valid"] and result["field_hits"]["author"] == 1
    assert result["field_hits"]["title"] == 2


def test_two_pages_and_boundary_are_present_for_all_creators():
    synthetic = [c for c in CASES if not c["id"].endswith("-http")]
    assert len(synthetic) == 5
    assert all(len(c["pages"]) == 2 and c["pages"][0]["has_next"] for c in synthetic)
    assert sum(c["task"]["since"] is not None for c in synthetic) == 3
    assert len([c for c in CASES if c["id"].endswith("-http")]) == 5


def test_extra_fields_fail_contract_but_preserve_semantic_score():
    case = CASES[2]
    raw = json.loads(json.dumps(response(case)))
    raw["items"][0]["extra"] = "not in schema"
    result = runner.score(case, json.dumps(raw))
    assert not result["valid"]
    assert result["recall_hits"] == 2 and result["field_hits"]["title"] == 2


def test_recording_hashes_and_frozen_contract_are_reproducible():
    import hashlib

    fixtures = ROOT / "tests/fixtures/model_eval"
    protocol = json.loads((fixtures / "protocol.json").read_text())
    assert (
        hashlib.sha256((fixtures / "cases.json").read_bytes()).hexdigest()
        == protocol["cases_sha256"]
    )
    assert (
        hashlib.sha256(
            (ROOT / "scripts/model_eval/feed_contract_snapshot.py").read_bytes()
        ).hexdigest()
        == protocol["contract_sha256"]
    )
    for directory in ["raw", "pages"]:
        for record in json.loads((fixtures / directory / "manifest.json").read_text()):
            body = (fixtures / directory / (record["creator"] + ".body")).read_bytes()
            assert hashlib.sha256(body).hexdigest() == record["sha256"]
