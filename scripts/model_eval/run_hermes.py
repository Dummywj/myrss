"""Run isolated Hermes Agent fixture sessions with the same mock tools, task and scorer as run.py.

Driver mode spawns one worker process per (case, rep) so timeouts and state stay isolated.
Run with the Hermes venv python. The DeepSeek key is read from Pi's auth file inside the worker
and is never printed or written.
"""

import argparse
import hashlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
sys.path.insert(0, str(Path(__file__).resolve().parent))
HERMES_SRC = Path(os.environ.get("HERMES_SRC", Path.home() / ".local/share/hermes-eval/src"))
HERMES_HOME = Path(os.environ.get("HERMES_HOME", Path.home() / ".local/share/hermes-eval/home"))

from feed_contract_snapshot import FeedResult  # noqa: E402
from run import SYSTEM, ram_kib, score  # noqa: E402

MODEL = "deepseek-v4-pro"
# Pi models-store pricing for deepseek-v4-pro, USD per million tokens.
PRICE = {"input": 1.32, "output": 3.96, "cacheRead": 0.044}


def worker(case_file, tool_log, out_file):
    os.environ["HERMES_HOME"] = str(HERMES_HOME)
    key = json.loads((Path.home() / ".pi/agent/auth.json").read_text())["deepseek"]["key"]
    os.environ["DEEPSEEK_API_KEY"] = key
    sys.path.insert(0, str(HERMES_SRC))
    os.chdir(case_file.parent)
    fixture = json.loads(case_file.read_text())
    import toolsets
    from run_agent import AIAgent
    from tools.registry import registry

    state = {"page": -1, "count": 0}

    def make(name):
        def handler(args, **kw):
            state["count"] += 1
            error = None
            if state["count"] > 12:
                error = "tool step limit"
            elif args:
                error = "arguments forbidden"
            if not error:
                if name == "opencli_navigate":
                    state["page"] = 0
                elif state["page"] < 0:
                    error = "navigate first"
                elif name == "opencli_next_page":
                    if state["page"] + 1 >= len(fixture["pages"]):
                        error = "no next page"
                    else:
                        state["page"] += 1
            current = fixture["pages"][state["page"]] if state["page"] >= 0 else None
            if error:
                data = {"error": error}
            elif name == "opencli_read_page":
                data = current
            else:
                data = {
                    "page": current["page"],
                    "has_next": current["has_next"],
                    "url": current["url"],
                }
            with open(tool_log, "a") as fh:
                fh.write(
                    json.dumps(
                        {
                            "name": name,
                            "page": state["page"] + 1,
                            "error": error,
                            "time": int(time.time() * 1000),
                        }
                    )
                    + "\n"
                )
            return json.dumps(data, ensure_ascii=False)

        return handler

    descs = {
        "opencli_navigate": "Navigate to this task creator. No arguments; returns page metadata.",
        "opencli_read_page": "Read current recorded page HTML or JSON.",
        "opencli_next_page": "Move to next recorded page; returns metadata. Then read it.",
    }
    for name, desc in descs.items():
        registry.register(
            name=name,
            toolset="mockfeed",
            schema={
                "name": name,
                "description": desc,
                "parameters": {"type": "object", "properties": {}},
            },
            handler=make(name),
        )
    toolsets.TOOLSETS["mockfeed"] = {
        "description": "offline fixtures",
        "tools": list(descs),
        "includes": [],
    }

    case_task = json.loads(Path(out_file).with_suffix(".task.json").read_text())
    agent = AIAgent(
        base_url="https://api.deepseek.com/v1",
        provider="deepseek",
        model=MODEL,
        max_iterations=30,
        enabled_toolsets=["mockfeed"],
        quiet_mode=True,
        skip_context_files=True,
        skip_memory=True,
        skip_background_review=True,
        reasoning_config={"enabled": False},
        save_trajectories=False,
        session_db=None,
    )
    user = json.dumps(
        {"task": case_task, "result_schema": FeedResult.model_json_schema()}, ensure_ascii=False
    )
    result = agent.run_conversation(user, system_message=SYSTEM)
    msgs = result.get("messages", [])
    usage = {
        k: getattr(agent, k, 0)
        for k in [
            "session_input_tokens",
            "session_output_tokens",
            "session_prompt_tokens",
            "session_completion_tokens",
            "session_cache_read_tokens",
            "session_cache_write_tokens",
            "session_reasoning_tokens",
            "session_api_calls",
            "session_estimated_cost_usd",
            "session_cost_status",
        ]
    }
    Path(out_file).write_text(
        json.dumps(
            {
                "final_response": result.get("final_response") or "",
                "assistant_texts": [
                    m.get("content")
                    if isinstance(m.get("content"), str)
                    else json.dumps(m.get("content"), ensure_ascii=False)
                    for m in msgs
                    if m.get("role") == "assistant"
                ],
                "completed": result.get("completed"),
                "error": result.get("error"),
                "api_calls": result.get("api_calls"),
                "assistant_messages": sum(1 for m in msgs if m.get("role") == "assistant"),
                "tool_names": sorted(agent.valid_tool_names or []),
                "usage": usage,
            },
            ensure_ascii=False,
        )
    )


def run(case, rep, out):
    tag = f"hermes-{MODEL}-{case['id']}-r{rep}"
    dest = out / tag
    dest.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="myrss-hermes-eval-") as tmp:
        tmp = Path(tmp)
        (tmp / "case.json").write_text(json.dumps({"pages": case["pages"]}, ensure_ascii=False))
        (tmp / "out.task.json").write_text(json.dumps(case["task"], ensure_ascii=False))
        tool_log = dest / "tools.jsonl"
        tool_log.write_text("")
        cmd = [
            sys.executable,
            str(Path(__file__).resolve()),
            "--worker",
            str(tmp / "case.json"),
            str(tool_log),
            str(tmp / "out.json"),
        ]
        start = time.monotonic()
        peak = 0
        timeout = False
        with (dest / "stdout.txt").open("w") as so, (dest / "stderr.txt").open("w") as se:
            proc = subprocess.Popen(cmd, cwd=tmp, stdout=so, stderr=se, start_new_session=True)
            while proc.poll() is None:
                peak = max(peak, ram_kib(proc.pid))
                if time.monotonic() - start > case["task"]["limits"]["timeout_seconds"]:
                    timeout = True
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait()
                    break
                time.sleep(0.25)
        latency = time.monotonic() - start
        res = {}
        if (tmp / "out.json").exists():
            res = json.loads((tmp / "out.json").read_text())
        raw = res.get("final_response", "")
        (dest / "candidate.txt").write_text(raw)
        (dest / "worker.json").write_text(json.dumps(res, ensure_ascii=False, indent=2))
        u = res.get("usage", {})
        cache_read = u.get("session_cache_read_tokens", 0)
        inp = u.get("session_input_tokens", 0)
        outp = u.get("session_output_tokens", 0)
        cost = (
            inp * PRICE["input"] + outp * PRICE["output"] + cache_read * PRICE["cacheRead"]
        ) / 1e6
        calls = [json.loads(s) for s in tool_log.read_text().splitlines()]
        keys = [(c["name"], c["page"]) for c in calls]
        repeats = sum(max(0, keys.count(k) - 1) for k in set(keys))
        metrics = dict(
            fixture_sha256=hashlib.sha256(
                json.dumps(case, ensure_ascii=False, sort_keys=True).encode()
            ).hexdigest(),
            framework="hermes-agent",
            model=MODEL,
            provider="deepseek",
            case=case["id"],
            scope="http" if case["id"].endswith("-http") else "synthetic",
            rep=rep,
            latency_s=round(latency, 3),
            peak_rss_mib=round(peak / 1024, 2),
            timeout=timeout,
            exit_code=proc.returncode,
            tool_calls=len(calls),
            tool_errors=sum(bool(c["error"]) for c in calls),
            repeated_calls=repeats,
            loop=len(calls) > 12,
            assistant_steps=res.get("assistant_messages", 0),
            api_calls=res.get("api_calls"),
            run_completed=res.get("completed"),
            run_error=res.get("error"),
            tool_names=res.get("tool_names"),
            usage={
                "input": inp,
                "output": outp,
                "cacheRead": cache_read,
                "cacheWrite": u.get("session_cache_write_tokens", 0),
                "cost": cost,
                "hermes": u,
            },
            output_tokens_per_wall_s=round(outp / latency, 2),
            **score(case, raw),
        )
        (dest / "metrics.json").write_text(json.dumps(metrics, ensure_ascii=False, indent=2) + "\n")
        print(
            json.dumps(
                {
                    k: metrics[k]
                    for k in [
                        "case",
                        "rep",
                        "valid",
                        "recall_hits",
                        "latency_s",
                        "timeout",
                        "tool_errors",
                        "exit_code",
                    ]
                }
            ),
            flush=True,
        )


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--worker":
        worker(Path(sys.argv[2]), sys.argv[3], sys.argv[4])
        sys.exit(0)
    p = argparse.ArgumentParser()
    p.add_argument("--repetitions", type=int, default=3)
    p.add_argument("--case")
    p.add_argument("--out", default="tests/fixtures/model_eval/results-hermes")
    a = p.parse_args()
    out = ROOT / a.out
    out.mkdir(parents=True, exist_ok=True)
    cases = json.loads((ROOT / "tests/fixtures/model_eval/cases.json").read_text())
    for case in cases:
        if a.case and case["id"] != a.case:
            continue
        for rep in range(1, a.repetitions + 1):
            if (out / f"hermes-{MODEL}-{case['id']}-r{rep}" / "metrics.json").exists():
                continue
            run(case, rep, out)
