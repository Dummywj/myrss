"""Agent-facing validation reports. No model calls, browser actions or database access."""

import hashlib
import json
import secrets
from dataclasses import dataclass
from pathlib import Path

from pydantic import ValidationError

from myrss.agent_contract import BrowserTask, ContractViolation, validate_result


def validation_report(raw: bytes, task: BrowserTask, observed_ids: set[str]) -> dict:
    """Validate exactly these bytes; never echo input content or secrets in errors."""
    base = {"task_id": task.task_id, "candidate_sha256": hashlib.sha256(raw).hexdigest()}
    try:
        result = validate_result(raw, task, observed_ids)
    except ValidationError as exc:
        errors = []
        for error in exc.errors(include_input=False, include_context=False, include_url=False)[:50]:
            path = "$"
            for component in error["loc"]:
                path += f"[{component}]" if isinstance(component, int) else "." + component
            # Pydantic messages for unexpected fields can contain attacker-controlled field names;
            # paths are data, not instructions. Do not include the original input or error context.
            errors.append({"path": path, "code": error["type"], "message": error["msg"]})
    except ContractViolation as exc:
        errors = [{"path": exc.path, "code": exc.code, "message": str(exc)}]
    except (json.JSONDecodeError, UnicodeDecodeError, RecursionError):
        errors = [
            {
                "path": "$",
                "code": "invalid_json",
                "message": "Return one UTF-8 JSON object without code fences or trailing text",
            }
        ]
    else:
        return {
            **base,
            "valid": True,
            "errors": [],
            "next_action": "submit_exact_candidate",
            "result_status": result.status,
            "checked": ["structure", "task_binding", "budgets", "references", "evidence_ids"],
            "content_verification": "not_performed",
        }
    return {
        **base,
        "valid": False,
        "errors": errors,
        "next_action": "revise_and_revalidate",
        "content_verification": "not_performed",
    }


def read_bounded(path, maximum):
    with Path(path).open("rb") as stream:
        content = stream.read(maximum + 1)
    if len(content) > maximum:
        raise ValueError("Validation input file exceeds its size limit")
    return content


@dataclass(frozen=True)
class _ApprovedCandidate:
    reference: str
    raw: bytes
    digest: str


class CandidateReview:
    """Runner-owned review gate; never trust a validation report supplied by the model.

    Browser tools call check() and submit(); only this trusted gate calls accept(). Keep this object
    outside the agent process and enforce time / action budgets in the runner as well.
    """

    def __init__(
        self, task: BrowserTask, observed_ids: set[str], max_attempts: int = 3,
        *, observation_authority: object | None = None,
        candidate_verifier=None,
    ):
        if not 1 <= max_attempts <= 3:
            raise ValueError("Allow between one and three validation attempts")
        self._task = task.model_copy(deep=True)
        self._observed_ids = frozenset(observed_ids)
        self._remaining = max_attempts
        self._approved_candidate = None
        self._submitted = False
        self._observation_authority = observation_authority or object()
        self._candidate_verifier = candidate_verifier

    def append_observations(self, observed_ids: set[str], *, authority: object):
        """Runner capability only: revoke approval without replenishing review attempts."""
        if authority is not self._observation_authority or self._submitted:
            raise PermissionError("Only the active runner can append observations")
        if any(not isinstance(value, str) or not 1 <= len(value) <= 200 for value in observed_ids):
            raise ValueError("Invalid observation identifier")
        self._observed_ids = self._observed_ids.union(observed_ids)
        self._approved_candidate = None

    def check(self, raw: bytes) -> dict:
        self._approved_candidate = None
        if self._submitted or self._remaining == 0:
            return {
                "valid": False,
                "candidate_sha256": None,
                "errors": [
                    {
                        "path": "$",
                        "code": "validation_closed",
                        "message": "Validation attempt budget exhausted or result already submitted",
                    }
                ],
                "next_action": "stop_and_report",
                "attempts_remaining": 0,
                "content_verification": "not_performed",
            }
        self._remaining -= 1
        report = validation_report(raw, self._task, self._observed_ids)
        if report["valid"] and self._candidate_verifier is not None:
            audit = self._candidate_verifier(validate_result(raw, self._task, self._observed_ids))
            report["content_audit"] = audit
            if not audit["matched"]:
                report.update(valid=False, errors=audit["errors"], next_action="revise_and_revalidate")
        if report["valid"]:
            # Each check issues a fresh opaque reference, even for identical bytes.
            # The per-task gate and revocation bind it to this observation generation.
            self._approved_candidate = _ApprovedCandidate(
                secrets.token_hex(32), bytes(raw), report["candidate_sha256"],
            )
            report.update(
                candidate_ref=self._approved_candidate.reference,
                next_action="submit_candidate_ref",
            )
        elif self._remaining == 0:
            report["next_action"] = "stop_and_report"
        return {**report, "attempts_remaining": self._remaining}

    def submit(self, candidate_ref: str):
        """Explicitly select the last approved snapshot; never reconstruct model JSON."""
        approved = self._approved_candidate
        if self._submitted or approved is None or candidate_ref != approved.reference:
            raise ContractViolation(
                "unvalidated_submission", "$", "Submission must reference the last approved candidate"
            )
        return self.accept(approved.raw)

    def accept(self, raw: bytes):
        """Require a prior check of identical bytes and independently revalidate them."""
        approved = self._approved_candidate
        if (
            self._submitted or approved is None
            or approved.digest != hashlib.sha256(raw).hexdigest()
        ):
            raise ContractViolation(
                "unvalidated_submission", "$", "Final output must match the last approved candidate"
            )
        result = validate_result(raw, self._task, self._observed_ids)
        if self._candidate_verifier is not None and not self._candidate_verifier(result)["matched"]:
            raise ContractViolation("content_mismatch", "$", "Candidate must match cited observations")
        self._submitted = True
        self._approved_candidate = None
        return result


def check_files(task_path, observations_path, result_path) -> tuple[dict, int]:
    """CLI / tool adapter: trusted task and observation manifest come from the runner.

    Exit codes: 0 valid candidate (even a valid failure result), 1 revise candidate,
    2 invalid validator context / inaccessible files. Does not create a trusted receipt.
    """
    try:
        task = BrowserTask.model_validate_json(read_bounded(task_path, 131_072))
        manifest = json.loads(read_bounded(observations_path, 1_048_576))
        if (
            not isinstance(manifest, dict)
            or set(manifest) != {"task_id", "observed_ids"}
            or manifest["task_id"] != task.task_id
            or not isinstance(manifest["observed_ids"], list)
            or len(manifest["observed_ids"]) > 10_000
            or any(
                not isinstance(x, str) or not 1 <= len(x) <= 200 for x in manifest["observed_ids"]
            )
        ):
            raise ValueError("Invalid observation manifest")
        # Read only one byte over the budget: no need to load arbitrarily large results.
        with Path(result_path).open("rb") as stream:
            raw = stream.read(task.policy.max_output_bytes + 1)
        if len(raw) > task.policy.max_output_bytes:
            return {
                "task_id": task.task_id,
                "candidate_sha256": None,
                "valid": False,
                "errors": [
                    {
                        "path": "$",
                        "code": "output_too_large",
                        "message": "Reduce candidate size to the task byte budget",
                    }
                ],
                "next_action": "revise_and_revalidate",
                "content_verification": "not_performed",
            }, 1
        report = validation_report(raw, task, set(manifest["observed_ids"]))
        return report, 0 if report["valid"] else 1
    except (OSError, ValueError, RecursionError):
        # Bad paths / trusted context are not problems the agent should invent data to repair.
        return {
            "valid": False,
            "candidate_sha256": None,
            "errors": [
                {
                    "path": "$",
                    "code": "validation_context_error",
                    "message": "Task, observation manifest or candidate file is unavailable or invalid",
                }
            ],
            "next_action": "stop_and_report",
            "content_verification": "not_performed",
        }, 2


def main():
    import argparse

    parser = argparse.ArgumentParser(
        description="Check a browser-agent candidate before submission"
    )
    parser.add_argument("--task", required=True)
    parser.add_argument("--observations", required=True)
    parser.add_argument("--result", required=True)
    args = parser.parse_args()
    report, code = check_files(args.task, args.observations, args.result)
    print(json.dumps(report, ensure_ascii=False))
    raise SystemExit(code)


if __name__ == "__main__":
    main()
