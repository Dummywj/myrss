"""Application-owned Codex app-server, with only browser dynamic tools exposed."""

import json
import os
import tomllib
from pathlib import Path

from myrss.agent_contract import BrowserResult
from myrss.browser_gateway import TOOLS, WIRE_TOOLS
from myrss.browser_process import records, send_record
from myrss.browser_security import BrowserExecutionError

MODEL = "gpt-6.1-sol"
CODEX_VERSION = "0.166.0"
DISABLED_FEATURES = (
    "shell_tool",
    "unified_exec",
    "shell_snapshot",
    "multi_agent",
    "multi_agent_v2",
    "apps",
    "browser_use",
    "browser_use_external",
    "computer_use",
    "image_generation",
    "code_mode",
    "code_mode_only",
    "skill_search",
    "hooks",
    "goals",
    "sleep_tool",
    "tool_suggest",
    "view_image",
    "request_permissions_tool",
)


def argv(executable):
    return [str(Path(executable).expanduser().absolute()), "app-server", "--listen", "stdio://"]


def _toml(value):
    if isinstance(value, dict):
        return "{" + ",".join(json.dumps(k) + "=" + _toml(v) for k, v in value.items()) + "}"
    if isinstance(value, list):
        return "[" + ",".join(map(_toml, value)) + "]"
    return json.dumps(value, ensure_ascii=False)


def environment(directory):
    """Private ephemeral home: inherit provider/auth only, never host skills/MCP/hooks."""
    original = Path(os.environ.get("CODEX_HOME", Path.home() / ".codex"))
    config_path = original / "config.toml"
    source = tomllib.loads(config_path.read_text()) if config_path.exists() else {}
    providers = source.get("model_providers", {})
    selected = source.get("model_provider")
    if selected in providers:
        providers[selected]["supports_websockets"] = False
    home = Path(directory) / "codex"
    home.mkdir(mode=0o700)
    config = {
        k: source[k]
        for k in ("model_provider", "model_providers", "cli_auth_credentials_store")
        if k in source
    }
    config.update(
        model=MODEL,
        approval_policy="never",
        sandbox_mode="read-only",
        web_search="disabled",
        project_doc_max_bytes=0,
        features=dict.fromkeys(DISABLED_FEATURES, False),
        agents={"enabled": False},
        plugins={"_default": {"enabled": False}},
        tools={"update_plan": {"enabled": False}},
    )
    config["features"]["code_mode"] = {
        "enabled": False,
        "direct_only_tool_namespaces": ["myrss_browser"],
        "excluded_tool_namespaces": ["functions"],
    }
    path = home / "config.toml"
    path.write_text("\n".join(k + "=" + _toml(v) for k, v in config.items()) + "\n")
    path.chmod(0o600)
    auth = original / "auth.json"
    if auth.exists():
        (home / "auth.json").symlink_to(auth)
    allowed = {
        "PATH",
        "HOME",
        "LANG",
        "LC_ALL",
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "NO_PROXY",
    }
    provider = source.get("model_providers", {}).get(source.get("model_provider"), {})
    if provider.get("env_key"):
        allowed.add(provider["env_key"])
    allowed.add("OPENAI_API_KEY")
    env = {k: v for k, v in os.environ.items() if k in allowed and not k.startswith("MYRSS_")}
    env["CODEX_HOME"] = str(home)
    return env


def dynamic_tools():
    values = []
    for wire, logical in WIRE_TOOLS.items():
        props = {}
        if logical == "browser.wait":
            props = {"seconds": {"type": "integer", "minimum": 1, "maximum": 3}}
        elif logical == "browser.validate_result":
            props = {"candidate": {"type": "string"}}
        elif logical == "browser.submit_result":
            props = {"candidate_ref": {"type": "string"}}
        elif logical == "browser.open_detail":
            props = {"url": {"type": "string"}}
        values.append(
            {
                "type": "function",
                "name": wire,
                "description": TOOLS[logical],
                "inputSchema": {
                    "type": "object",
                    "properties": props,
                    "required": list(props),
                    "additionalProperties": False,
                },
            }
        )
    return [
        {
            "type": "namespace",
            "name": "myrss_browser",
            "description": "Trusted read-only browser gateway",
            "tools": [{**tool, "name": tool["name"].removeprefix("browser_")} for tool in values],
        }
    ]


def consume(process, gateway, budget, system):
    def request(ident, method, params):
        send_record(process, {"id": ident, "method": method, "params": params}, budget)

    request(
        1,
        "initialize",
        {
            "clientInfo": {"name": "myrss_browser", "version": "1.0"},
            "capabilities": {"experimentalApi": True},
        },
    )
    thread = turn = None
    text_bytes = 0
    model_confirmed = False
    for raw in records(process, budget, frame_limit=budget.policy.max_output_bytes * 6 + 65536):
        try:
            event = json.loads(raw)
        except ValueError:
            raise BrowserExecutionError("execution_error", "Invalid Codex RPC record") from None
        if "error" in event:
            raise BrowserExecutionError("execution_error", "Codex RPC rejected the request")
        if event.get("id") == 1 and "result" in event:
            if (
                not event["result"]
                .get("userAgent", "")
                .startswith(f"myrss_browser/{CODEX_VERSION} ")
            ):
                raise BrowserExecutionError(
                    "runtime_version_mismatch", "Unreviewed Codex runtime version"
                )
            send_record(process, {"method": "initialized", "params": {}}, budget)
            request(
                2,
                "thread/start",
                {
                    "model": MODEL,
                    "ephemeral": True,
                    "approvalPolicy": "never",
                    "sandbox": "read-only",
                    "environments": [],
                    "baseInstructions": system,
                    "dynamicTools": dynamic_tools(),
                },
            )
        elif event.get("id") == 2 and "result" in event:
            result = event["result"]
            if result.get("model") != MODEL:
                raise BrowserExecutionError("model_mismatch", "Codex selected a different model")
            model_confirmed = True
            thread = result["thread"]["id"]
            prompt = json.dumps(
                {
                    "task": gateway.task.model_dump(mode="json"),
                    "result_schema": BrowserResult.model_json_schema(),
                },
                ensure_ascii=False,
            )
            request(
                3,
                "turn/start",
                {
                    "threadId": thread,
                    "model": MODEL,
                    "input": [{"type": "text", "text": prompt}],
                    "effort": "medium",
                },
            )
        elif event.get("id") == 3 and "result" in event:
            turn = event["result"]["turn"]["id"]
        method, params = event.get("method"), event.get("params", {})
        if method == "item/tool/call" and "id" in event:
            if params.get("threadId") != thread or (turn and params.get("turnId") != turn):
                budget.fail("tool_denied", "Tool belongs to another task")
            tool = (
                "browser_" + params.get("tool", "")
                if params.get("namespace") == "myrss_browser"
                else params.get("tool")
            )
            if tool not in WIRE_TOOLS or params.get("namespace") not in (None, "myrss_browser"):
                budget.fail("tool_denied", "Codex requested an unapproved tool")
            value = gateway.call(WIRE_TOOLS[tool], params.get("arguments"))
            send_record(
                process,
                {
                    "id": event["id"],
                    "result": {
                        "success": True,
                        "contentItems": [
                            {"type": "inputText", "text": json.dumps(value, ensure_ascii=False)}
                        ],
                    },
                },
                budget,
            )
        elif "id" in event and method:
            budget.fail("tool_denied", "Unexpected Codex server request")
        elif method == "item/started":
            kind = params.get("item", {}).get("type")
            if kind not in {"agentMessage", "reasoning", "dynamicToolCall", "userMessage"}:
                budget.fail("tool_denied", "Codex started a forbidden tool")
        elif method == "item/agentMessage/delta":
            text_bytes += len(params.get("delta", "").encode())
            if text_bytes > budget.policy.max_output_bytes:
                budget.fail(message="Codex text budget exhausted")
        elif method == "turn/completed":
            if not model_confirmed or params.get("turn", {}).get("status") != "completed":
                raise BrowserExecutionError("execution_error", "Codex turn failed")
            return {
                "model": MODEL,
                "tools": list(WIRE_TOOLS),
                "protocol": "app-server/stdio",
                "codex_version": CODEX_VERSION,
            }
    raise BrowserExecutionError("execution_error", "Codex exited before completion")
