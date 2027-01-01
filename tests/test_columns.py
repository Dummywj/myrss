import json
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from hashlib import sha256
from pathlib import Path

import pytest
from lxml import html
from PIL import Image
from sqlalchemy import func, select
from sqlalchemy.orm import Session

from myrss import fulltext_backfill, pipeline, translation, worker, zh_typography_backfill
from myrss.article_dedupe import dedupe
from myrss.column_markdown import render_markdown
from myrss.columns import (
    COLUMN_CATALOG,
    COLUMN_GROUP_NAME,
    ColumnLesson,
    ColumnSeries,
    list_columns,
    publish_lesson,
    setup_column,
)
from myrss.db import engine
from myrss.display import sanitize_html
from myrss.imagestore import path_for, read
from myrss.models import (
    Article,
    ArticleFeed,
    ArticleReadingPosition,
    ArticleState,
    Feed,
    FeedTask,
    Group,
    Job,
    Subscription,
    User,
    now,
)

SLUG = "modern-networking"
SCRIPT = "   [A]  <-->  [B]  &  [C]\n\n\tprintf '%s\\n' 'x < y && y > z'  \n"
MARKDOWN = (
    "# 课程 **标题**\n\n"
    "## 起点\n\n这里是 **重点**、*斜体* 和 `a < b & c`。\n\n"
    "### 拓扑\n\n"
    "```sh\n" + SCRIPT + "```\n\n"
    "#### 注意事项\n\n"
    "> 保留缩进。\n> \n> - 记下变更\n\n"
    "- 条目一\n  - 子项\n- 条目二\n\n"
    "3. 第一项\n4. 第二项\n\n"
    "| 协议 | 说明 |\n| :--- | ---: |\n| DNS | `a\\|b` |\n\n"
    "---\n\n"
    "[文档](https://example.org/path) 与 [无效链接](javascript:alert(1))\n"
)


def test_setup_idempotent_and_multiple_series(db, monkeypatch):
    first = COLUMN_CATALOG[SLUG]
    assert [lesson.number for lesson in first.lessons] == list(range(1, 17))
    assert list_columns(db)[0]["setup"] is False
    assert db.scalar(select(func.count()).select_from(User)) == 0

    sub, group, feed = setup_column(db, SLUG)
    assert group.name == COLUMN_GROUP_NAME and group.parent_id is None
    assert feed.collection_mode == "column"
    assert feed.feed_url == "myrss://column/modern-networking"
    assert sub.group_id == group.id
    assert sub.display_title == feed.title == first.title
    sub.display_title = "old"
    sub.group_id = None
    sub.paused = True
    db.commit()

    assert setup_column(db, SLUG) == (sub, group, feed)
    assert sub.display_title == first.title and sub.group_id == group.id
    assert sub.paused is True

    second = ColumnSeries("test-series", "示例", COLUMN_GROUP_NAME, (ColumnLesson(1, "起点"),))
    monkeypatch.setitem(COLUMN_CATALOG, second.slug, second)
    second_sub, second_group, second_feed = setup_column(db, second.slug)
    assert second_group.id == group.id and second_sub.group_id == group.id
    assert second_feed.id != feed.id
    db.commit()
    for model, count in ((Group, 1), (Feed, 2), (Subscription, 2)):
        assert db.scalar(select(func.count()).select_from(model)) == count


@pytest.mark.pipeline
def test_markdown_publication_and_apple_api(db, client, auth):
    result = publish_lesson(db, SLUG, 1, markdown=MARKDOWN, owner_name="test", title="DNS完整课程")
    db.commit()
    assert result == {
        "action": "created", "article_id": result["article_id"], "slug": SLUG,
        "lesson": 1, "title": "DNS完整课程", "dedupe_key": "column:modern-networking:lesson-01",
    }
    article = db.get(Article, result["article_id"])
    assert article.title == article.title_zh == result["title"]
    assert article.summary == article.summary_zh == "这里是 重点、斜体 和 a < b & c。"
    assert article.content_html == article.content_html_zh
    assert article.canonical_url == "myrss://column/modern-networking/lesson-01"
    assert article.url is None and article.author == COLUMN_GROUP_NAME
    assert article.platform == "column" and article.content_type == "column-lesson"
    assert (article.content_source, article.content_extent, article.stage) == ("feed", "full", "published")
    assert article.published_to_clients_at and article.published_at
    edge = db.scalar(select(ArticleFeed).where(ArticleFeed.article_id == article.id))
    assert edge.feed_id == article.feed_id
    body = html.fragment_fromstring(article.content_html, create_parent="div")
    assert body.xpath("./pre/code/text()") == [SCRIPT]
    assert SCRIPT in article.content_text
    assert "&lt;--&gt;" in article.content_html and "&amp;" in article.content_html
    assert not body.xpath(".//h1")
    assert body.xpath("./h2/text()|./h3/text()|./h4/text()") == ["起点", "拓扑", "注意事项"]
    assert body.xpath("./p/strong/text()|./p/em/text()|./p/code/text()") == ["重点", "斜体", "a < b & c"]
    assert body.xpath("./blockquote/ul/li/text()") == ["记下变更"]
    assert body.xpath("./ul/li/ul/li/text()") == ["子项"]
    assert body.xpath("./ol/@start") == ["3"]
    assert body.xpath("./table/thead/tr/th/text()") == ["协议", "说明"]
    assert body.xpath("./table/tbody/tr/td/code/text()") == ["a|b"]
    assert len(body.xpath("./hr")) == 1
    assert body.xpath("./p/a/@href") == ["https://example.org/path"]

    group = client.get("/api/v1/groups", headers=auth).json()["items"][0]
    assert group["name"] == COLUMN_GROUP_NAME
    subscription = client.get("/api/v1/subscriptions", headers=auth).json()["items"][0]
    assert subscription["group_id"] == group["id"]
    assert subscription["feed_url"] == "myrss://column/modern-networking"
    assert subscription["unread_count"] == 1
    page = client.get("/api/v1/articles", params={"group_id": group["id"]}, headers=auth)
    assert page.status_code == 200
    item, = page.json()["items"]
    assert item["id"] == article.id and item["title"] == item["title_zh"] == "DNS完整课程"
    detail = client.get(f"/api/v1/articles/{article.id}", headers=auth)
    assert detail.status_code == 200
    detail = detail.json()
    assert detail["title"] == detail["title_zh"] == result["title"]
    assert detail["summary"] == detail["summary_zh"] == article.summary
    assert detail["content_html"] == detail["content_html_zh"] == article.content_html
    assert detail["translation"] is None and detail["url"] is None
    assert detail["generation_model"] is None


@pytest.mark.pipeline
def test_publish_lesson_generation_model_and_idempotent_update(db, client, auth):
    created = publish_lesson(
        db, SLUG, 1, markdown="# 模型测试\n\n内容。", owner_name="test",
        model="  Gemini Helium  ",
    )
    db.commit()
    article = db.get(Article, created["article_id"])
    assert article.generation_model == "Gemini Helium"
    assert article.translation is None

    detail = client.get(f"/api/v1/articles/{article.id}", headers=auth)
    assert detail.status_code == 200
    payload = detail.json()
    assert payload["generation_model"] == "Gemini Helium"
    assert payload["translation"] is None

    publish_lesson(
        db, SLUG, 1, markdown="# 模型测试\n\n未传模型保持原值。", owner_name="test", replace=True,
    )
    db.commit()
    db.refresh(article)
    assert article.generation_model == "Gemini Helium"
    assert article.translation is None

    publish_lesson(
        db, SLUG, 1, markdown="# 模型测试\n\n更新模型。", owner_name="test",
        replace=True, model="Gemini Neon",
    )
    db.commit()
    db.refresh(article)
    assert article.generation_model == "Gemini Neon"
    assert client.get(f"/api/v1/articles/{article.id}", headers=auth).json()["generation_model"] == "Gemini Neon"

    publish_lesson(
        db, SLUG, 1, markdown="# 模型测试\n\n清空模型。", owner_name="test",
        replace=True, model="   ",
    )
    db.commit()
    db.refresh(article)
    assert article.generation_model is None
    cleared = client.get(f"/api/v1/articles/{article.id}", headers=auth).json()
    assert cleared["generation_model"] is None
    assert cleared["translation"] is None


def test_nested_fence_preserves_blank_lines_and_escaped_text(db):
    result = publish_lesson(
        db, SLUG, 1, markdown=(
            "- 拓扑\n\n"
            "  ````text\n"
            "    <A>\t&  <B>  \n"
            "   \n"
            "\n"
            "  ```\n"
            "  ````\n"
        ),
    )
    body = html.fragment_fromstring(db.get(Article, result["article_id"]).content_html)
    assert body.xpath("./li/pre/code/text()") == ["  <A>\t&  <B>  \n \n\n```\n"]


def test_markdown_figures_and_inline_images():
    markup, _ = render_markdown(
        '  ![A &amp; B < "C"](<diagram & notes.png> "A \\"quote\\"")  \n\n'
        "See ![detail](detail(1).png 'A &quot;quote&quot;') here.\n\n"
        "![](decorative.png)"
    )
    assert markup.splitlines() == [
        '<figure><img src="diagram &amp; notes.png" alt="A &amp; B &lt; &quot;C&quot;"'
        ' title="A &quot;quote&quot;"><figcaption>A &amp; B &lt; "C"</figcaption></figure>',
        '<p>See <img src="detail(1).png" alt="detail" title="A &quot;quote&quot;"> here.</p>',
        '<figure><img src="decorative.png" alt=""></figure>',
    ]


@pytest.mark.parametrize("base", ["", "https://example.org/lesson"])
def test_sanitizer_preserves_only_valid_stored_image_paths(base):
    url = f"/api/v1/images/{'a' * 64}.png"
    figure = (
        f'<figure><img src="{url}" alt="A &amp; B" title="Diagram">'
        '<figcaption>A &amp; B</figcaption></figure>'
    )
    invalid = (
        "/api/v1/images/bad.png",
        "/api/v1/images/../secret.png",
        " /api/v1/images/../secret.png",
        f"{url}?query=1",
        "javascript:alert(1)",
        "data:image/png;base64,AAAA",
        "file:///tmp/diagram.png",
        "javascript:/https%3a%2f%2fexample.org/image.png",
        "https://user:secret@example.org/image.png",
        "https://@example.org/image.png",
    )
    body = figure + "".join(f'<img src="{src}">' for src in invalid)
    assert sanitize_html(body, base) == figure
    assert sanitize_html('<img src="diagram.png">', "") == ""


def test_publish_lesson_stores_local_images_and_updates_cover(db, tmp_path, client, auth):
    assets = tmp_path / "assets"
    assets.mkdir()
    png, webp, jpeg, gif, avif, svg = (
        assets / name for name in (
            "diagram space.png", "webp.asset", "diagram.jpg", "diagram.gif", "diagram.avif",
            "diagram.svg",
        )
    )
    image = Image.new("RGB", (4, 3), "blue")
    large = Image.new("RGB", (800, 600), "blue")
    large.save(png)
    large.save(webp, "WEBP")
    image.save(jpeg)
    image.save(gif)
    image.save(avif)
    svg.write_text(
        '<svg xmlns="http://www.w3.org/2000/svg"><rect width="4" height="3"/></svg>',
        encoding="utf-8",
    )

    result = publish_lesson(
        db, SLUG, 1, owner_name="test", asset_dir=assets,
        markdown=(
            '![Diagram](<diagram space.png> "Diagram title")\n\n'
            "Compare ![WebP](webp.asset), ![JPEG](diagram.jpg), ![GIF](diagram.gif), "
            "![AVIF](diagram.avif), and ![SVG](diagram.svg)."
        ),
    )
    db.commit()
    article = db.get(Article, result["article_id"])
    body = html.fragment_fromstring(article.content_html, create_parent="div")
    urls = []
    files = ((png, "png"), (webp, "webp"), (jpeg, "jpg"), (gif, "gif"), (avif, "avif"), (svg, "svg"))
    for file, ext in files:
        data = file.read_bytes()
        name = f"{sha256(data).hexdigest()}.{ext}"
        assert read(name) == data
        urls.append(f"/api/v1/images/{name}")
    assert body.xpath(".//img/@src") == urls
    assert body.xpath(".//figure/img/@title") == ["Diagram title"]
    assert body.xpath(".//figcaption/text()") == ["Diagram"]
    assert article.cover_image_url == urls[0]
    cover = path_for(urls[0].rsplit("/", 1)[1])
    with Image.open(cover.with_suffix(".w240.jpg")) as thumbnail:
        assert thumbnail.size == (240, 180)
    assert not path_for(urls[1].rsplit("/", 1)[1]).with_suffix(".w240.webp").exists()
    assert article.content_html_zh == article.content_html
    response = client.get(urls[0], headers=auth)
    assert response.status_code == 200
    assert response.headers["content-type"] == "image/png"
    assert response.content == png.read_bytes()
    listed, = client.get("/api/v1/articles", headers=auth).json()["items"]
    assert listed["cover_image_url"] == urls[0]

    png.unlink()
    updated = publish_lesson(db, SLUG, 1, markdown=f"![Updated]({urls[0]})", replace=True)
    assert updated["article_id"] == article.id and updated["action"] == "updated"
    assert article.cover_image_url == urls[0] and urls[0] in article.content_html

    publish_lesson(db, SLUG, 1, markdown="Text only.", replace=True)
    assert article.cover_image_url is None


@pytest.mark.parametrize(("src", "error"), [
    ("../../etc/passwd", "outside the assets directory"),
    ("%2e%2e/sibling.png", "outside the assets directory"),
    ("outside.png", "outside the assets directory"),
    ("/tmp/image.png", "relative file path"),
    ("/api/v1/images/bad.png", "relative file path"),
    ("file:///tmp/image.png", "relative file path"),
    ("missing.png", "missing or is not a regular file"),
    ("directory.png", "missing or is not a regular file"),
    ("fake.png", "unsupported file type"),
    ("large.png", "size limit"),
])
def test_publish_lesson_rejects_invalid_local_images(db, tmp_path, monkeypatch, src, error):
    assets = tmp_path / "assets"
    assets.mkdir()
    outside = tmp_path / "sibling.png"
    Image.new("RGB", (1, 1)).save(outside)
    (assets / "outside.png").symlink_to(outside)
    (assets / "directory.png").mkdir()
    (assets / "fake.png").write_text("This is plain text.")
    (assets / "large.png").write_bytes(b"x" * 1025)
    monkeypatch.setenv("MYRSS_IMAGE_MAX_BYTES", "1024")
    with pytest.raises(ValueError, match=error):
        publish_lesson(db, SLUG, 1, markdown=f"![Diagram]({src})", asset_dir=assets)
    assert db.scalar(select(func.count()).select_from(Article)) == 0


def test_publish_lesson_requires_an_asset_directory(db):
    with pytest.raises(ValueError, match="require --file or --assets-dir"):
        publish_lesson(db, SLUG, 1, markdown="![Diagram](diagram.png)")


def test_html_publication_and_duplicate_replacement_preserves_reader_state(db, auth, client):
    first = publish_lesson(
        db, SLUG, 2, owner_name="test",
        body_html=(
            '<h2 onclick="unsafe()">递归</h2><p>DNS课程</p>'
            '<script>unsafe()</script><style>p{color:red}</style>'
            '<a href="guide#dns" target="_blank">站点</a>'
            '<img src="https://example.org/plot.png" onerror="unsafe()">'
            '<a href="javascript:unsafe()">链接</a>'
        ),
        url="https://example.org/series/",
    )
    db.commit()
    article = db.get(Article, first["article_id"])
    assert first["title"] == f"第 2 讲｜{COLUMN_CATALOG[SLUG].lessons[1].title}"
    body = article.content_html
    assert body == article.content_html_zh
    assert '<a href="https://example.org/series/guide#dns">站点</a>' in body
    assert "<h2>递归</h2>" in body
    assert '<img src="https://example.org/plot.png" alt="">' in body
    assert article.cover_image_url == "https://example.org/plot.png"
    for unsafe in ("unsafe()", "onclick", "onerror", "javascript", "<style", "<script", "target="):
        assert unsafe not in body

    stamp = article.published_at
    first_seen = article.first_seen_at
    owner = db.scalar(select(User).where(User.name == "test"))
    state = ArticleState(owner_id=owner.id, article_id=article.id, is_read=True, is_starred=True)
    position = ArticleReadingPosition(
        owner_id=owner.id, article_id=article.id, fraction=0.6, block_index=2, block_offset=0.25,
        block_count=6, content_length=len(article.content_text), saved_at=now(),
    )
    db.add_all([state, position])
    db.commit()
    with pytest.raises(ValueError, match="already exists.*--replace"):
        publish_lesson(db, SLUG, 2, markdown="重复", owner_name="other")
    db.commit()
    assert db.scalar(select(User).where(User.name == "other")) is None
    db.refresh(article)
    assert article.content_html == body

    updated = publish_lesson(
        db, SLUG, 2, markdown="# 新标题\n\n修改后的正文", summary="新摘要", replace=True, owner_name="test",
    )
    db.commit()
    assert updated["article_id"] == article.id and updated["action"] == "updated"
    db.refresh(article)
    assert article.title == article.title_zh == "新标题"
    assert article.summary == article.summary_zh == "新摘要"
    assert article.content_html == article.content_html_zh == "<p>修改后的正文</p>"
    assert article.content_text == "修改后的正文"
    assert article.cover_image_url is None
    assert article.published_at == stamp
    assert article.first_seen_at == first_seen
    assert article.url == "https://example.org/series/"
    assert db.scalar(select(func.count()).select_from(Article)) == 1
    assert db.scalar(select(func.count()).select_from(ArticleFeed)) == 1
    detail = client.get(f"/api/v1/articles/{article.id}", headers=auth).json()
    assert detail["is_read"] and detail["is_starred"]
    assert detail["reading_position"]["fraction"] == 0.6
    assert detail["reading_position"]["block_index"] == 2
    assert detail["reading_position"]["block_offset"] == 0.25

    corrected_stamp = datetime(2025, 1, 2, 3, tzinfo=UTC)
    publish_lesson(
        db, SLUG, 2, body_html="<p>新发布时间</p>", published_at=corrected_stamp,
        replace=True, owner_name="test",
    )
    db.commit()
    db.refresh(article)
    assert article.published_at == corrected_stamp


def test_concurrent_publication_uses_one_shared_article(db):
    def publish(owner_name):
        with Session(engine()) as session:
            try:
                result = publish_lesson(session, SLUG, 1, markdown="手工发布", owner_name=owner_name)
            except ValueError as exc:
                assert "already exists" in str(exc)
                return "duplicate"
            session.commit()
            return result["action"]

    with ThreadPoolExecutor(max_workers=2) as pool:
        assert sorted(pool.map(publish, ("first", "second"))) == ["created", "duplicate"]
    assert db.scalar(select(func.count()).select_from(Feed)) == 1
    assert db.scalar(select(func.count()).select_from(Article)) == 1
    assert db.scalar(select(func.count()).select_from(Subscription)) == 1


def test_column_refresh_is_a_noop(db, client, auth):
    sub, _, feed = setup_column(db, SLUG, "test")
    db.commit()
    worker.schedule()
    assert db.scalar(select(func.count()).select_from(Job)) == 0
    response = client.post("/api/v1/refresh-jobs", json={"subscription_ids": [sub.id]}, headers=auth)
    assert response.status_code == 202
    worker.summarize()
    path = f"/api/v1/jobs/{response.json()['id']}"
    assert client.get(path, headers=auth).json()["status"] == "succeeded"
    item, = client.get(f"{path}/items", headers=auth).json()["items"]
    assert item["outcome"] == "unchanged"
    assert db.scalar(select(func.count()).select_from(FeedTask)) == 0
    # Even if a queued or an expired task is present, a column cannot be claimed as RSS.
    task = FeedTask(feed_id=feed.id, available_at=now())
    db.add(task)
    db.commit()
    assert worker.claim_task() is None
    task.status = "running"
    task.attempts = 3
    task.lease_until = now() - timedelta(minutes=1)
    db.commit()
    assert worker.claim_task() is None
    db.refresh(feed)
    assert feed.last_error is None and feed.last_attempt_at is None
    assert feed.refresh_status == "ok"


@pytest.mark.pipeline
def test_column_bypasses_body_translation_and_typography(db, monkeypatch, tmp_path):
    result = publish_lesson(
        db, SLUG, 1,
        markdown="[Article URL: An English body that otherwise qualifies for translation.](https://example.org)",
        title="DNS教程", summary="DNS摘要", url="https://example.org",
    )
    db.commit()
    article = db.get(Article, result["article_id"])
    body = article.content_html

    def unexpected(*args, **kwargs):
        pytest.fail("Published lesson reached fulltext extraction or a translation provider")

    monkeypatch.setattr(fulltext_backfill.extractor, "enrich", unexpected)
    monkeypatch.setattr(pipeline, "enrich", unexpected)
    monkeypatch.setattr(translation, "translate_document", unexpected)
    monkeypatch.setattr(translation, "credentials", lambda: "offline-test")
    assert pipeline.claim(10) == []
    pipeline.advance(article.id)
    assert fulltext_backfill.backfill() == {"succeeded": 0, "failed": 0}
    assert translation.run_translation("column-test", 0, key="offline-test") == {
        "done": 0, "partial": 0, "failed": 0, "pending": 0,
    }
    assert translation.translate_one(article.id, "offline-test") == "skipped"
    assert translation.redo([article.id], tmp_path) == {article.id: "skipped"}
    assert list(tmp_path.iterdir()) == []
    assert zh_typography_backfill.backfill()["scanned"] == 0
    db.refresh(article)
    assert article.content_html_zh == article.content_html == body
    assert article.title_zh == article.title == "DNS教程"
    assert article.summary_zh == article.summary == "DNS摘要"
    assert article.translation is None and article.fulltext_error is None
    assert article.stage == "published" and article.stage_lease_until is None


def test_lesson_source_url_does_not_participate_in_rss_deduplication(db):
    url = "https://example.org/story"
    result = publish_lesson(db, SLUG, 1, markdown="发布的正文", url=url)
    lesson = db.get(Article, result["article_id"])
    feed = Feed(feed_url="https://example.org/rss")
    db.add(feed)
    db.flush()
    assert worker.store_entries(db, feed.id, [{
        "dedupe_key": "rss-story", "url": url, "title": "RSS story", "summary": "",
    }]) == 1
    db.commit()
    assert dedupe(dry_run=False)["merged"] == 0
    db.refresh(lesson)
    assert lesson.canonical_url == "myrss://column/modern-networking/lesson-01"
    assert lesson.content_html == lesson.content_html_zh == "<p>发布的正文</p>"
    assert db.scalars(select(ArticleFeed.feed_id).where(ArticleFeed.article_id == lesson.id)).all() == [
        lesson.feed_id,
    ]


def test_cli_column_commands(tmp_path):
    executable = Path(sys.executable).with_name("myrss")

    def command(*args, source=None, status=0):
        result = subprocess.run(
            [str(executable), "column", *args],
            input=source, capture_output=True, text=True, check=False,
        )
        assert result.returncode == status, result.stderr
        return json.loads(result.stdout) if status == 0 else result.stderr

    series, = command("list", "--owner", "cli")
    assert series["next_lesson"] == {"number": 1, "title": COLUMN_CATALOG[SLUG].lessons[0].title}
    assert series["total_lessons"] == 16 and series["published_lessons"] == []
    assert not series["setup"]

    setup = command("setup", SLUG, "--owner", "cli")
    assert setup["title"] == "现代网络实战" and setup["slug"] == SLUG
    assert all(setup[key] for key in ("group_id", "feed_id", "subscription_id"))
    assert command("setup", SLUG, "--owner", "cli") == setup

    result = command(
        "publish", SLUG, "--owner", "cli", "--lesson", "1", "--markdown-file", "-",
        "--published-at", "2025-01-02T03:04:05+08:00", source="# 标题\n\n内容。\n",
    )
    assert result["action"] == "created" and result["title"] == "标题"
    args = ("publish", SLUG, "--owner", "cli", "--lesson", "1", "--markdown-file", "-")
    assert "already exists" in command(*args, source="重复", status=2)
    assert "outside the syllabus" in command(
        "publish", SLUG, "--lesson", "17", "--markdown-file", "-", source="无效", status=2,
    )
    assert "Unknown teaching column" in command("setup", "missing", status=2)
    assert "required" in command("publish", SLUG, "--lesson", "1", status=2)

    file = tmp_path / "lesson.html"
    file.write_text("<p>更新后的内容。</p>", encoding="utf-8")
    updated = command(
        "publish", SLUG, "--owner", "cli", "--lesson", "1", "--html-file", str(file),
        "--title", "已更新", "--model", "  Gemini Helium  ", "--replace",
    )
    assert updated["article_id"] == result["article_id"] and updated["action"] == "updated"
    series, = command("list", "--owner", "cli")
    assert series["setup"] is True and series["subscription_id"] == setup["subscription_id"]
    assert series["published_lessons"] == [
        {"number": 1, "title": "已更新", "article_id": updated["article_id"]},
    ]
    assert series["next_lesson"]["number"] == 2
    with Session(engine()) as db:
        stored = db.get(Article, updated["article_id"])
        assert stored.published_at == datetime(2025, 1, 1, 19, 4, 5, tzinfo=UTC)
        assert stored.generation_model == "Gemini Helium"
        assert stored.translation is None
    markdown = tmp_path / "lesson.md"
    markdown.write_text("## 主题\n\n![Diagram](diagram.png)\n", encoding="utf-8")
    image = tmp_path / "diagram.png"
    Image.new("RGB", (4, 3), "blue").save(image)
    second = command("publish", SLUG, "--owner", "cli", "--lesson", "2", "--file", str(markdown))
    assert second["title"] == f"第 2 讲｜{COLUMN_CATALOG[SLUG].lessons[1].title}"
    with Session(engine()) as db:
        article = db.get(Article, second["article_id"])
        assert article.cover_image_url == f"/api/v1/images/{sha256(image.read_bytes()).hexdigest()}.png"

    override = tmp_path / "override"
    override.mkdir()
    overridden_image = override / image.name
    Image.new("RGB", (4, 3), "red").save(overridden_image)
    stdin_result = command(
        "publish", SLUG, "--owner", "cli", "--lesson", "3", "--file", "-",
        "--assets-dir", str(override), source=markdown.read_text(encoding="utf-8"),
    )
    command(
        "publish", SLUG, "--owner", "cli", "--lesson", "2", "--file", str(markdown),
        "--assets-dir", str(override), "--replace",
    )
    with Session(engine()) as db:
        overridden_url = f"/api/v1/images/{sha256(overridden_image.read_bytes()).hexdigest()}.png"
        assert db.get(Article, stdin_result["article_id"]).cover_image_url == overridden_url
        assert db.get(Article, second["article_id"]).cover_image_url == overridden_url


@pytest.mark.parametrize("caption", ["", "左右对照 & 说明"])
def test_publish_explicit_pair(db, tmp_path, caption):
    Image.new("RGB", (60, 30)).save(tmp_path / "a.png")
    Image.new("RGB", (30, 80)).save(tmp_path / "b.png")
    result = publish_lesson(
        db, SLUG, 1, asset_dir=tmp_path,
        markdown=f"前文\n:::pair {caption}\n![左图](a.png)\n\n![右图](b.png)\n:::\n后文",
    )
    article = db.get(Article, result["article_id"])
    assert article.content_html == article.content_html_zh
    doc = html.fragment_fromstring(article.content_html, create_parent="div")
    assert doc.xpath("p/text()") == ["前文", "后文"]
    pair, = doc.xpath('./figure[@data-layout="image-pair"]')
    assert len(pair.xpath('./figure[@data-layout="image-pair-item"]/img')) == 2
    assert pair.xpath("figure/img/@width") == ["60", "30"]
    assert pair.xpath("figure/img/@height") == ["30", "80"]
    assert pair.xpath("figure/img/@alt") == ["左图", "右图"]
    assert pair.xpath("figure/figcaption/text()") == ([] if caption else ["左图", "右图"])
    assert pair.xpath('figcaption[@data-layout="image-pair-caption"]/text()') == (
        [caption] if caption else []
    )


def test_pair_empty_alts_and_invalid_fences():
    imgs = "![](a)\n![](b)"
    value, _ = render_markdown(f":::pair 共用图注\n{imgs}\n:::")
    assert value.count("<figcaption") == 1 and value.count('<img src=') == 2
    assert "image-pair" not in render_markdown(imgs)[0]
    for body in (":::", "![](x)\n:::", imgs, imgs + "\n![](c)\n:::", imgs + "\ntext\n:::"):
        with pytest.raises(ValueError, match=":::pair"):
            render_markdown(":::pair\n" + body)


def test_layout_callout_and_size_allowlist():
    clean = sanitize_html(
        '<figure data-layout="grid" class="card" data-test="1"><figcaption data-layout="bad">'
        '<span data-layout="image-pair" data-callout="tip">OK</span></figcaption>'
        '<blockquote data-callout="info" data-layout="image-pair" class="tip">OK</blockquote>'
        '<p width="34" height="20"><img src="https://example.org/p" width="10" height="20" '
        'data-layout="image-pair" class="c"></p></figure>', "",
    )
    assert clean == (
        '<figure><figcaption><span>OK</span></figcaption><blockquote>OK</blockquote>'
        '<p><img src="https://example.org/p" alt="" width="10" height="20"></p></figure>'
    )
    for size in ("0", "-1", "1.5", "10%", "3px", "１２", " 9", "+2", ""):
        clean = sanitize_html(f'<img src="https://example.org/a" width="{size}" height="{size}">', "")
        assert "width" not in clean and "height" not in clean


@pytest.mark.parametrize(("marker", "kind"), [
    ("NOTE", "note"), ("Tip", "tip"), ("IMPORTANT", "important"),
    ("WARNING", "warning"), ("CAUTION", "caution"), ("INFO", "note"),
    ("ABSTRACT", "note"), ("SUMMARY", "note"), ("TODO", "important"),
    ("EXAMPLE", "note"), ("QUOTE", "note"),
])
def test_callout_prose_and_inline_formatting(marker, kind):
    markdown = (
        f"> [!{marker}] **标题** [链接](https://example.org) 和 `code`\n>\n> 后文"
    )
    body = sanitize_html(render_markdown(markdown)[0], "")
    quote = html.fragment_fromstring(body)
    assert quote.attrib == {"data-callout": kind}
    assert "[!" not in quote.text_content()
    assert quote.xpath("./p/strong/text()") == ["标题"]
    assert quote.xpath("./p/a/@href") == ["https://example.org"]
    assert quote.xpath("./p/code/text()") == ["code"]
    assert quote.xpath("./p[2]/text()") == ["后文"]


def test_callout_own_line_and_ordinary_quotes():
    body, _ = render_markdown("> [!NOTE]\n> **标题** 正文\n\n> 普通引用\n\n> [!UNKNOWN] text")
    assert body.count('data-callout="note"') == 1 and "[!NOTE]" not in body
    assert "<p><strong>标题</strong> 正文</p>" in body
    assert body.count("<blockquote>") == 2 and "[!UNKNOWN]" in body
