#!/usr/bin/env python3
"""Offline RPC fixture: never starts Codex or calls a model."""

import json
import os
import subprocess
import sys
import time
from pathlib import Path

mode = os.getenv("FAKE_CODEX_MODE", "success")
assert "MYRSS_DATABASE_URL" not in os.environ
assert sys.argv[1:] == ["app-server", "--listen", "stdio://"]
sequence = 100


def send(event):
    kind = event.get("type")
    if kind == "message_update":
        event = {
            "method": "item/agentMessage/delta",
            "params": {"delta": event["assistantMessageEvent"]["delta"]},
        }
    elif kind == "agent_settled":
        event = {
            "method": "turn/completed",
            "params": {"turn": {"id": "turn", "status": "completed"}},
        }
    elif kind == "tool_execution_start":
        event = {"method": "item/started", "params": {"item": {"type": "commandExecution"}}}
    elif kind:
        return
    print(json.dumps(event, ensure_ascii=False), flush=True)


def call(method, args=None):
    global sequence
    sequence += 1
    send(
        {
            "id": sequence,
            "method": "item/tool/call",
            "params": {
                "threadId": "thread",
                "turnId": "turn",
                "callId": str(sequence),
                "tool": method.removeprefix("browser."),
                "namespace": "myrss_browser",
                "arguments": args or {},
            },
        }
    )
    response = json.loads(sys.stdin.buffer.readline())
    return {
        "ok": response["result"]["success"],
        "data": json.loads(response["result"]["contentItems"][0]["text"]),
    }


if mode == "stdin_blocked":
    time.sleep(60)
for line in sys.stdin.buffer:
    command = json.loads(line)
    if command.get("method") == "initialize":
        send(
            {
                "id": 1,
                "result": {
                    "userAgent": "myrss_browser/0.999.0 (offline fixture)"
                    if mode == "runtime_mismatch"
                    else "myrss_browser/0.166.0 (offline fixture)"
                },
            }
        )
        continue
    if command.get("method") == "thread/start":
        assert command["params"]["model"] == "gpt-6.1-sol"
        send(
            {
                "id": 2,
                "result": {
                    "model": "gpt-6-astra" if mode == "model_mismatch" else "gpt-6.1-sol",
                    "thread": {"id": "thread"},
                },
            }
        )
        continue
    if command.get("method") != "turn/start":
        continue
    task = json.loads(command["params"]["input"][0]["text"])["task"]
    send({"id": 3, "result": {"turn": {"id": "turn"}}})
    if mode == "rpc_bash":
        send({"type": "tool_execution_start", "toolName": "bash", "args": {"command": "id"}})
    opened = call("browser.open_target")
    if mode in {"bash", "read", "write", "edit", "eval", "cookies", "cdp"}:
        call(mode, {"command": "id"})
    if mode in {"shell", "js", "url", "path", "headers"}:
        key = {"shell": "shell", "js": "js", "url": "url", "path": "path", "headers": "headers"}[
            mode
        ]
        call("browser.read_page", {key: "/etc/passwd" if mode == "path" else "https://evil.test"})
    if mode == "timeout":
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        Path(os.environ["FAKE_CHILD_PID"]).write_text(str(child.pid))
        for line in sys.stdin.buffer:
            if json.loads(line).get("type") == "abort":
                Path(os.environ["FAKE_ABORT_MARKER"]).write_text("abort")
        time.sleep(60)
    if mode == "action":
        for _ in range(15):
            call("browser.network")
    if mode == "scroll":
        call("browser.scroll")
        call("browser.scroll")
    if mode == "process_failure":
        sys.exit(7)
    observation = call("browser.read_page")
    if not observation["ok"] or not opened["ok"]:
        time.sleep(3)
        continue
    serialized = json.dumps(observation)
    assert "secret-cookie" not in serialized and "secret-bearer" not in serialized
    assert '"Cookie"' not in serialized and '"Authorization"' not in serialized
    evidence = [opened["data"]["evidence_id"], observation["data"]["evidence_id"]]
    if mode.startswith("snapshot") or mode in {"submitted_rewrite", "repair_content"}:
        link = observation["data"]["data"]["links"][0]
        call("browser.open_detail", {"url": link["url"]})
        observation = call("browser.read_page")
        evidence.append(observation["data"]["evidence_id"])
    candidate = {
        "schema_version": "1.0",
        "task_id": task["task_id"],
        "target_url": task["target_url"],
        "final_url": task["target_url"],
        "page_title": "A page",
        "source_author": "离线博主",
        "page_type": "list",
        "page_evidence_ids": evidence,
        "status": "succeeded",
        "stop_reason": "completed",
        "items": [],
        "assets": [],
        "issues": [],
    }
    if mode in {"login", "challenge"}:
        candidate.update(
            status="requires_login" if mode == "login" else "requires_attention",
            stop_reason="login_required" if mode == "login" else "challenge",
            issues=[
                {
                    "code": "login_required" if mode == "login" else "challenge",
                    "message": "User action required",
                    "item_id": None,
                }
            ],
        )
    if mode == "candidate_secret":
        candidate["page_title"] = "Cookie: secret-cookie"
    if mode.startswith("snapshot") or mode in {"submitted_rewrite", "repair_content"}:
        link = observation["data"]["data"]["links"][0]
        candidate["items"] = [
            {
                "id": "item_1",
                "url": link["url"],
                "title": link["text"],
                "author": "离线作者",
                "published_at": None,
                "content_extent": "none",
                "blocks": [],
                "evidence_ids": [evidence[-1]],
            }
        ]
        if mode == "snapshot_text":
            candidate["items"][0].update(
                content_extent="summary",
                blocks=[
                    {
                        "type": "text",
                        "text": "离线正文 <script>bad</script>",
                    }
                ],
            )
        if mode == "repair_content":
            candidate["items"][0].update(
                content_extent="summary",
                blocks=[
                    {
                        "type": "text",
                        "text": "A paraphrased summary absent from the page",
                    }
                ],
            )
        if mode == "snapshot_fabricated":
            candidate["items"][0]["title"] = "An invented title not present on the page"
        if mode == "snapshot_navigation":
            candidate["items"][0].update(url=task["target_url"], title="账户导航")
        if mode == "snapshot_empty_title":
            candidate["items"][0]["title"] = None
        if mode == "snapshot_partial":
            candidate.update(
                status="partial",
                stop_reason="budget_exceeded",
                issues=[
                    {
                        "code": "extraction_incomplete",
                        "message": "Only a bounded sample",
                        "item_id": None,
                    }
                ],
            )
    # Non-ASCII, indentation and trailing LF exercise preservation of original bytes.
    raw = json.dumps(candidate, ensure_ascii=False, indent=2) + "\n"
    if mode == "oversize":
        raw = "x" * (task["policy"]["max_output_bytes"] + 1)
    result = None
    if mode != "skip_validation":
        result = call("browser.validate_result", {"candidate": raw})
        if mode == "repair_content":
            assert not result["data"]["valid"]
            assert result["data"]["errors"][0]["code"] == "content_mismatch"
            assert result["data"]["errors"][0]["path"] == "$.items[0].blocks[0].text"
            assert "candidate_ref" not in result["data"]
            candidate["items"][0]["blocks"][0]["text"] = observation["data"]["data"][
                "text"
            ].splitlines()[0]
            raw = json.dumps(candidate, ensure_ascii=False)
            result = call("browser.validate_result", {"candidate": raw})
        if mode == "validations":
            for _ in range(3):
                call("browser.validate_result", {"candidate": raw})
        if mode == "append":
            call("browser.network")
        if mode == "changed":
            raw += "\n"
        if mode == "legacy_rewrite":
            candidate["page_title"] = "Rewritten after validation"
            raw = json.dumps(candidate, ensure_ascii=False)
        if mode in {"stale_ref", "latest_ref", "failed_recheck", "third_validation"}:
            old_result = result
            candidate["page_title"] = "Latest candidate"
            raw = json.dumps(candidate, ensure_ascii=False)
            result = call(
                "browser.validate_result",
                {
                    "candidate": "bad" if mode == "failed_recheck" else raw,
                },
            )
            if mode in {"stale_ref", "failed_recheck"}:
                result = old_result
            if mode == "third_validation":
                result = call("browser.validate_result", {"candidate": raw})
    if mode not in {"legacy_rewrite", "changed", "no_submit"}:
        reference = (result or {}).get("data", {}).get("candidate_ref", "0" * 64)
        if mode == "forged_ref":
            reference = "f" * 64
        submit_args = {"candidate_ref": reference}
        if mode == "submit_context":
            submit_args["task_id"] = task["task_id"]
        submitted = call("browser.submit_result", submit_args)
        if submitted["ok"]:
            assert submitted["data"]["submitted"] is True
            assert submitted["data"]["content_verification"] == "not_performed"
        if mode == "duplicate_submit":
            call("browser.submit_result", submit_args)
        if mode == "tool_after_submit":
            call("browser.network")
        if mode == "snapshot":
            raw = "Submitted."
        if mode == "submitted_rewrite":
            candidate["page_title"] = "Rewritten after explicit submission"
            candidate["items"] = []
            raw = json.dumps(candidate, ensure_ascii=False)
    if mode == "stream_oversize":
        send(
            {
                "type": "message_update",
                "assistantMessageEvent": {
                    "type": "text_delta",
                    "delta": "x" * (task["policy"]["max_output_bytes"] + 1),
                },
            }
        )
    send(
        {
            "type": "message_end",
            "message": {
                "role": "assistant",
                "content": [{"type": "text", "text": raw}],
                "stopReason": "stop",
            },
        }
    )
    send({"type": "agent_end"})
    if mode == "no_settled":
        sys.exit(0)
    send({"type": "agent_settled", "aborted": False})
