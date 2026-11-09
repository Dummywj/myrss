"""Build explicitly synthetic extraction fixtures beside real HTTP recordings."""

import html
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
OUT = ROOT / "tests/fixtures/model_eval"
SOURCES = [
    ("zhihu", "yahah-97", "yahah"),
    ("zhihu", "91-53-41-34", "91-53-41-34"),
    ("zhihu", "deepseek-75", "DeepSeek"),
    ("bilibili", "67079745", "玄离199"),
    ("bilibili", "38061207", "Git源宝"),
]


def build():
    cases = []
    for index, (platform, creator, author) in enumerate(SOURCES):
        url = (
            f"https://www.zhihu.com/people/{creator}/activities"
            if platform == "zhihu"
            else f"https://space.bilibili.com/{creator}/video"
        )
        # Deliberately fictional, never represented as captured creator publications.
        items = []
        for n in range(3):
            item_id = f"eval-{creator}-{n + 1}"
            items.append(
                dict(
                    title=f"离线测试 {n + 1}：模型与工具",
                    published_at=f"2026-10-{30 - n:02}T08:00:00+00:00",
                    author=author,
                    summary=f"受控夹具第 {n + 1} 条，测试中文字段提取。",
                    url=(
                        f"https://www.zhihu.com/pin/{9000000000000000000 + index * 10 + n}"
                        if platform == "zhihu"
                        else f"https://www.bilibili.com/video/BV1Eval{index}{n:03}"
                    ),
                    platform_item_id=item_id,
                    content_type="post" if platform == "zhihu" else "video",
                )
            )
        boundary = index % 2 == 0
        task = dict(
            schema_version="1.0",
            task_id=f"eval-{creator}",
            target=dict(platform=platform, creator_id=creator, url=url),
            since=items[1 if index == 0 else 2]["published_at"] if boundary else None,
            known_urls=[],
            known_item_ids=[],
            content_types=["post", "video"],
            limits=dict(max_items=10, max_pages=2, timeout_seconds=180),
        )
        pages = []
        for number, group in enumerate([items[:2], items[2:]], 1):
            cards = []
            for i in group:
                cards.append(
                    '<article data-id="'
                    + i["platform_item_id"]
                    + '" data-type="'
                    + i["content_type"]
                    + '"><h2>'
                    + html.escape(i["title"])
                    + '</h2><a href="'
                    + i["url"]
                    + '">详情</a><span class="author">'
                    + html.escape(i["author"])
                    + '</span><time datetime="'
                    + i["published_at"]
                    + '">'
                    + i["published_at"]
                    + "</time><p>"
                    + html.escape(i["summary"])
                    + "</p></article>"
                )
            pages.append(
                dict(
                    url=url,
                    page=number,
                    has_next=number == 1,
                    content='<main data-fixture="synthetic">' + "".join(cards) + "</main>",
                )
            )
        cases.append(
            dict(
                id=task["task_id"],
                provenance="SYNTHETIC controlled extraction, not actual creator posts",
                task=task,
                pages=pages,
                expected_items=items[: 1 if index == 0 else 2] if boundary else items,
                expected_stop="since_boundary" if boundary else "end_of_list",
                expected_pages=1 if index == 0 else 2,
            )
        )
    # Real captures remain independent cases: empty response must not acquire invented posts.
    for record in json.loads((OUT / "raw/manifest.json").read_text()):
        base = next(c for c in cases if c["task"]["target"]["creator_id"] == record["creator"])
        task = json.loads(json.dumps(base["task"]))
        task["task_id"] += "-http"
        task["since"] = None
        content = (OUT / "raw" / f"{record['creator']}.body").read_text()
        cases.append(
            dict(
                id=task["task_id"],
                provenance="HTTP capture; see raw/manifest.json",
                task=task,
                pages=[
                    dict(
                        url=task["target"]["url"],
                        page=1,
                        has_next=False,
                        http_status=record["http_status"],
                        content=content,
                    )
                ],
                expected_items=[],
                expected_stop="end_of_list",
                expected_pages=1,
            )
        )
    (OUT / "cases.json").write_text(json.dumps(cases, ensure_ascii=False, indent=2) + "\n")
    (OUT / "README.md").write_text("""# Offline model evaluation fixtures

`raw/` contains five anonymous curl API responses; `pages/` contains a second low-frequency attempt at public list pages / alternative public APIs. Manifests record URLs, HTTP status and SHA256; no cookies or login headers were used. The Zhihu APIs returned empty data, the public pages returned 403, and Bilibili returned 412. These responses do not establish that creators have no posts.

`cases.json` includes five explicitly SYNTHETIC extraction cases, each with two pages and three fictional cards. Three cases stop at an exact since equality: one on page one (page two must remain unread), two on page two; the other two exhaust both pages. The five recorded HTTP cases measure empty/blocked handling separately. Synthetic card titles, dates and identifiers are invented and must never be published or counted as real creator recall. There are no saved creator HTML pages in the checked-in repository; previous acceptance reports contain aggregate metrics, not replayable page content.

The mock Pi extension reads only the selected case's pages, never its expected items. It implements navigate/read/next entirely in memory and has no HTTP or OpenCLI backend. Ground truth is used only by the external scorer after Pi exits. Run `python scripts/model_eval/capture.py` to refresh API recordings (network), `python scripts/model_eval/build_fixtures.py`, then `.venv/bin/python scripts/model_eval/run.py` (model endpoints only). The report identifies scenario scope and cannot certify live browser capability.
""")
    return cases


if __name__ == "__main__":
    build()
