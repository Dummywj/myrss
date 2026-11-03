"""Bounded failure facts, without model prose, page data, URLs or credentials."""

import math
import re

from myrss.collector import FetchError

ISSUE_CODES = frozenset(
    {
        "login_required",
        "challenge",
        "navigation_blocked",
        "budget_exceeded",
        "extraction_incomplete",
        "unsupported_media",
        "browser_unavailable",
        "tool_error",
    }
)
REASONS = frozenset(
    {"disallowed_url", "origin_mismatch", "dns_error", "blocked_address", "dns_lookup_failed"}
)
STATUSES = frozenset({"succeeded", "partial", "requires_login", "requires_attention", "failed"})
STOP_REASONS = frozenset(
    {"completed", "budget_exceeded", "login_required", "challenge", "navigation_blocked", "tool_error"}
)


def failure_details(report, generation):
    """Select facts explicitly; truncating/sanitizing arbitrary prose is insufficient."""
    result = report.result
    metrics = report.execution_metrics or {}
    runtime = report.runtime_evidence or {}
    item_indices = {item.id: index for index, item in enumerate(result.items)}

    def count(key, maximum):
        value = metrics.get(key)
        return value if type(value) is int and 0 <= value <= maximum else None

    duration = metrics.get("duration_seconds")
    if type(duration) not in {int, float} or not math.isfinite(duration) or not 0 <= duration <= 86400:
        duration = None
    validation = report.validation or {}
    candidate_hash = validation.get("candidate_sha256")
    if not isinstance(candidate_hash, str) or not re.fullmatch(r"[a-f0-9]{64}", candidate_hash):
        candidate_hash = None
    documents = [o["document"] for o in report.observations if isinstance(o.get("document"), dict)]
    return {
        "version": 1,
        # The owning FeedTask/JobItem supplies task/request association; no model IDs.
        "generation": generation,
        "status": result.status if result.status in STATUSES else "unknown",
        "stop_reason": result.stop_reason if result.stop_reason in STOP_REASONS else "unknown",
        "issue_count": len(result.issues),
        "issues_truncated": len(result.issues) > 16,
        "issues": [
            {
                "code": issue.code if issue.code in ISSUE_CODES else "unknown",
                "item_index": item_indices.get(issue.item_id),
            }
            for issue in result.issues[:16]
        ],
        "item_count": len(result.items),
        "items_without_author": sum(not item.author for item in result.items),
        "items_without_publication": sum(item.published_at is None for item in result.items),
        "items_without_introduction": sum(
            item.introduction_kind is None for item in result.items
        ),
        "source_author_present": bool(result.source_author),
        "observation_count": len(report.observations),
        "truncated_body_observations": sum(d.get("body_truncated") is True for d in documents),
        "complete_body_observations": sum(d.get("body_truncated") is False for d in documents),
        "content_audit_matched": (report.content_audit or {}).get("matched") is True,
        "candidate_validated": validation.get("valid") is True,
        "candidate_sha256": candidate_hash,
        "execution_failed": report.execution_error is not None,
        "execution_reason": (
            report.execution_reason
            if report.execution_reason in REASONS
            else "unknown" if report.execution_reason is not None else None
        ),
        "tab_closed": report.tab_closed is True,
        "model_gpt_6_1_sol_confirmed": runtime.get("model") == "gpt-6.1-sol",
        "app_server_stdio_confirmed": runtime.get("protocol") == "app-server/stdio",
        "duration_seconds": duration,
        "actions": count("actions", 1000),
        "scrolls": count("scrolls", 100),
        "validations": count("validations", 3),
    }


class BrowserFetchError(FetchError):
    """Persist internal facts in the existing JSON error; public ErrorInfo stays unchanged."""

    def __init__(self, error, details):
        super().__init__(error.code, error.message, error.retryable, error.retry_after)
        self.details = details

    def json(self):
        return {**super().json(), "details": self.details}
