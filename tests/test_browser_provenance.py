import json
from pathlib import Path

import pytest

from myrss.agent_contract import BrowserResult
from myrss.browser_content import article_entries, audit_content
from myrss.browser_dates import publication_date


def sample(site="zhihu"):
    value = json.loads(
        (Path(__file__).parents[1] / "examples/browser-agent-result.json").read_text()
    )
    value.update(page_type="list", source_author="真实作者")
    value["assets"] = []
    value["target_url"] = "https://www.zhihu.com/people/test/activities"
    item = value["items"][0]
    item["url"] = "https://www.zhihu.com/question/123/answer/456"
    item.update(
        author="真实作者",
        published_at="2026-10-22T04:00:01Z",
        published_evidence="2026-10-22 12:00:01",
        evidence_ids=["detail"],
    )
    item["blocks"] = [{"type": "text", "text": "真实原始正文内容。" * 20}]
    item.update(
        introduction="这是一段根据实际文章正文理解生成的简短中文介绍，保留文章主题并概括核心论点。",
        introduction_kind="generated",
    )
    observation = dict(
        source_url=item["url"],
        text="真实作者 " + item["title"] + " 2026-10-22 12:00:01",
        body=item["blocks"][0]["text"],
        authors=["真实作者"],
        dates=[],
        links=[{"url": item["url"], "text": item["title"]}],
        images=[],
    )
    if site == "bili":
        value["target_url"] = "https://space.bilibili.com/123/video"
        item.update(
            url="https://www.bilibili.com/video/BVtest",
            introduction_kind="video_description",
            introduction="真实多行简介\n第二行",
        )
        observation.update(
            source_url=item["url"],
            description=item["introduction"],
            description_present=True,
            publication_text="2026-10-22 12:00:01",
            links=[{"url": item["url"], "text": item["title"]}],
        )
    return value, observation


def test_generated_introduction_separate_from_verbatim_body():
    value, observation = sample()
    result = BrowserResult.model_validate(value)
    assert audit_content(result, {"detail": observation})["matched"]
    assert result.items[0].introduction not in observation["body"]
    entry = article_entries(result)["entries"][0]
    assert entry["summary"] == result.items[0].introduction
    assert entry["content_text"] == "文章简介\n\n" + entry["summary"]
    observation["body"] = "列表文字不足以支撑摘要"
    assert not audit_content(result, {"detail": observation})["matched"]


def test_bili_description_exact_empty_and_missing_node():
    value, observation = sample("bili")
    assert audit_content(BrowserResult.model_validate(value), {"detail": observation})["matched"]
    value["items"][0]["introduction"] = "播放量100万"
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation})[
        "matched"
    ]
    value["items"][0]["introduction"] = ""
    observation["description"] = ""
    result = BrowserResult.model_validate(value)
    assert audit_content(result, {"detail": observation})["matched"]
    entry = article_entries(result)["entries"][0]
    assert entry["summary"] == entry["content_text"] == ""
    observation["description_present"] = False
    assert not audit_content(result, {"detail": observation})["matched"]


def test_publication_and_author_require_detail_provenance():
    value, observation = sample()
    value["items"][0]["published_evidence"] = "10月22日"
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation})[
        "matched"
    ]
    value["items"][0]["published_evidence"] = "2026-10-22 12:00:01"
    value["items"][0]["author"] = "编造作者"
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation})[
        "matched"
    ]
    value["items"][0]["author"] = "真实作者"
    value["items"][0]["published_at"] = publication_date("2099-10-22 12:00:01")
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation})[
        "matched"
    ]


def test_generated_introduction_requires_complete_fixed_body_chunks():
    value, first = sample()
    first.update(body_total=240, body_offset=0, body_truncated=True, body="真实原始正文内容。" * 20)
    # A prefix cannot support a claim of having understood the complete body.
    first["body_total"] = len(first["body"]) + 100
    result = BrowserResult.model_validate(value)
    assert not audit_content(result, {"detail": first})["matched"]
    second = {
        **first,
        "body_offset": len(first["body"]),
        "body": "续文" * 50,
        "body_truncated": False,
    }
    value["items"][0]["evidence_ids"].append("chunk2")
    assert audit_content(BrowserResult.model_validate(value), {"detail": first, "chunk2": second})[
        "matched"
    ]


def test_edit_time_is_not_original_publication():
    value, observation = sample()
    observation["text"] = "真实作者 " + value["items"][0]["title"] + "\n编辑于 2026-10-22 12:00:01"
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation})[
        "matched"
    ]


def test_backfill_success_requires_every_assigned_identity():
    from myrss.browser_runner import make_task

    value, observation = sample()
    assigned = value["items"][0]["url"]
    task = make_task(value["target_url"], backfill_urls=[assigned, "https://www.zhihu.com/pin/123"])
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation}, task)[
        "matched"
    ]
    value["status"] = "partial"
    value["issues"] = [
        {"code": "extraction_incomplete", "message": "Assigned URL remains unread", "item_id": None}
    ]
    assert audit_content(BrowserResult.model_validate(value), {"detail": observation}, task)[
        "matched"
    ]
    task = make_task(value["target_url"], backfill_urls=["https://www.zhihu.com/pin/123"])
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation}, task)[
        "matched"
    ]


def test_listing_author_cannot_replace_different_detail_author():
    value, observation = sample()
    listing = {**observation, "source_url": value["target_url"]}
    observation = {
        **observation,
        "text": value["items"][0]["title"] + " 2026-10-22 12:00:01",
        "authors": ["正文作者"],
    }
    value["items"][0]["evidence_ids"].append("listing")
    assert not audit_content(
        BrowserResult.model_validate(value), {"detail": observation, "listing": listing}
    )["matched"]


def test_fixed_footer_publication_can_supply_long_article_date_but_not_edit_time():
    value, observation = sample()
    observation["text"] = "真实作者 " + value["items"][0]["title"]
    observation["publication_text"] = "发布于 2026-10-22 12:00:01"
    value["items"][0]["published_evidence"] = observation["publication_text"]
    assert audit_content(BrowserResult.model_validate(value), {"detail": observation})["matched"]
    observation["publication_text"] = "编辑于 2026-10-22 12:00:01"
    value["items"][0]["published_evidence"] = "2026-10-22 12:00:01"
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation})[
        "matched"
    ]


def test_requested_b_cannot_borrow_a_body_date_author_or_description():
    value, detail = sample("bili")
    listing = {**detail, "source_url": value["target_url"], "body": "", "description": ""}
    detail.update(
        source_url="https://www.bilibili.com/video/BVDifferentArticle",
        requested_url=value["items"][0]["url"],
        links=[],
    )
    value["items"][0]["evidence_ids"] = ["listing", "wrong_detail"]
    result = audit_content(
        BrowserResult.model_validate(value), {"listing": listing, "wrong_detail": detail}
    )
    assert not result["matched"]
    assert {e["path"] for e in result["errors"]} >= {
        "$.items[0].published_at",
        "$.items[0].author",
        "$.items[0].introduction",
    }


def test_chunks_from_different_document_generations_cannot_form_one_body():
    value, first = sample()
    first.update(document_time_origin=100, body_total=280, body_offset=0, body_truncated=True)
    second = {
        **first,
        "document_time_origin": 101,
        "body_offset": len(first["body"]),
        "body": "续文" * 50,
        "body_truncated": False,
    }
    value["items"][0]["evidence_ids"].append("second")
    assert not audit_content(
        BrowserResult.model_validate(value), {"detail": first, "second": second}
    )["matched"]


def test_only_explicit_same_answer_alias_is_accepted():
    from myrss.browser_content import content_identity

    assert content_identity("https://www.zhihu.com/answer/456?x=1") == content_identity(
        "https://www.zhihu.com/question/123/answer/456/"
    )
    assert content_identity("https://www.zhihu.com/answer/999") != content_identity(
        "https://www.zhihu.com/question/123/answer/456"
    )
    assert content_identity("https://www.bilibili.com/video/BVone") != content_identity(
        "https://www.bilibili.com/video/BVtwo"
    )


def test_sanitized_body_coverage_uses_trusted_original_ranges_and_rejects_gaps():
    from myrss.browser_security import sanitize

    value, first = sample()
    first["body"] += " https://example.com/read#section\nCookie: x"
    first.update(
        body_offset=0,
        body_end=len(first["body"]),
        body_total=len(first["body"]),
        body_truncated=False,
    )
    sanitized = sanitize(first)
    assert len(sanitized["body"]) != first["body_total"]
    assert audit_content(BrowserResult.model_validate(value), {"detail": sanitized})["matched"]
    assert "#section" not in sanitized["body"] and "Cookie: x" not in sanitized["body"]
    second = {
        **sanitized,
        "body_offset": first["body_total"] + 1,
        "body_end": first["body_total"] + 10,
        "body_total": first["body_total"] + 10,
        "body": "续文",
    }
    sanitized.update(body_total=second["body_total"], body_truncated=True)
    value["items"][0]["evidence_ids"].append("second")
    assert not audit_content(
        BrowserResult.model_validate(value), {"detail": sanitized, "second": second}
    )["matched"]


def test_unknown_new_date_at_watermark_cannot_claim_completed_scan():
    from myrss.browser_runner import make_task

    value, observation = sample()
    item = value["items"][0]
    item["published_at"] = item["published_evidence"] = None
    task = make_task(value["target_url"], watermark=publication_date("2026-10-20 12:00:00"))
    assert not audit_content(BrowserResult.model_validate(value), {"detail": observation}, task)[
        "matched"
    ]
    task.known_urls = [item["url"]]
    assert audit_content(BrowserResult.model_validate(value), {"detail": observation}, task)[
        "matched"
    ]
    task.known_urls = []
    value.update(
        status="partial",
        issues=[
            {
                "code": "extraction_incomplete",
                "message": "Unknown publication date remains unresolved",
                "item_id": None,
            }
        ],
    )
    assert audit_content(BrowserResult.model_validate(value), {"detail": observation}, task)[
        "matched"
    ]


@pytest.mark.parametrize(
    "case",
    [
        "complete",
        "short_prefix",
        "long_body_prefix",
        "truncated",
        "missing_end",
        "not_from_zero",
        "too_short",
    ],
)
def test_complete_short_body_exception_requires_whole_confirmed_body(case):
    value, observation = sample()
    body = "真实短正文包含完整观点，说明作者退出学术圈的三个阶段以及个人近况。"
    observation.update(
        body=body,
        body_offset=0,
        body_end=len(body),
        body_total=len(body),
        body_truncated=False,
        document_time_origin=100,
    )
    value["items"][0]["blocks"] = [{"type": "text", "text": body}]
    if case == "short_prefix":
        value["items"][0]["blocks"][0]["text"] = body[:20]
    elif case == "long_body_prefix":
        observation.update(body=body * 4, body_end=len(body) * 4, body_total=len(body) * 4)
    elif case == "truncated":
        observation.update(body_total=len(body) + 10, body_truncated=True)
    elif case == "missing_end":
        observation.pop("body_end")
    elif case == "not_from_zero":
        observation.update(body_offset=1, body_end=len(body) + 1, body_total=len(body) + 1)
    elif case == "too_short":
        observation.update(body="真实仅有七个字", body_end=7, body_total=7)
        value["items"][0]["blocks"][0]["text"] = observation["body"]
    assert audit_content(BrowserResult.model_validate(value), {"detail": observation})[
        "matched"
    ] is (case == "complete")
