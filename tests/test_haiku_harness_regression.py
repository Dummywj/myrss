"""Fixed Haiku responses. Run this file against any compatible checkout via PYTHONPATH."""

import io
import json
from dataclasses import dataclass
from unittest.mock import patch
from urllib.error import HTTPError

import pytest

from myrss import translation as tr
from myrss.config import Settings
from myrss.translation_dom import prepare, render


@dataclass(frozen=True)
class Case:
    name: str
    source: str
    drafts: tuple[str, ...]
    rendered: str = ""
    failure: str = ""
    recovery: tuple[str, ...] = ()
    body_calls: tuple[int, ...] | None = None


PLAIN = "<p>The researchers published the results.</p>"
PLAIN_DRAFT = "[[N0]]研究人员发布了结果。[[/N0]]"
PLAIN_ZH = "<p>研究人员发布了结果。</p>"
PAIR = PLAIN + "<p>The results confirmed the hypothesis.</p>"
PAIR_DRAFT = (PLAIN_DRAFT, "[[N1]]结果证实了假设。[[/N1]]")
PAIR_ZH = PLAIN_ZH + "<p>结果证实了假设。</p>"
LINK = '<p>See <a href="/release">version 3.2.1</a> after 12 tests.</p>'
LINK_DRAFT = "[[N0]]完成 12 次测试后参阅[[/N0]][[N1]]3.2.1 版[[/N1]][[N2]]。[[/N2]]"
LINK_ZH = '<p>完成 12 次测试后参阅<a href="/release">3.2.1 版</a>。</p>'
CASES = (
    Case("clean", PLAIN, (PLAIN_DRAFT,), PLAIN_ZH),
    Case("adjacent-number", "<p>We confirmed the result <em>after 012 tests</em>.</p>",
         ("[[N0]]经过 12 次测试，[[/N0]][[N1]]我们确认了结果[[/N1]][[N2]]。[[/N2]]",),
         "<p>经过 12 次测试，<em>我们确认了结果</em>。</p>"),
    Case("linked-number-stays", LINK, (LINK_DRAFT,), LINK_ZH),
    Case("single-slot-recovery", PLAIN, ("[[N97]]研究人员发布了结果。[[/N97]]",), PLAIN_ZH,
         recovery=("研究人员发布了结果。",), body_calls=(1,)),
    Case("multi-slot-recovery", LINK, ("[[N1]]版本[[/N1]][[N0]]参阅[[/N0]]",), LINK_ZH,
         recovery=("完成 12 次测试后参阅", "3.2.1 版", "。"), body_calls=(1,)),
    Case("malformed-retry", PLAIN, (PLAIN_DRAFT,), PLAIN_ZH, "json-once", body_calls=(1, 1)),
    Case("malformed-split", PAIR, PAIR_DRAFT, PAIR_ZH, "json", body_calls=(2, 2, 2, 1, 1)),
    Case("invalid-tool-split", PAIR, PAIR_DRAFT, PAIR_ZH, "tool", body_calls=(2, 2, 2, 1, 1)),
    Case("truncation-split", PAIR, PAIR_DRAFT, PAIR_ZH, "max_tokens", body_calls=(2, 1, 1)),
    Case("http-500-retry", PLAIN, (PLAIN_DRAFT,), PLAIN_ZH, "500-once", body_calls=(1, 1)),
    Case("http-504-split", PAIR, PAIR_DRAFT, PAIR_ZH, "504", body_calls=(2, 2, 2, 2, 2, 2, 1, 1)),
    Case("number-omitted", "<p>The team ran 12 tests.</p>", ("[[N0]]团队进行了测试。[[/N0]]",)),
    Case("number-added", PLAIN, ("[[N0]]研究人员发布了 12 项结果。[[/N0]]",)),
    Case("number-duplicated", "<p>The team ran 12 tests.</p>",
         ("[[N0]]团队进行了 12 次又 12 次测试。[[/N0]]",)),
    Case("link-number-moved", LINK,
         ("[[N0]]完成 12 次测试后参阅 3.2.1[[/N0]][[N1]]版本[[/N1]][[N2]]。[[/N2]]",)),
    Case("link-number-imported", LINK,
         ("[[N0]]测试后参阅[[/N0]][[N1]]3.2.1 版和 12 次测试[[/N1]][[N2]]。[[/N2]]",)),
    Case("empty-link-label", '<p>Read <a href="/publication">The</a> today.</p>',
         ("[[N0]]今天阅读《The》[[/N0]][[N1]][[/N1]][[N2]]。[[/N2]]",)),
    Case("bad-single-slot-recovery", PLAIN, ("[[N99]]发布结果。[[/N99]]",),
         recovery=("[[N42]]发布了 12 项结果。",)),
    Case("untranslated-prose", PLAIN, ("[[N0]]The researchers published the results.[[/N0]]",)),
    Case("html-injection", PLAIN, ("[[N0]]<b>研究人员发布了结果。</b>[[/N0]]",)),
    Case("refusal", PLAIN, (PLAIN_DRAFT,), failure="refusal", body_calls=(1,)),
    Case("truncation-singleton", PLAIN, (PLAIN_DRAFT,), failure="max_tokens-single", body_calls=(1,)),
    Case("permanent-401", PLAIN, (PLAIN_DRAFT,), failure="401", body_calls=(1,)),
    Case("exhausted-429", PAIR, PAIR_DRAFT, failure="429", body_calls=(2,) * 6),
)


def run_case(case):
    _, blocks, _ = prepare(case.source)
    body_calls, recovery_calls = [], []
    config = Settings(_env_file=None, translation_backend="haiku", haiku_transport="api",
                      translation_batch_chars=2000)

    def dispatch(batch, key):
        if batch[0].get("_inline_recovery"):
            recovery_calls.append(len(batch[0]["recovery_context"]["paragraphs"]))
        else:
            body_calls.append(len(batch))
        return tr.request_batch_haiku(batch, key)

    def reply(request, **kwargs):
        payload = json.loads(request.data)
        tool = payload["tool_choice"]["name"]
        user = payload["messages"][0]["content"][-1]["text"]
        if tool == "submit_inline_recovery":
            paragraph, = json.loads(user)["paragraphs"]
            result = {"translations": []}
            if case.recovery:
                result["translations"].append({
                    "index": paragraph["index"],
                    "slots": [{"slot_id": source["slot_id"], "translated_text": translated}
                              for source, translated in zip(paragraph["source_slots"],
                                                            case.recovery, strict=True)],
                })
        else:
            marked_rows = json.loads(user.split("<blocks>\n", 1)[1].split("\n</blocks>", 1)[0])
            result = {"blocks": [{"index": row["index"], "translated_text": case.drafts[row["index"]]}
                                 for row in marked_rows]}
        stop_reason = "tool_use"
        failure = case.failure
        if tool == "submit_translations":
            if (failure == "json" and len(marked_rows) > 1
                    or failure == "json-once" and len(body_calls) == 1):
                return io.BytesIO(b"{")
            if failure == "tool" and len(marked_rows) > 1:
                tool = "unexpected_tool"
            if failure == "refusal":
                stop_reason = "refusal"
            if failure == "max_tokens-single" or failure == "max_tokens" and len(marked_rows) > 1:
                stop_reason = "max_tokens"
            if (failure in {"401", "429"} or failure == "504" and len(marked_rows) > 1
                    or failure == "500-once" and len(body_calls) == 1):
                raise HTTPError(request.full_url, int(failure.split("-")[0]), "synthetic", None, None)
        return io.BytesIO(json.dumps({
            "stop_reason": stop_reason,
            "content": [{"type": "tool_use", "name": tool, "input": result}],
        }).encode())

    with (
        patch.object(tr, "settings", return_value=config),
        patch.object(tr, "anthropic_credentials", return_value=("mock", "https://mock.invalid")),
        patch.object(tr, "urlopen", side_effect=reply),
        patch.object(tr, "budgeted_request", side_effect=dispatch),
        patch.object(tr.time, "sleep"),
        patch.object(tr, "backoff_sleep"),
    ):
        translated = tr.translate_document(
            blocks, "mock", "输出校验", sender=tr.limited_request,
            enable_prepass=False, enable_reflect=False,
        )
    state = tr.status(translated)
    output = render(case.source, translated) if state == "done" else ""
    return state, output, tuple(body_calls), tuple(recovery_calls)


def passes(case, result):
    state, output, body_calls, recovery_calls = result
    if state != ("done" if case.rendered else "failed") or output != case.rendered:
        return False
    if case.body_calls is not None and body_calls != case.body_calls:
        return False
    return True


@pytest.mark.parametrize("case", CASES, ids=lambda case: case.name)
def test_haiku_harness_regression(case):
    result = run_case(case)
    assert passes(case, result)


if __name__ == "__main__":
    for case in CASES:
        result = run_case(case)
        state, output, body, recovery = result
        correct = passes(case, result)
        print(f"{case.name}\t{'completion' if case.rendered else 'protection'}\t"
              f"{'pass' if correct else 'fail'}\t{state}\tbody={body}\trecovery={recovery}")
