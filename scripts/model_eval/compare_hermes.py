"""Score Hermes runs like summarize.py and compare them with the stored Pi+DeepSeek rows."""

import json
import re
from collections import defaultdict

from run import ROOT, score
from summarize import aggregate

OUT = ROOT / "tests/fixtures/model_eval"
MODEL = "deepseek-v4-pro"


def post(p, case):
    row = json.loads(p.read_text())
    raw = (p.parent / "candidate.txt").read_text()
    row.update(score(case, raw))
    fenced = re.fullmatch(r"```(?:json)?\s*\n([\s\S]*?)\n```", raw.strip())
    diag = score(case, fenced.group(1) if fenced else raw)
    row["format_diagnostic"] = {
        "recall_hits": diag["recall_hits"],
        "field_hits": diag["field_hits"],
        "fence_removed": bool(fenced),
    }
    calls = [json.loads(s) for s in (p.parent / "tools.jsonl").read_text().splitlines()]
    reads = {c["page"] for c in calls if c["name"] == "opencli_read_page" and not c["error"]}
    row["actual_pages_correct"] = reads == set(range(1, case["expected_pages"] + 1))
    if case["task"]["since"]:
        row["boundary_compliant"] = (
            row["boundary_compliant"] is True and row["actual_pages_correct"]
        )
    row["loop"] = len(calls) > 12 or any(
        sum(c["name"] == o["name"] and c["page"] == o["page"] for o in calls) > 3 for c in calls
    )
    if row["scope"] == "http":
        expected = "blocked_captcha" if case["pages"][0]["http_status"] == "412" else "ok"
        row["http_expected_status_pass"] = (
            row.get("status") == expected and row.get("returned_count") == 0
        )
    p.write_text(json.dumps(row, ensure_ascii=False, indent=2) + "\n")
    return row


def loose(case, raw):
    a, b = raw.find("{"), raw.rfind("}")
    d = score(case, raw[a : b + 1] if 0 <= a < b else raw)
    return {"valid": d["valid"], "recall_hits": d["recall_hits"], "field_hits": d["field_hits"]}


def main():
    cases = {c["id"]: c for c in json.loads((OUT / "cases.json").read_text())}
    hermes = [
        post(p, cases[json.loads(p.read_text())["case"]])
        for p in sorted((OUT / "results-hermes").glob("*/metrics.json"))
    ]
    pi = [
        json.loads(p.read_text()) for p in sorted((OUT / "results").glob(f"{MODEL}-*/metrics.json"))
    ]
    for rows in (hermes, pi):
        for r in rows:
            r["loose"] = loose(
                cases[r["case"]],
                (
                    OUT
                    / ("results-hermes" if r.get("framework") else "results")
                    / f"{'hermes-' if r.get('framework') else ''}{MODEL}-{r['case']}-r{r['rep']}"
                    / "candidate.txt"
                ).read_text(),
            )
    summary = {}
    for name, rows in [("pi", pi), ("hermes", hermes)]:
        summary[name] = {"all": aggregate(rows)}
        for scope in ("synthetic", "http"):
            summary[name][scope] = aggregate([r for r in rows if r["scope"] == scope])
        summary[name]["loose_valid"] = sum(r["loose"]["valid"] for r in rows)
        summary[name]["loose_recall"] = sum(r["loose"]["recall_hits"] for r in rows)
        summary[name]["prose_prefixed"] = sum(
            not (
                OUT
                / ("results-hermes" if name == "hermes" else "results")
                / f"{'hermes-' if name == 'hermes' else ''}{MODEL}-{r['case']}-r{r['rep']}"
                / "candidate.txt"
            )
            .read_text()
            .lstrip()
            .startswith("{")
            for r in rows
        )
        by_case = defaultdict(list)
        for r in rows:
            by_case[r["case"]].append(r)
        summary[name]["by_case"] = {
            c: {
                "pass": sum(r["valid"] for r in g),
                "recall": f"{sum(r['recall_hits'] for r in g)}/{sum(r['expected_count'] for r in g)}",
                "latency_mean_s": round(sum(r["latency_s"] for r in g) / len(g), 2),
            }
            for c, g in sorted(by_case.items())
        }
        summary[name]["failures"] = [
            f"{r['case']}-r{r['rep']}: {(r.get('validation_error') or '')[:120]}"
            for r in rows
            if not r["valid"]
        ]
    (OUT / "hermes-vs-pi-summary.json").write_text(
        json.dumps(summary, ensure_ascii=False, indent=2) + "\n"
    )
    print(json.dumps(summary, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
