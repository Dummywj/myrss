import hashlib
import json
import os
import socket
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import pytest

from myrss.agent_contract import ContractViolation, Policy
from myrss.agent_validation import CandidateReview
from myrss.browser_gateway import TOOLS, WIRE_TOOLS, BrowserGateway, OpenCLI
from myrss.browser_runner import (
    failure_result,
    global_browser_lock,
    make_task,
    run_browser,
)
from myrss.browser_security import (
    BrowserExecutionError,
    Budget,
    NavigationPolicy,
    safe_text,
    sanitize,
)
from myrss.cli import main
from myrss.collector import public_addresses

FIXTURES = Path(__file__).parent / "fixtures" / "browser"
URL = "https://www.zhihu.com/people/test/activities"
ITEM_URL = "https://www.zhihu.com/question/123/answer/456"


class FakeBackend(OpenCLI):
    pass  # The real ownership checks run against the fake executable too.


@pytest.fixture
def runtime(tmp_path, monkeypatch):
    monkeypatch.setenv("FAKE_OPENCLI_LOG", str(tmp_path / "commands.jsonl"))
    monkeypatch.setenv("FAKE_CHILD_PID", str(tmp_path / "child.pid"))
    monkeypatch.setenv("FAKE_ABORT_MARKER", str(tmp_path / "abort"))
    # Preserve only fixture variables in the otherwise minimal OpenCLI environment.
    from myrss import codex_runtime

    original_env = codex_runtime.environment

    def fixture_env(directory):
        env = original_env(directory)
        env.update({k: v for k, v in os.environ.items() if k.startswith("FAKE_")})
        return env

    monkeypatch.setattr(codex_runtime, "environment", fixture_env)
    original = OpenCLI.__init__

    def init(self, *args, **kwargs):
        original(self, *args, **kwargs)
        self.env.update(
            {key: value for key, value in os.environ.items() if key.startswith("FAKE_")}
        )

    monkeypatch.setattr(FakeBackend, "__init__", init)
    # Use the real resolver implementation over a deterministic fake DNS answer.
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda host, port, **kwargs: [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))
        ],
    )

    def run(codex_mode="success", cli_mode="success", *, create_blank_group=False, **policy):
        monkeypatch.setenv("FAKE_CODEX_MODE", codex_mode)
        monkeypatch.setenv("FAKE_OPENCLI_MODE", cli_mode)
        task = make_task(URL, Policy(**policy))
        return run_browser(
            task,
            codex_executable=FIXTURES / "fake_codex.py",
            opencli_executable=FIXTURES / "fake_opencli.py",
            resolver=public_addresses,
            backend_factory=FakeBackend,
            create_blank_group=create_blank_group,
        )

    return run, tmp_path


def commands(path):
    return [json.loads(line) for line in (path / "commands.jsonl").read_text().splitlines()]


def test_rpc_success_argv_prompt_injection_and_cleanup(runtime, caplog):
    run, path = runtime
    report = run()
    assert report.execution_error is None
    assert report.result.status == "succeeded"
    assert report.validation["valid"] and report.tab_closed
    assert report.validation["candidate_sha256"]
    assert len(report.observations) == 2
    documents = report.summary()["document_evidence"]
    assert len(documents) == 1 and documents[0]["url"] == URL
    assert documents[0]["document_time_origin"] == 2
    assert len(documents[0]["body_sha256"]) == 64
    assert commands(path)[-1] == ["close"]
    assert all(command[0] not in {"bind", "cookies", "network"} for command in commands(path))
    assert [command for command in commands(path) if command[:2] == ["tab", "new"]] == [
        ["tab", "new"]
    ]
    for command in commands(path):
        if command[:3] == ["chrome", "call", "tabs.query"]:
            assert json.loads(command[3]) == [{"groupId": 7}]
    assert all(set(entry["value"]) == {"sha256", "bytes"} for entry in report.observations)
    text = json.dumps(report.summary()) + json.dumps(report.observations) + caplog.text
    for secret in ["secret-cookie", "secret-bearer", "Authorization", "Cookie", "access_token"]:
        assert secret not in text


@pytest.mark.parametrize(
    "mode",
    [
        "bash",
        "read",
        "write",
        "edit",
        "eval",
        "cookies",
        "cdp",
        "shell",
        "js",
        "url",
        "path",
        "headers",
        "rpc_bash",
    ],
)
def test_forbidden_tools_and_parameters_abort(runtime, mode):
    run, path = runtime
    report = run(mode)
    assert report.execution_error == "tool_denied"
    assert report.result.status == "failed"
    assert report.tab_closed
    if any(command[:2] == ["tab", "new"] for command in commands(path)):
        assert commands(path)[-1] == ["close"]


@pytest.mark.parametrize(
    "mode",
    [
        "skip_validation",
        "changed",
        "append",
        "candidate_secret",
        "forged_ref",
        "stale_ref",
        "failed_recheck",
        "duplicate_submit",
        "tool_after_submit",
        "no_submit",
    ],
)
def test_submission_gate(runtime, mode):
    run, path = runtime
    report = run(mode)
    assert report.execution_error == "validation_failed"
    assert report.tab_closed and commands(path)[-1] == ["close"]


@pytest.mark.parametrize("mode", ["snapshot", "submitted_rewrite"])
def test_submit_reference_accepts_original_snapshot_not_final_text(runtime, monkeypatch, mode):
    checked, accepted = [], []
    original_check, original_accept = CandidateReview.check, CandidateReview.accept

    def check(self, raw):
        checked.append(raw)
        return original_check(self, raw)

    def accept(self, raw):
        accepted.append(raw)
        return original_accept(self, raw)

    monkeypatch.setattr(CandidateReview, "check", check)
    monkeypatch.setattr(CandidateReview, "accept", accept)
    report = runtime[0](mode)
    assert report.execution_error is None and report.tab_closed
    assert len(checked) == len(accepted) == 1 and accepted[0] == checked[0]
    assert b'\n  "schema_version"' in accepted[0] and accepted[0].endswith(b"\n")
    assert "离线测试条目".encode() in accepted[0]
    assert report.validation["candidate_sha256"] == hashlib.sha256(accepted[0]).hexdigest()
    assert report.validation["next_action"] == "submit_candidate_ref"
    assert report.validation["content_verification"] == "not_performed"
    assert report.result.page_title == "A page"
    assert [(item.title, item.url) for item in report.result.items] == [("离线测试条目", ITEM_URL)]
    assert report.result.items[0].evidence_ids == [report.observations[-1]["id"]]


@pytest.mark.parametrize("mode,remaining", [("latest_ref", 1), ("third_validation", 0)])
def test_latest_approved_reference_and_third_attempt_submit(runtime, mode, remaining):
    report = runtime[0](mode)
    assert report.execution_error is None and report.tab_closed
    assert report.result.page_title == "Latest candidate"
    assert report.validation["attempts_remaining"] == remaining


def test_submit_arguments_cannot_supply_task_or_bytes(runtime):
    report = runtime[0]("submit_context")
    assert report.execution_error == "tool_denied" and report.tab_closed


def test_validated_candidate_without_submission_is_rejected(runtime):
    report = runtime[0]("legacy_rewrite")
    assert report.validation["valid"]
    assert report.execution_error == "validation_failed"
    assert report.result.items == [] and report.tab_closed


@pytest.mark.parametrize(
    "mode,policy",
    [
        ("action", {"max_actions": 2}),
        ("scroll", {"max_scrolls": 1}),
        ("success", {"max_actions": 3}),  # Submission itself must consume an action.
        ("validations", {}),
        ("oversize", {"max_output_bytes": 1024}),
        ("stream_oversize", {"max_output_bytes": 1024}),
    ],
)
def test_pi_budgets_abort_and_close(runtime, mode, policy):
    run, path = runtime
    report = run(mode, **policy)
    assert report.execution_error == "budget_exceeded"
    assert report.result.stop_reason == "budget_exceeded"
    assert report.tab_closed and commands(path)[-1] == ["close"]


@pytest.mark.parametrize("mode", ["cross_origin", "private", "linklocal"])
def test_navigation_denied_before_page_content(runtime, mode):
    run, path = runtime
    report = run(cli_mode=mode)
    assert report.execution_error == "navigation_blocked"
    assert report.result.status == "requires_attention"
    assert not any(
        command[0] == "eval" and ("bodyText" in command[1] or "getEntriesByType" in command[1])
        for command in commands(path)
    )
    assert report.tab_closed


@pytest.mark.parametrize(
    "url",
    [
        "https://evil.test/",
        "http://127.0.0.1/",
        "http://10.0.0.1/",
        "http://169.254.169.254/",
        "https://www.zhihu.com/?token=secret",
    ],
)
def test_initial_host_denied_without_launch(url, tmp_path):
    with pytest.raises(BrowserExecutionError):
        NavigationPolicy(url)
    assert not list(tmp_path.iterdir())


@pytest.mark.parametrize("ip", ["127.0.0.1", "10.1.1.1", "169.254.169.254", "::1", "fc00::1"])
def test_public_address_check_blocks_dns_private(monkeypatch, ip):
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda host, port, **kwargs: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", (ip, port))],
    )
    with pytest.raises(BrowserExecutionError):
        NavigationPolicy(URL).check(URL)


def test_dns_rebinding_fails_pre_read(runtime, monkeypatch):
    run, path = runtime
    calls = 0

    def resolve(host, port, **kwargs):
        nonlocal calls
        calls += 1
        return [
            (
                socket.AF_INET,
                socket.SOCK_STREAM,
                6,
                "",
                ("127.0.0.1" if calls >= 3 else "93.184.216.34", port),
            )
        ]

    monkeypatch.setattr(socket, "getaddrinfo", resolve)
    assert run().execution_error == "navigation_blocked"
    assert commands(path)[-1] == ["close"]


@pytest.mark.parametrize("mode", ["process_failure", "no_settled"])
def test_process_failure_closes(runtime, mode):
    run, path = runtime
    report = run(mode)
    assert report.execution_error == "execution_error" and report.tab_closed
    assert commands(path)[-1] == ["close"]


@pytest.mark.parametrize("mode", ["tool_failed", "large_tool", "close_failed"])
def test_opencli_errors_and_bounds(runtime, mode):
    run, path = runtime
    report = run(cli_mode=mode)
    assert (
        report.execution_error
        == {
            "tool_failed": "tool_error",
            "large_tool": "observation_too_large",
            "close_failed": "cleanup_failed",
        }[mode]
    )
    assert report.tab_closed is (mode != "close_failed")
    assert commands(path)[-1] == ["close"]


@pytest.mark.parametrize(
    "mode,status", [("login", "requires_login"), ("challenge", "requires_attention")]
)
def test_user_login_and_captcha_only_reported(runtime, mode, status):
    report = runtime[0](mode)
    assert report.result.status == status and report.tab_closed
    assert report.validation["valid"]


def test_deadline_aborts_and_kills_descendants(runtime, monkeypatch):
    run, path = runtime
    original = Budget.__init__

    def short_deadline(self, *args, **kwargs):
        original(self, *args, **kwargs)
        self.deadline = self.clock() + 1.2

    monkeypatch.setattr(Budget, "__init__", short_deadline)
    report = run("timeout")
    assert report.execution_error == "budget_exceeded" and report.tab_closed
    assert (path / "abort").read_text() == "abort"
    pid = int((path / "child.pid").read_text())
    stat = Path(f"/proc/{pid}/stat")
    assert not stat.exists() or stat.read_text().split()[2] == "Z"
    assert commands(path)[-1] == ["close"]


def test_open_timeout_also_closes_unknown_tab_outcome(runtime, monkeypatch):
    original = Budget.__init__

    def shortened(self, *args, **kwargs):
        original(self, *args, **kwargs)
        self.deadline = self.clock() + 1

    monkeypatch.setattr(Budget, "__init__", shortened)
    report = runtime[0](cli_mode="open_timeout")
    assert report.execution_error == "budget_exceeded" and report.tab_closed
    assert commands(runtime[1])[-1] == ["close"]


def test_atomic_action_scroll_validation_budget():
    budget = Budget(Policy(max_actions=5, max_scrolls=3))

    def charge(_):
        try:
            budget.charge("browser.scroll")
        except BrowserExecutionError:
            pass

    with ThreadPoolExecutor(max_workers=6) as pool:
        list(pool.map(charge, range(10)))
    assert budget.actions == budget.scrolls == 3
    assert budget.failure.code == "budget_exceeded"


def test_global_concurrency_lock():
    with global_browser_lock(), pytest.raises(BrowserExecutionError) as error:
        with global_browser_lock():
            pass
    assert error.value.code == "browser_busy"


def test_safe_sanitization():
    value = sanitize(
        {
            "Cookie": "secret",
            "Authorization": "secret",
            "data": [
                "Cookie: secret\nAuthorization: secret\nhello https://cdn.test/a?token=secret&x=1"
            ],
        }
    )
    assert "secret" not in json.dumps(value)
    assert "Cookie" not in json.dumps(value) and "Authorization" not in json.dumps(value)
    assert "x=1" in json.dumps(value)
    assert safe_text("normal page text") == "normal page text"


def test_cli_defaults_dry_without_database_or_process(monkeypatch, capsys):
    monkeypatch.setattr(sys, "argv", ["myrss", "browser-run", "--target-url", URL])
    monkeypatch.setattr("myrss.cli.engine", lambda: pytest.fail("database must not be used"))
    monkeypatch.setattr("myrss.browser_runner.spawn", lambda *a, **k: pytest.fail("no process"))
    main()
    value = json.loads(capsys.readouterr().out)
    assert value["dry_run"] and value["live_required"]
    assert "browser.validate_result" in value["task"]["tool_instructions"]


@pytest.mark.parametrize(
    "mode", ["group_nonblank", "outside_group", "no_group", "duplicate_groups", "multiple_blanks"]
)
def test_preflight_ownership_fails_before_pi_or_navigation(runtime, monkeypatch, mode):
    monkeypatch.setattr("myrss.browser_runner.spawn", lambda *a, **k: pytest.fail("no Codex"))
    report = runtime[0](cli_mode=mode)
    assert report.execution_error == "browser_unavailable" and report.tab_closed
    log = commands(runtime[1])
    assert not any(command[0] in {"eval", "get", "close", "tab"} for command in log)
    assert "SECRET" not in json.dumps(report.summary())
    assert "PRIVATE TITLE" not in json.dumps(report.summary())
    if mode == "group_nonblank":
        assert report.result.issues[0].message == "OpenCLI 窗口中存在非空白页，需要人工清理"


def test_nonblank_tab_new_is_never_navigated_or_read(runtime):
    report = runtime[0](cli_mode="new_nonblank")
    assert report.execution_error == "cleanup_failed" and not report.tab_closed
    log = commands(runtime[1])
    assert ["tab", "new"] in log
    assert not any(command[0] in {"eval", "get", "close"} for command in log)
    assert "SECRET" not in json.dumps(report.summary())


def test_opt_in_blank_group_creation_claims_only_one_verified_blank(runtime):
    report = runtime[0](cli_mode="missing_then_create", create_blank_group=True)
    assert report.execution_error is None and report.tab_closed
    log = commands(runtime[1])
    assert sum(command == ["tab", "new"] for command in log) == 1
    assert log[-1] == ["close"]
    assert all(
        json.loads(command[3]) == [{"groupId": 7}]
        for command in log
        if command[:3] == ["chrome", "call", "tabs.query"]
    )


def test_repeated_runs_recreate_removed_owned_group_and_both_succeed(runtime):
    first = runtime[0](create_blank_group=True)
    second = runtime[0](create_blank_group=True)
    assert first.execution_error is None and second.execution_error is None
    assert first.tab_closed and second.tab_closed
    log = commands(runtime[1])
    assert sum(command == ["tab", "new"] for command in log) == 2
    assert sum(command == ["close"] for command in log) == 2


def test_opt_in_group_creation_never_replaces_nonblank_pages(runtime):
    report = runtime[0](cli_mode="group_nonblank", create_blank_group=True)
    assert report.execution_error == "browser_unavailable" and report.tab_closed
    assert not any(
        command[0] in {"tab", "get", "eval", "close"} for command in commands(runtime[1])
    )


@pytest.mark.parametrize(
    "mode,path",
    [
        ("snapshot_fabricated", "$.items[0].title"),
        ("snapshot_navigation", "$.items[0].url"),
        ("snapshot_empty_title", "$.items[0].title"),
    ],
)
def test_structurally_valid_fabrication_fails_content_match(runtime, mode, path):
    report = runtime[0](mode)
    assert not report.validation["valid"]
    assert report.validation["errors"][0]["code"] == "content_mismatch"
    assert report.validation["errors"][0]["path"] == path
    assert report.execution_error == "validation_failed" and report.result.items == []
    assert not report.validation["content_audit"]["matched"] and report.tab_closed


def test_content_error_can_be_repaired_in_same_three_attempt_budget(runtime):
    report = runtime[0]("repair_content")
    assert report.execution_error is None and report.tab_closed
    assert report.validation["attempts_remaining"] == 1
    assert report.validation["content_audit"]["text_matches"] == 1
    assert report.result.items[0].plain_text() == "离线正文 <script>bad</script>"
    history = report.summary()["validation_history"]
    assert len(history) == 2 and not history[0]["valid"] and history[1]["valid"]
    assert history[0]["errors"][0]["path"] == "$.items[0].blocks[0].text"
    assert history[1]["attempts_remaining"] == 1


def test_codex_fixed_model_and_browser_dynamic_tools():
    from myrss.codex_runtime import MODEL, argv, dynamic_tools

    assert MODEL == "gpt-6.1-sol"
    assert argv("/trusted/codex") == ["/trusted/codex", "app-server", "--listen", "stdio://"]
    assert dynamic_tools()[0]["name"] == "myrss_browser"
    assert {"browser_" + tool["name"] for tool in dynamic_tools()[0]["tools"]} == set(WIRE_TOOLS)
    assert set(WIRE_TOOLS.values()) == set(TOOLS)


def test_append_observations_capability_no_attempt_reset():
    task = make_task(URL)
    raw = json.dumps(
        {
            "schema_version": "1.0",
            "task_id": task.task_id,
            "target_url": URL,
            "final_url": URL,
            "page_title": None,
            "page_type": "list",
            "page_evidence_ids": ["o1"],
            "status": "succeeded",
            "stop_reason": "completed",
            "items": [],
            "assets": [],
            "issues": [],
        }
    ).encode()
    authority = object()
    review = CandidateReview(task, {"o1"}, observation_authority=authority)
    assert review.check(raw)["attempts_remaining"] == 2
    with pytest.raises(PermissionError):
        review.append_observations({"o2"}, authority=object())
    review.append_observations({"o2"}, authority=authority)
    with pytest.raises(ContractViolation):
        review.accept(raw)
    candidate = json.loads(raw)
    candidate["page_evidence_ids"].append("o2")
    raw = json.dumps(candidate).encode()
    assert review.check(raw)["attempts_remaining"] == 1
    review.append_observations({"o3"}, authority=authority)
    assert review.check(raw)["attempts_remaining"] == 0
    assert review.accept(raw).status == "succeeded"
    with pytest.raises(PermissionError):
        review.append_observations({"o4"}, authority=authority)
    assert hashlib.sha256(raw).hexdigest()


def test_feed_mode_enforces_configurable_host_allowlist(db, monkeypatch):
    from myrss.cli import set_feed_mode
    from myrss.config import settings

    with pytest.raises(ValueError, match="allowlist"):
        set_feed_mode(db, "unused", "browser", "https://example.com/page")
    monkeypatch.setattr(settings(), "browser_target_hosts", ["example.com"])
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda host, port, **kwargs: [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))
        ],
    )
    with pytest.raises(ValueError, match="feed not found"):
        set_feed_mode(db, "unused", "browser", "https://example.com/page")


def test_validate_result_arguments_cannot_supply_context(runtime, monkeypatch):
    # Even a validated JSON payload cannot replace task/observations via gateway args.
    from myrss.browser_gateway import BrowserGateway

    task = make_task(URL)
    authority = object()
    gateway = BrowserGateway(
        task,
        NavigationPolicy(URL),
        Budget(task.policy),
        CandidateReview(task, set(), observation_authority=authority),
        authority,
        None,
    )
    with pytest.raises(BrowserExecutionError) as exc:
        gateway.call("browser.validate_result", {"candidate": "{}", "observed_ids": ["fake"]})
    assert exc.value.code == "tool_denied"


@pytest.fixture
def submission_gateway():
    task = make_task(URL)
    authority = object()
    budget = Budget(task.policy)
    gate = CandidateReview(task, set(), observation_authority=authority)
    gateway = BrowserGateway(task, NavigationPolicy(URL), budget, gate, authority, None)
    report = gateway.call(
        "browser.validate_result",
        {
            "candidate": failure_result(task, "browser_unavailable").model_dump_json(),
        },
    )
    assert report["valid"]
    return gateway, report["candidate_ref"]


def test_expired_reference_cannot_submit(submission_gateway):
    gateway, reference = submission_gateway
    gateway.budget.clock = lambda: gateway.budget.deadline + 1
    with pytest.raises(BrowserExecutionError) as exc:
        gateway.call("browser.submit_result", {"candidate_ref": reference})
    assert exc.value.code == "budget_exceeded"
    assert gateway.submitted_result is None


@pytest.mark.parametrize("reference", [None, 123, [], {}, "short", "非" * 64])
def test_malformed_reference_cannot_submit(submission_gateway, reference):
    gateway, _ = submission_gateway
    with pytest.raises(BrowserExecutionError) as exc:
        gateway.call("browser.submit_result", {"candidate_ref": reference})
    assert exc.value.code == "validation_failed" and gateway.submitted_result is None


def test_submit_receipt_is_protocol_acceptance_not_extraction_success(submission_gateway):
    gateway, reference = submission_gateway
    receipt = gateway.call("browser.submit_result", {"candidate_ref": reference})
    assert receipt["submitted"] and receipt["next_action"] == "stop"
    assert receipt["content_verification"] == "not_performed"
    assert gateway.submitted_result.status == "failed"


def test_stalled_pi_control_pipe_cannot_bypass_deadline(runtime, monkeypatch):
    original = Budget.__init__

    def shortened(self, *args, **kwargs):
        original(self, *args, **kwargs)
        self.deadline = self.clock() + 0.3

    monkeypatch.setattr(Budget, "__init__", shortened)
    report = runtime[0]("stdin_blocked")
    assert report.execution_error == "budget_exceeded" and report.tab_closed


def test_collection_configuration_isolates_provider_and_tool_capabilities(tmp_path, monkeypatch):
    import tomllib

    from myrss.codex_runtime import environment

    source = tmp_path / "original"
    source.mkdir()
    (source / "config.toml").write_text(
        'model="gpt-6-astra"\nmodel_provider="test"\n[model_providers.test]\nname="Test"\nbase_url="http://127.0.0.1:1234"\nwire_api="responses"\n[mcp_servers.unrelated]\ncommand="false"\n'
    )
    monkeypatch.setenv("CODEX_HOME", str(source))
    monkeypatch.setenv("MYRSS_DATABASE_URL", "canary-application-secret")
    destination = tmp_path / "child"
    destination.mkdir()
    env = environment(destination)
    assert "MYRSS_DATABASE_URL" not in env
    config = tomllib.loads((Path(env["CODEX_HOME"]) / "config.toml").read_text())
    assert config["model"] == "gpt-6.1-sol"
    assert config["sandbox_mode"] == "read-only" and config["approval_policy"] == "never"
    assert "mcp_servers" not in config
    assert not config["features"]["shell_tool"] and not config["features"]["view_image"]
    assert config["features"]["code_mode"]["excluded_tool_namespaces"] == ["functions"]
    assert config["features"]["code_mode"]["direct_only_tool_namespaces"] == ["myrss_browser"]
    assert config["model_providers"]["test"]["supports_websockets"] is False
    assert (Path(env["CODEX_HOME"]) / "config.toml").stat().st_mode & 0o777 == 0o600


def test_utf8_frame_bounds_long_chinese_and_link_image_overhead(runtime, monkeypatch):
    def huge(self):
        return {
            "document_href": URL,
            "document_time_origin": 2,
            "document_ready_state": "complete",
            "title": "标题" * 100,
            "text": "中文" * 1000,
            "body": "正文" * 3000,
            "authors": ["作者" * 100] * 20,
            "source_authors": ["离线博主"],
            "dates": ["2026-10-22T00:00:00Z"] * 20,
            "links": [
                {
                    "url": "https://www.zhihu.com/question/123/answer/456?long=" + "x" * 7000,
                    "text": "链接" * 100,
                }
            ]
            * 80,
            "images": [{"url": "https://www.zhihu.com/image?long=" + "x" * 7000}] * 80,
        }

    monkeypatch.setattr(FakeBackend, "read_page", huge)
    report = runtime[0]()
    assert report.execution_error is None
    metrics = [m for m in report.execution_metrics["tools"] if m["tool"] == "browser.read_page"]
    assert metrics and all(m["output_bytes"] <= 65536 for m in metrics)


def test_oversize_body_is_diagnosable_not_claimed_timeout(runtime, monkeypatch):
    monkeypatch.setattr(
        FakeBackend,
        "read_page",
        lambda self: {
            "document_href": URL,
            "document_time_origin": 2,
            "document_ready_state": "complete",
            "body": "中" * 30000,
            "links": [],
            "images": [],
        },
    )
    report = runtime[0]()
    assert report.execution_error == "observation_too_large"
    assert report.tab_closed


@pytest.mark.parametrize(
    "mode,code",
    [("model_mismatch", "model_mismatch"), ("runtime_mismatch", "runtime_version_mismatch")],
)
def test_codex_model_and_reviewed_version_never_fall_back(runtime, mode, code):
    report = runtime[0](mode)
    assert report.execution_error == code and report.result.status == "failed"
    assert not report.observations and report.tab_closed
