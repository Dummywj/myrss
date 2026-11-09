import time

import pytest

from myrss.agent_contract import Policy
from myrss.browser_gateway import DOCUMENT_STATE_JS, OpenCLI
from myrss.browser_security import BrowserExecutionError, Budget, NavigationPolicy
from myrss.collector import FetchError

A = "https://www.bilibili.com/video/BVArticleA"
B = "https://www.bilibili.com/video/BVArticleB"


def state(url, generation, ready="complete"):
    return {"document_href": url, "document_time_origin": generation, "document_ready_state": ready}


def backend(states, pages=()):
    value = object.__new__(OpenCLI)
    value.budget = Budget(Policy(max_duration_seconds=60))
    value.body_offset = 0
    value.document = state(B, 101)
    value.detail_navigation = True
    value.document_read_started = False
    value._owned = lambda: None
    states, pages = iter(states), iter(pages)

    def command(operation, script):
        assert operation == "eval"
        if script == DOCUMENT_STATE_JS:
            return next(states)
        if script.startswith("setTimeout(() => location.replace("):
            return True
        assert "bodyText" in script
        return next(pages)

    value.command = command
    return value


def test_navigation_waits_for_new_document_at_actual_target():
    value = backend(
        [state(A, 100), state(A, 100), state(B, 100), state(B, 101, "loading"), state(B, 101)]
    )
    assert value.navigate_owned(B, detail=True) == B
    assert value.document == state(B, 101)


def test_redirect_to_different_content_fails_even_after_new_document(monkeypatch):
    value = backend([state(A, 100), state(A, 101)])
    stamp = time.monotonic()
    clock = iter([stamp, stamp + 21])
    monkeypatch.setattr("myrss.browser_gateway.time.monotonic", lambda: next(clock))
    with pytest.raises(BrowserExecutionError) as caught:
        value.navigate_owned(B, detail=True)
    assert caught.value.code == "navigation_unconfirmed"


@pytest.mark.parametrize(
    "page,after",
    [
        (state(A, 100), state(A, 100)),
        (state(B, 101), state(A, 102)),
        (state(B, 102), state(B, 102)),
    ],
)
def test_read_rejects_stale_wrong_or_replaced_document(page, after):
    value = backend([after], [{**page, "body": "正文", "body_truncated": True}])
    with pytest.raises(BrowserExecutionError) as caught:
        value.read_page()
    assert caught.value.code == "document_changed"
    assert value.body_offset == 0


def test_consecutive_chunks_cannot_cross_same_url_document_reload():
    value = backend(
        [state(B, 101), state(B, 102)],
        [
            {**state(B, 101), "body": "a" * 6000, "body_truncated": True},
            {**state(B, 102), "body": "b" * 100, "body_truncated": False},
        ],
    )
    assert len(value.read_page()["body"]) == 6000
    with pytest.raises(BrowserExecutionError) as caught:
        value.read_page()
    assert caught.value.code == "document_changed"
    assert value.body_offset == 6000


def test_tracking_query_and_explicit_same_answer_alias_remain_valid():
    url = "https://www.zhihu.com/question/123/answer/456"
    actual = "https://www.zhihu.com/answer/456?utm=tracking"
    value = backend(
        [state(actual, 101)], [{**state(actual, 101), "body": "正文", "body_truncated": False}]
    )
    value.document = state(url, 101)
    assert value.read_page()["body"] == "正文"


def test_navigation_reasons_separate_dns_and_origin_without_raw_addresses():
    def resolver(*args):
        raise FetchError("dns_error", "private resolver diagnostics must not be logged")

    policy = NavigationPolicy(B, resolver=resolver)
    with pytest.raises(BrowserExecutionError) as caught:
        policy.check(B)
    assert caught.value.reason == "dns_error"
    assert "private resolver" not in str(caught.value)
    with pytest.raises(BrowserExecutionError) as caught:
        policy.check("https://space.bilibili.com/123/video")
    assert caught.value.reason == "origin_mismatch"
