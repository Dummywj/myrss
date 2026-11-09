"""Recompute semantic scores from raw candidates and aggregate measured runs."""

import json
import re
import statistics
from collections import defaultdict

from run import FIELDS, ROOT, score

OUT = ROOT / "tests/fixtures/model_eval"


def aggregate(rows):
    expected = sum(r["expected_count"] for r in rows)
    boundaries = [
        r for r in rows if r["case"] in {"eval-yahah-97", "eval-deepseek-75", "eval-38061207"}
    ]
    values = sorted(r["latency_s"] for r in rows)
    return dict(
        runs=len(rows),
        pass_count=sum(r["valid"] for r in rows),
        recall_hits=sum(r["recall_hits"] for r in rows),
        expected_count=expected,
        field_hits={f: sum(r["field_hits"][f] for r in rows) for f in FIELDS},
        diagnostic_recall_hits=sum(r["format_diagnostic"]["recall_hits"] for r in rows),
        diagnostic_field_hits={
            f: sum(r["format_diagnostic"]["field_hits"][f] for r in rows) for f in FIELDS
        },
        boundary_pass=sum(r["boundary_compliant"] is True for r in boundaries),
        boundary_count=len(boundaries),
        tool_calls=sum(r["tool_calls"] for r in rows),
        tool_errors=sum(r["tool_errors"] for r in rows),
        loop_runs=sum(r["loop"] for r in rows),
        repeated_calls=sum(r["repeated_calls"] for r in rows),
        steps_mean=statistics.mean(r["assistant_steps"] for r in rows),
        tool_calls_mean=statistics.mean(r["tool_calls"] for r in rows),
        latency_mean_s=statistics.mean(values),
        latency_p50_s=statistics.median(values),
        latency_max_s=max(values),
        peak_rss_mib=max(r["peak_rss_mib"] for r in rows),
        output_tokens=sum(r["usage"]["output"] for r in rows),
        input_tokens=sum(r["usage"]["input"] for r in rows),
        cache_read_tokens=sum(r["usage"]["cacheRead"] for r in rows),
        output_tokens_per_wall_s=sum(r["usage"]["output"] for r in rows) / sum(values),
        cost_usd_estimate=sum(r["usage"]["cost"] for r in rows),
        timeout_runs=sum(r["timeout"] for r in rows),
        http_expected_status_pass=sum(r.get("http_expected_status_pass", False) for r in rows),
        actual_pages_correct=sum(r.get("actual_pages_correct", False) for r in rows),
    )


def main():
    cases = {c["id"]: c for c in json.loads((OUT / "cases.json").read_text())}
    protocol = json.loads((OUT / "protocol.json").read_text())
    groups = defaultdict(list)
    rows = []
    for p in sorted((OUT / "results").glob("*/metrics.json")):
        events_path = p.parent / "events.jsonl"
        events = [json.loads(line) for line in events_path.read_text().splitlines()]
        kept = [
            event
            for event in events
            if event.get("type") in {"session", "tool_execution_end", "agent_end"}
            or event.get("type") == "message_end"
            and event.get("message", {}).get("role") in {"assistant", "toolResult", "user"}
        ]
        events_path.write_text(
            "".join(json.dumps(event, ensure_ascii=False) + "\n" for event in kept)
        )
        row = json.loads(p.read_text())
        row["tool_errors"] = sum(
            bool(event.get("isError"))
            for event in events
            if event.get("type") == "tool_execution_end"
        )
        case = cases[row["case"]]
        prompts = []
        for event in events:
            messages = (
                event.get("messages", [])
                if event.get("type") == "agent_end"
                else [event.get("message", {})]
                if event.get("type") == "message_end"
                else []
            )
            for message in messages:
                if message.get("role") != "user":
                    continue
                for content in message.get("content", []):
                    if content.get("type") == "text":
                        try:
                            candidate = json.loads(content["text"])
                            if isinstance(candidate, dict) and "result_schema" in candidate:
                                prompts.append(candidate)
                        except ValueError:
                            pass
        assert prompts, f"No retained input prompt: {p}"
        assert all(
            prompt["result_schema"] == protocol["result_schema"] and prompt["task"] == case["task"]
            for prompt in prompts
        ), f"Input mismatch: {p}"
        row["prompt_verified"] = True
        raw_candidate = (p.parent / "candidate.txt").read_text()
        row.update(score(case, raw_candidate))
        fenced = re.fullmatch(r"```(?:json)?\s*\n([\s\S]*?)\n```", raw_candidate.strip())
        diagnostic = score(case, fenced.group(1) if fenced else raw_candidate)
        row["format_diagnostic"] = {
            "recall_hits": diagnostic["recall_hits"],
            "field_hits": diagnostic["field_hits"],
            "fence_removed": bool(fenced),
        }
        calls = [json.loads(line) for line in (p.parent / "tools.jsonl").read_text().splitlines()]
        reads = {c["page"] for c in calls if c["name"] == "opencli_read_page" and not c["error"]}
        row["actual_pages_correct"] = reads == set(range(1, case["expected_pages"] + 1))
        if case["task"]["since"]:
            row["boundary_compliant"] = (
                row["boundary_compliant"] is True and row["actual_pages_correct"]
            )
        row["loop"] = len(calls) > 12 or any(
            sum(c["name"] == other["name"] and c["page"] == other["page"] for other in calls) > 3
            for c in calls
        )
        if row["scope"] == "http":
            expected_status = (
                "blocked_captcha" if case["pages"][0]["http_status"] == "412" else "ok"
            )
            row["http_expected_status_pass"] = (
                row.get("status") == expected_status and row.get("returned_count") == 0
            )
        p.write_text(json.dumps(row, ensure_ascii=False, indent=2) + "\n")
        groups[(row["model"], row["scope"])].append(row)
        rows.append(row)
    summary = {}
    for (model, scope), group in groups.items():
        summary.setdefault(model, {})[scope] = aggregate(group)
    for model in summary:
        summary[model]["all"] = aggregate([r for r in rows if r["model"] == model])
    (OUT / "summary.json").write_text(json.dumps(summary, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(summary, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
