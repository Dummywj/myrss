"""Catalog and manual publication of teaching columns."""

import io
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from urllib.parse import unquote, urlsplit
from xml.etree.ElementTree import ParseError

from defusedxml import ElementTree
from defusedxml.common import DefusedXmlException
from lxml import html
from PIL import Image
from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.orm import Session

from myrss import imagestore
from myrss.column_markdown import render_markdown
from myrss.config import settings
from myrss.cover_thumbnails import prewarm_cover
from myrss.display import first_image, is_local_image_url, sanitize_html
from myrss.html_lint import lint_html, repair_html
from myrss.models import (
    COLUMN_LESSON_CONTENT_TYPE,
    Article,
    ArticleFeed,
    Feed,
    Group,
    Subscription,
    User,
    now,
)
from myrss.service import next_refresh
from myrss.translation_dom import serialize

COLUMN_GROUP_NAME = "教学专栏"
COLUMN_COLLECTION_MODE = "column"
RASTER_FORMATS = ("PNG", "JPEG", "WEBP", "GIF", "AVIF")


@dataclass(frozen=True)
class ColumnLesson:
    number: int
    title: str


@dataclass(frozen=True)
class ColumnSeries:
    slug: str
    title: str
    author: str
    lessons: tuple[ColumnLesson, ...]

    @property
    def feed_url(self) -> str:
        return f"myrss://column/{self.slug}"

    def dedupe_key(self, number: int) -> str:
        return f"column:{self.slug}:lesson-{number:02d}"


COLUMN_CATALOG: dict[str, ColumnSeries] = {
    "modern-networking": ColumnSeries(
        slug="modern-networking",
        title="现代网络实战",
        author=COLUMN_GROUP_NAME,
        lessons=(
            ColumnLesson(1, "IP、CIDR 与 BGP：互联网到底是谁连着谁？"),
            ColumnLesson(2, "DNS 完整生态：递归、GeoDNS 与分流防泄漏"),
            ColumnLesson(3, "TCP 的真实脾气：为什么延迟差不多的 VPS 速度天差地别？"),
            ColumnLesson(4, "从 HTTP/1.1 到 HTTP/3（QUIC）：为什么现代网络越来越爱用 UDP？"),
            ColumnLesson(5, "TLS 1.3 与证书体系：HTTPS 到底防住了谁、又暴露了什么？"),
            ColumnLesson(6, "代理协议演进：从 SOCKS5、SS 到 VMess、VLESS + Reality"),
            ColumnLesson(7, "机场架构与 AI 风控：直连、中转、专线，以及为什么节点老被 403？"),
            ColumnLesson(8, "SSH 进阶工具箱：把 -L、-R、-D 与跳板机串成体系"),
            ColumnLesson(9, "反向代理的本质：Nginx / Caddy 如何让一台 VPS 托管十个服务？"),
            ColumnLesson(10, "CDN 与边缘网络：Cloudflare 到底坐在链路的哪一层？"),
            ColumnLesson(11, "NAT 穿透与私有组网：WireGuard、Tailscale 与 DERP 中继"),
            ColumnLesson(12, "Docker 与 Linux 容器网络：bridge、内置 DNS 与端口暴露的“暗坑”"),
            ColumnLesson(13, "VPS 安全基线与纵深防御：服务器暴露在公网 10 分钟会发生什么？"),
            ColumnLesson(14, "网络工程师的 6 层二分排障法：连不上 / 502 / 超时 / 慢怎么一步到位？"),
            ColumnLesson(15, "AI 时代的应用层网络：API 网关、SSE 流式传输、长连接与容错设计"),
            ColumnLesson(16, "AI 时代的底层高速网络：从内核 TCP/IP 到 RDMA、InfiniBand 与 RoCE"),
        ),
    ),
}


def _series(slug: str) -> ColumnSeries:
    try:
        return COLUMN_CATALOG[slug]
    except KeyError:
        raise ValueError(f"Unknown teaching column {slug!r}. Use 'myrss column list'.") from None


def setup_column(db: Session, slug: str, owner_name: str = "owner") -> tuple[Subscription, Group, Feed]:
    """Set up an owner's subscription and lock the shared feed for publication."""
    series = _series(slug)
    db.execute(insert(User).values(name=owner_name).on_conflict_do_nothing(index_elements=["name"]))
    owner = db.scalars(select(User).where(User.name == owner_name).with_for_update()).one()
    group = db.scalar(select(Group).where(
        Group.owner_id == owner.id, Group.parent_id.is_(None), Group.name == COLUMN_GROUP_NAME,
    ))
    if group is None:
        group = Group(owner_id=owner.id, name=COLUMN_GROUP_NAME)
        db.add(group)
        db.flush()

    db.execute(insert(Feed).values(
        feed_url=series.feed_url, title=series.title, collection_mode=COLUMN_COLLECTION_MODE,
        refresh_status="ok",
    ).on_conflict_do_nothing(index_elements=["feed_url"]))
    feed = db.scalars(select(Feed).where(Feed.feed_url == series.feed_url).with_for_update()).one()
    feed.title = series.title
    feed.collection_mode = COLUMN_COLLECTION_MODE
    sub = db.scalar(select(Subscription).where(
        Subscription.owner_id == owner.id, Subscription.feed_id == feed.id,
    ))
    if sub is None:
        sub = Subscription(owner_id=owner.id, feed_id=feed.id, next_refresh_at=next_refresh())
        db.add(sub)
    sub.group_id, sub.display_title = group.id, series.title
    db.flush()
    return sub, group, feed


def list_columns(db: Session, owner_name: str = "owner") -> list[dict]:
    rows = []
    for series in COLUMN_CATALOG.values():
        sub_id, feed_id = db.execute(
            select(Subscription.id, Feed.id)
            .select_from(Subscription)
            .join(User, Subscription.owner_id == User.id)
            .join(Feed, Subscription.feed_id == Feed.id)
            .where(User.name == owner_name, Feed.feed_url == series.feed_url)
        ).one_or_none() or (None, None)
        articles = {}
        if feed_id is not None:
            articles = {article.dedupe_key: article for article in db.scalars(
                select(Article).where(
                    Article.feed_id == feed_id, Article.stage == "published",
                    Article.content_type == COLUMN_LESSON_CONTENT_TYPE,
                )
            )}
        published = []
        next_lesson = None
        for lesson in series.lessons:
            if article := articles.get(series.dedupe_key(lesson.number)):
                published.append({"number": lesson.number, "title": article.title, "article_id": article.id})
            elif next_lesson is None:
                next_lesson = {"number": lesson.number, "title": lesson.title}
        rows.append({
            "slug": series.slug,
            "title": series.title,
            "setup": sub_id is not None,
            "subscription_id": sub_id,
            "total_lessons": len(series.lessons),
            "published_lessons": published,
            "next_lesson": next_lesson,
        })
    return rows


def _image_content_type(data: bytes, src: str) -> str:
    try:
        with Image.open(io.BytesIO(data), formats=RASTER_FORMATS) as image:
            image.load()
            return Image.MIME[image.format]
    except Image.UnidentifiedImageError:
        try:
            svg = ElementTree.fromstring(data)
        except (ParseError, DefusedXmlException, LookupError, ValueError):
            pass
        else:
            if svg.tag in {"svg", "{http://www.w3.org/2000/svg}svg"}:
                return "image/svg+xml"
    except (OSError, ValueError, Image.DecompressionBombError):
        pass
    raise ValueError(f"Local image {src!r} is invalid or has an unsupported file type.")


def _read_image(src: str, asset_root: Path, max_bytes: int) -> bytes:
    source = Path(unquote(src))
    if source.is_absolute() or urlsplit(src).scheme:
        raise ValueError(f"Local image {src!r} must be a relative file path.")
    try:
        path = (asset_root / source).resolve()
        if not path.is_relative_to(asset_root):
            raise ValueError(f"Local image {src!r} resolves outside the assets directory.")
        if not path.is_file():
            raise ValueError(f"Local image {src!r} is missing or is not a regular file.")
        with path.open("rb") as file:
            data = file.read(max_bytes + 1)
    except (OSError, RuntimeError) as exc:
        raise ValueError(f"Could not read local image {src!r}.") from exc
    if len(data) > max_bytes:
        raise ValueError(f"Local image {src!r} exceeds the {max_bytes}-byte size limit.")
    return data


def _ingest_local_images(document, asset_dir: Path | None) -> bool:
    rewritten = False
    asset_root = None
    for img in document.iter("img"):
        src = img.get("src") or ""
        if not src or src.lower().startswith(("http://", "https://")):
            continue
        if is_local_image_url(src):
            rewritten |= imagestore.fill_dimensions(img)
            continue
        if asset_dir is None:
            raise ValueError("Local image references require --file or --assets-dir.")
        if asset_root is None:
            asset_root = asset_dir.resolve()
        data = _read_image(src, asset_root, settings().image_max_bytes)
        sha, ext = imagestore.store(data, _image_content_type(data, src))
        img.set("src", imagestore.local_url(sha, ext))
        imagestore.fill_dimensions(img)
        rewritten = True
    return rewritten


def publish_lesson(
    db: Session, slug: str, lesson_number: int, *, markdown: str | None = None,
    body_html: str | None = None, title: str | None = None, summary: str | None = None,
    published_at: datetime | None = None, url: str | None = None, replace: bool = False,
    owner_name: str = "owner", asset_dir: Path | None = None, model: str | None = None,
) -> dict:
    series = _series(slug)
    lesson = next((lesson for lesson in series.lessons if lesson.number == lesson_number), None)
    if lesson is None:
        raise ValueError(f"Lesson {lesson_number} is outside the syllabus for {slug}.")
    if (markdown is None) == (body_html is None):
        raise ValueError("Provide exactly one Markdown or HTML body.")
    if url is not None:
        parts = urlsplit(url)
        if (parts.scheme not in {"http", "https"} or not parts.hostname
                or parts.username is not None or any(char.isspace() for char in url)):
            raise ValueError("The lesson URL must be an HTTP(S) URL.")
    if published_at is not None and published_at.utcoffset() is None:
        published_at = published_at.replace(tzinfo=UTC)

    markdown_title = None
    if markdown is not None:
        body_html, markdown_title = render_markdown(markdown)
    document = html.fragment_fromstring(body_html, create_parent="div")
    if markdown is None:
        for node in document.xpath(".//script | .//style"):
            node.drop_tree()
    if _ingest_local_images(document, asset_dir) or markdown is None:
        body_html = serialize(document)
    body = sanitize_html(body_html, url or "", strip_promotional_links=False)
    body = repair_html(body, url or "")
    violations = lint_html(body, base=url or "")
    if violations:
        details = ",".join(item["code"] for item in violations)
        raise ValueError(f"HTML lint failed: {details}")
    document = html.fragment_fromstring(body or "", create_parent="div")
    plain_text = document.text_content()
    if not plain_text.strip() and not document.xpath(".//img"):
        raise ValueError("The lesson body is empty after sanitization.")
    if title is None:
        title = markdown_title or f"第 {lesson_number} 讲｜{lesson.title}"
    if not title.strip():
        raise ValueError("The lesson title must not be empty.")
    if summary is None:
        lead = document.find("p")
        summary = " ".join(lead.text_content().split()) if lead is not None else ""

    dedupe_key = series.dedupe_key(lesson_number)
    with db.begin_nested():
        _, _, feed = setup_column(db, slug, owner_name)
        article = db.scalar(select(Article).where(
            Article.feed_id == feed.id, Article.dedupe_key == dedupe_key,
        ))
        action = "updated"
        if article is None:
            action = "created"
            stamp = now()
            article = Article(
                feed_id=feed.id,
                dedupe_key=dedupe_key,
                canonical_url=f"{series.feed_url}/lesson-{lesson_number:02d}",
                author=series.author,
                platform=COLUMN_COLLECTION_MODE,
                content_type=COLUMN_LESSON_CONTENT_TYPE,
                content_source="feed",
                content_extent="full",
                media_kind="text",
                published_at=stamp,
                published_to_clients_at=stamp,
                stage="published",
            )
            db.add(article)
        elif not replace:
            raise ValueError(f"Lesson {lesson_number} of {slug} already exists. Use --replace to update it.")
        if published_at is not None:
            article.published_at = published_at
        if url is not None:
            article.url = url
        if model is not None:
            article.generation_model = model.strip() or None
        article.title = article.title_zh = title
        article.summary = article.summary_zh = summary
        article.content_html = article.content_html_zh = body
        article.content_text = plain_text
        article.cover_image_url = first_image(body)
        db.flush()
        if action == "created":
            db.add(ArticleFeed(article_id=article.id, feed_id=feed.id))
            db.flush()
    prewarm_cover(article.cover_image_url)
    return {
        "action": action, "article_id": article.id, "slug": slug, "lesson": lesson_number,
        "title": title, "dedupe_key": dedupe_key,
    }
