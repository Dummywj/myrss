import json

from myrss.agent_contract import AgentIssue, BrowserResult
from myrss.browser_diagnostics import failure_details
from myrss.browser_runner import RunReport


def test_failure_facts_exclude_prose_page_urls_and_arbitrary_nested_values():
    secret = "DO_NOT_PERSIST_CANARY"
    url = "https://www.zhihu.com/pin/123?token=" + secret + "#" + secret
    result = BrowserResult.model_validate(
        {
            "schema_version": "1.0",
            "task_id": secret,
            "target_url": url,
            "final_url": url,
            "page_title": secret,
            "source_author": secret,
            "page_type": "list",
            "page_evidence_ids": [secret],
            "status": "partial",
            "stop_reason": "budget_exceeded",
            "items": [
                {
                    "id": secret,
                    "url": url,
                    "title": secret,
                    "author": None,
                    "published_at": None,
                    "content_extent": "none",
                    "blocks": [],
                    "evidence_ids": [secret],
                }
            ],
            "assets": [],
            "issues": [
                {
                    "code": "extraction_incomplete",
                    "message": "Authorization: " + secret + " " + url,
                    "item_id": secret,
                }
            ]
            * 20,
        }
    )
    report = RunReport(
        result=result,
        validation={"valid": False, "candidate_sha256": secret, "errors": [{"message": secret}]},
        execution_error=secret,
        execution_reason=secret,
        observations=[
            {
                "url": url,
                "document": {"authors": [secret], "body_truncated": True, "body": secret},
            }
        ],
        tab_closed=True,
        content_audit={"matched": True, "errors": [{"message": secret}]},
        runtime_evidence={"model": secret, "protocol": secret, "tools": [secret]},
        execution_metrics={
            "duration_seconds": float("inf"),
            "actions": secret,
            "scrolls": -1,
            "validations": 99,
            "tools": [{"body": secret}],
        },
        validation_history=[{"message": secret}],
    )
    facts = failure_details(report, 2)
    serialized = json.dumps(facts, allow_nan=False)
    assert secret not in serialized and "https:" not in serialized and "Authorization" not in serialized
    assert len(serialized) < 3000
    assert facts["issue_count"] == 20 and facts["issues_truncated"]
    assert len(facts["issues"]) == 16
    assert facts["issues"][0] == {"code": "extraction_incomplete", "item_index": 0}
    assert facts["status"] == "partial" and facts["stop_reason"] == "budget_exceeded"
    assert facts["items_without_author"] == facts["items_without_publication"] == 1
    assert facts["items_without_introduction"] == facts["truncated_body_observations"] == 1
    assert facts["execution_reason"] == "unknown" and facts["candidate_sha256"] is None
    assert facts["duration_seconds"] is facts["actions"] is facts["validations"] is None
    assert not facts["model_gpt_6_1_sol_confirmed"]

    # Defend even if an internal caller supplies an unvalidated copy.
    report.result = result.model_copy(update={"status": secret, "stop_reason": secret})
    report.result.issues = [AgentIssue.model_construct(code=secret, message=secret, item_id=None)]
    serialized = json.dumps(failure_details(report, 2))
    assert secret not in serialized


def test_failure_facts_retain_confirmed_runtime_budget_and_safe_hash():
    from myrss.browser_runner import failure_result, make_task

    task = make_task("https://www.zhihu.com/people/test")
    report = RunReport(
        failure_result(task, "navigation_blocked"),
        {"valid": True, "candidate_sha256": "a" * 64},
        "navigation_blocked",
        [],
        True,
        runtime_evidence={"model": "gpt-6.1-sol", "protocol": "app-server/stdio"},
        execution_metrics={"duration_seconds": 45.125, "actions": 7, "scrolls": 2, "validations": 3},
        execution_reason="disallowed_url",
    )
    facts = failure_details(report, 4)
    assert facts["generation"] == 4 and facts["tab_closed"]
    assert facts["model_gpt_6_1_sol_confirmed"] and facts["app_server_stdio_confirmed"]
    assert facts["execution_reason"] == "disallowed_url" and facts["candidate_validated"]
    assert facts["candidate_sha256"] == "a" * 64
    assert (facts["duration_seconds"], facts["actions"], facts["scrolls"], facts["validations"]) == (
        45.125,
        7,
        2,
        3,
    )
