import hashlib
import json
import subprocess
import sys
from dataclasses import replace
from pathlib import Path

import pytest

from myrss.agent_contract import BrowserTask, ContractViolation
from myrss.agent_validation import CandidateReview, check_files, validation_report

ROOT = Path(__file__).resolve().parents[1]


@pytest.fixture
def sample():
    task = BrowserTask.model_validate_json((ROOT / "examples/browser-agent-task.json").read_bytes())
    raw = (ROOT / "examples/browser-agent-result.json").read_bytes()
    return task, raw


def test_active_check_repair_and_submit(sample):
    task, raw = sample
    gate = CandidateReview(task, {"obs_001"})
    with pytest.raises(ContractViolation, match="last approved"):
        gate.accept(raw)
    invalid = json.loads(raw)
    del invalid["assets"][0]["url"]
    report = gate.check(json.dumps(invalid).encode())
    assert report["valid"] is False
    assert report["errors"][0]["path"] == "$.assets[0].url"
    assert report["next_action"] == "revise_and_revalidate"
    assert report["attempts_remaining"] == 2
    corrected = gate.check(raw)
    assert corrected["valid"] is True
    assert corrected["content_verification"] == "not_performed"
    assert gate.accept(raw).task_id == task.task_id
    with pytest.raises(ContractViolation):
        gate.accept(raw)


def test_changed_bytes_need_another_check(sample):
    task, raw = sample
    gate = CandidateReview(task, {"obs_001"})
    assert gate.check(raw)["valid"]
    # Even whitespace changes invalidate the recorded hash.
    with pytest.raises(ContractViolation):
        gate.accept(raw + b"\n")
    assert gate.check(raw + b"\n")["valid"]
    gate.accept(raw + b"\n")


def test_reference_submits_retained_bytes_through_accept(sample, monkeypatch):
    task, raw = sample
    gate = CandidateReview(task, {"obs_001"})
    accepted = []
    original = gate.accept

    def accept(value):
        accepted.append(value)
        return original(value)

    monkeypatch.setattr(gate, "accept", accept)
    report = gate.check(raw)
    assert report["next_action"] == "submit_candidate_ref"
    assert gate.submit(report["candidate_ref"]).items[0].title
    assert accepted == [raw]
    with pytest.raises(ContractViolation):
        gate.submit(report["candidate_ref"])


@pytest.mark.parametrize("invalidated_by", ["new_check", "bad_check", "observation", "exhausted"])
def test_old_reference_is_revoked(sample, invalidated_by):
    task, raw = sample
    authority = object()
    gate = CandidateReview(task, {"obs_001"}, observation_authority=authority)
    reference = gate.check(raw)["candidate_ref"]
    if invalidated_by == "observation":
        gate.append_observations({"obs_002"}, authority=authority)
    elif invalidated_by == "exhausted":
        for _ in range(3):
            gate.check(raw)
    else:
        gate.check(raw if invalidated_by == "new_check" else b"bad")
    with pytest.raises(ContractViolation):
        gate.submit(reference)


def test_reference_is_bound_to_review_task_and_not_digest(sample):
    task, raw = sample
    gate = CandidateReview(task, {"obs_001"})
    report = gate.check(raw)
    other = CandidateReview(task, {"obs_001"})
    other_report = other.check(raw)
    assert other_report["candidate_ref"] != report["candidate_ref"]
    for reference in [report["candidate_sha256"], other_report["candidate_ref"], "f" * 64, None]:
        with pytest.raises(ContractViolation):
            gate.submit(reference)
    foreign_task = task.model_copy(update={"task_id": "other_task"}, deep=True)
    value = json.loads(raw)
    value["task_id"] = foreign_task.task_id
    foreign = CandidateReview(foreign_task, {"obs_001"})
    foreign_reference = foreign.check(json.dumps(value).encode())["candidate_ref"]
    with pytest.raises(ContractViolation):
        gate.submit(foreign_reference)
    with pytest.raises(ContractViolation):
        CandidateReview(task, {"obs_001"}).submit(report["candidate_ref"])
    assert gate.submit(report["candidate_ref"]).task_id == task.task_id


def test_third_check_can_submit_but_fourth_revokes(sample):
    task, raw = sample
    gate = CandidateReview(task, {"obs_001"})
    gate.check(b"bad")
    gate.check(b"bad")
    report = gate.check(raw)
    assert report["attempts_remaining"] == 0
    assert gate.submit(report["candidate_ref"]).status == "succeeded"
    assert gate.check(raw)["next_action"] == "stop_and_report"


@pytest.mark.parametrize("corruption", ["bytes", "evidence", "structure", "task"])
def test_submit_rechecks_snapshot_digest_and_contract(sample, corruption):
    task, raw = sample
    gate = CandidateReview(task, {"obs_001"})
    reference = gate.check(raw)["candidate_ref"]
    if corruption == "evidence":
        gate._observed_ids = frozenset()  # Fault injection: independently recheck references.
    elif corruption == "task":
        gate._task.task_id = "changed_trusted_task"
    else:
        changed = raw + b"\n" if corruption == "bytes" else b"{}"
        gate._approved_candidate = replace(
            gate._approved_candidate, raw=changed,
            digest=(hashlib.sha256(changed).hexdigest() if corruption == "structure"
                    else gate._approved_candidate.digest),
        )
    with pytest.raises(ValueError):
        gate.submit(reference)


def test_failed_recheck_revokes_prior_approval(sample):
    task, raw = sample
    gate = CandidateReview(task, {"obs_001"})
    assert gate.check(raw)["valid"]
    assert not gate.check(b"bad")["valid"]
    with pytest.raises(ContractViolation):
        gate.accept(raw)


def test_attempt_limit_and_trusted_context(sample):
    task, raw = sample
    gate = CandidateReview(task, set())
    # Agent must not replace the trusted manifest to invent evidence.
    for remaining in [2, 1, 0]:
        report = gate.check(raw)
        assert not report["valid"] and report["attempts_remaining"] == remaining
    assert report["next_action"] == "stop_and_report"
    assert not gate.check(raw)["valid"]
    with pytest.raises(ContractViolation):
        gate.accept(raw)


def test_error_reports_without_echoing_input(sample):
    task, raw = sample
    invalid = json.loads(raw)
    invalid["assets"][0]["url"] = "https://name:private-secret@example.com/"
    report = validation_report(json.dumps(invalid).encode(), task, {"obs_001"})
    assert not report["valid"]
    assert "private-secret" not in json.dumps(report)
    assert report["errors"][0]["path"] == "$.assets[0].url"
    invalid["assets"][0]["url"] = "https://example.com/image.jpg"
    invalid["items"][0]["evidence_ids"] = ["made-up"]
    report = validation_report(json.dumps(invalid).encode(), task, {"obs_001"})
    assert report["errors"][0]["code"] == "unknown_evidence"
    assert report["errors"][0]["path"] == "$.items[0].evidence_ids"


@pytest.mark.parametrize(
    "raw", [b"```json\n{}\n```", b"{", b"\xff", b'{"a":1,"a":2}', b"NaN", b"[]"]
)
def test_bad_json_reports_can_be_repaired(sample, raw):
    task, valid = sample
    gate = CandidateReview(task, {"obs_001"})
    assert gate.check(raw)["next_action"] == "revise_and_revalidate"
    assert gate.check(valid)["valid"]
    gate.accept(valid)


def test_valid_failure_does_not_mean_success(sample):
    task, raw = sample
    value = json.loads(raw)
    value.update(
        status="failed",
        stop_reason="tool_error",
        items=[],
        assets=[],
        issues=[{"code": "tool_error", "message": "Browser unavailable", "item_id": None}],
    )
    report = validation_report(json.dumps(value).encode(), task, {"obs_001"})
    assert report["valid"] and report["result_status"] == "failed"


def test_cli_repair_exit_codes(tmp_path):
    task = ROOT / "examples/browser-agent-task.json"
    observations = ROOT / "examples/browser-agent-observations.json"
    candidate = tmp_path / "candidate.json"
    candidate.write_text("{}")
    command = [
        sys.executable,
        "-m",
        "myrss.agent_validation",
        "--task",
        str(task),
        "--observations",
        str(observations),
        "--result",
        str(candidate),
    ]
    first = subprocess.run(command, capture_output=True, text=True)
    assert first.returncode == 1 and first.stderr == ""
    assert not json.loads(first.stdout)["valid"]
    candidate.write_bytes((ROOT / "examples/browser-agent-result.json").read_bytes())
    second = subprocess.run(command, capture_output=True, text=True)
    assert second.returncode == 0 and json.loads(second.stdout)["valid"]
    broken_context = tmp_path / "observations.json"
    broken_context.write_text('{"task_id":"wrong", "observed_ids":["obs_001"]}')
    report, code = check_files(task, broken_context, candidate)
    assert code == 2 and report["next_action"] == "stop_and_report"
    report, code = check_files(task, observations, tmp_path / "missing")
    assert code == 2


def test_oversized_candidate_is_bounded(sample, tmp_path):
    task, raw = sample
    task.policy.max_output_bytes = 1024
    task_path = tmp_path / "task.json"
    task_path.write_text(task.model_dump_json())
    candidate = tmp_path / "large.json"
    candidate.write_bytes(b"x" * 2048)
    report, code = check_files(
        task_path, ROOT / "examples/browser-agent-observations.json", candidate
    )
    assert code == 1 and report["candidate_sha256"] is None
    assert report["errors"][0]["code"] == "output_too_large"
