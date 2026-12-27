"""Fail-open, optional AI decisions for newly collected feed entries."""

import logging
import os

from myrss.config import settings

log = logging.getLogger("myrss.feed_filter")


def openai_credentials():
    """Resolve the OpenAI-compatible key without falling back to another backend."""
    config = settings()
    if config.openai_api_key:
        if value := config.openai_api_key.get_secret_value():
            return value
    return os.getenv("OPENAI_API_KEY") or os.getenv("DASHSCOPE_API_KEY") or None


def _keep(reason):
    return {"decision": "keep", "reason": reason}


def validate_decision(value):
    """Validate the provider envelope and normalize its short reason."""
    if not isinstance(value, dict) or set(value) != {"decision", "reason"}:
        raise ValueError("invalid filter response shape")
    if value["decision"] not in {"keep", "skip"}:
        raise ValueError("invalid filter decision")
    reason = value["reason"]
    if not isinstance(reason, str) or not reason.strip() or len(reason) > 80:
        raise ValueError("invalid filter reason")
    return {"decision": value["decision"], "reason": reason.strip()}


def decide(prompt, entry, *, key=None):
    """Classify one entry using the existing OpenAI-compatible JSON request path.

    Any credential, network, provider, or validation error returns ``keep``. The
    caller can therefore safely leave the article in the normal pipeline.
    """
    if not isinstance(prompt, str) or not prompt.strip():
        return _keep("未启用筛选")
    key = key if key is not None else openai_credentials()
    if not key:
        log.warning("feed_filter_fail_open reason=credentials_unavailable")
        return _keep("筛选模型不可用，默认保留")
    try:
        # Import lazily to keep collection and API startup independent of the
        # translation provider and to make the request path easy to stub in tests.
        from myrss.translation import request_batch_openai

        value = request_batch_openai([{
            "index": 0,
            "source_text": entry.get("content_excerpt", ""),
            "_feed_filter": True,
            "filter_prompt": prompt.strip(),
            "article_title": entry.get("title", ""),
            "article_summary": entry.get("summary", ""),
            "content_excerpt": (
                entry.get("content_text") or entry.get("content_html") or ""
            )[:1500],
        }], key)
        return validate_decision(value)
    except Exception as exc:
        # Provider responses and exceptions can contain article data or secrets.
        log.warning("feed_filter_fail_open error_type=%s", type(exc).__name__)
        return _keep("筛选请求异常，默认保留")


def apply(prompt, entry):
    """Return an entry annotated for durable storage when the decision is skip."""
    decision = decide(prompt, entry)
    if decision["decision"] != "skip":
        return entry
    return {**entry, "stage": "filtered", "filter_reason": decision["reason"]}
