"""Rescore raw bytes against the shared working tree after the frozen comparison."""

import hashlib
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from myrss.agent_contract import FeedTask, validate_feed_result  # noqa: E402


def main():
    fixtures = ROOT / "tests/fixtures/model_eval"
    cases = {case["id"]: case for case in json.loads((fixtures / "cases.json").read_text())}
    counts = {}
    differences = []
    for path in sorted((fixtures / "results").glob("*/metrics.json")):
        row = json.loads(path.read_text())
        current_valid = False
        try:
            validate_feed_result(
                (path.parent / "candidate.txt").read_bytes(),
                FeedTask.model_validate(cases[row["case"]]["task"]),
            )
            current_valid = True
        except Exception:
            pass
        group = counts.setdefault(row["model"], {"runs": 0, "current_pass": 0, "frozen_pass": 0})
        group["runs"] += 1
        group["current_pass"] += current_valid
        group["frozen_pass"] += row["valid"]
        if current_valid != row["valid"]:
            differences.append(
                dict(run=path.parent.name, current=current_valid, frozen=row["valid"])
            )
    result = dict(
        checked_head=subprocess.check_output(
            ["git", "rev-parse", "HEAD"], cwd=ROOT, text=True
        ).strip(),
        current_contract_sha256=hashlib.sha256(
            (ROOT / "myrss/agent_contract.py").read_bytes()
        ).hexdigest(),
        counts=counts,
        differences=differences,
    )
    (fixtures / "current-compatibility.json").write_text(json.dumps(result, indent=2) + "\n")
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
