import json
from pathlib import Path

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
