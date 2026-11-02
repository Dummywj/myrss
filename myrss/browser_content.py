"""Bounded observation matching and safe conversion into the existing article fields.

Matching establishes provenance in this run's visible data, not general semantic truth.
No raw page data leaves the runner, and media is never downloaded or proxied here.
"""

import hashlib
import re
from html import escape
from urllib.parse import urlsplit

from myrss.browser_security import safe_url


def normalized(text):
    return " ".join((text or "").split())


def content_url(url, target):
    source, item = urlsplit(target), urlsplit(url)
    if source.hostname in {"www.zhihu.com", "zhihu.com"}:
        return (
            item.hostname in {"www.zhihu.com", "zhihu.com"}
            and re.fullmatch(r"/(?:question/\d+(?:/answer/\d+)?|answer/\d+|pin/\d+|zvideo/\d+)/?", item.path)
        ) or (item.hostname == "zhuanlan.zhihu.com" and re.fullmatch(r"/p/\d+/?", item.path))
    if source.hostname in {"space.bilibili.com", "www.bilibili.com"}:
        return item.hostname == "www.bilibili.com" and re.fullmatch(r"/video/(?:BV[0-9A-Za-z]+|av\d+)/?", item.path)
    # New sites need an explicit content-link policy before browser articles are published.
    return False


def audit_content(result, observations):
    urls = titles = texts = text_matches = media = media_matches = 0
    errors = []

    def mismatch(path):
        errors.append({
            "path": path, "code": "content_mismatch",
            "message": "Copy an exact title/link/text excerpt from cited read_page data; "
            "do not paraphrase or add ellipses. Use none and empty blocks for link-only items.",
        })

    for index, item in enumerate(result.items):
        cited = [observations[ref] for ref in item.evidence_ids if ref in observations]
        visible = [normalized(value.get("text")) for value in cited]
        links = [link for value in cited for link in value.get("links", [])]
        matched_url = bool(content_url(item.url, result.target_url)) and any(
            safe_url(item.url) == safe_url(link["url"]) for link in links
        )
        matched_title = bool(normalized(item.title)) and (any(
            normalized(item.title) in text for text in visible
        ) or any(normalized(item.title) == normalized(link.get("text")) for link in links))
        urls += matched_url
        titles += matched_title
        if not matched_url:
            mismatch(f"$.items[{index}].url")
        if not matched_title:
            mismatch(f"$.items[{index}].title")
        for block_index, block in enumerate(item.blocks):
            if block.type == "text":
                texts += 1
                matched_text = any(normalized(block.text) in text for text in visible)
                text_matches += matched_text
                if not matched_text:
                    mismatch(f"$.items[{index}].blocks[{block_index}].text")
            else:
                media += 1
                asset = next(asset for asset in result.assets if asset.id == block.asset_id)
                matched_media = any(
                    safe_url(asset.url) == safe_url(image["url"])
                    for value in cited for image in value.get("images", [])
                )
                media_matches += matched_media
                if not matched_media:
                    mismatch(f"$.items[{index}].blocks[{block_index}].asset_id")
    return {
        "scope": "cited_bounded_observations", "items": len(result.items),
        "url_matches": urls, "title_matches": titles,
        "text_blocks": texts, "text_matches": text_matches,
        "media_blocks": media, "media_matches": media_matches,
        "errors": errors[:50],
        "matched": urls == titles == len(result.items)
        and texts == text_matches and media == media_matches,
    }


def article_entries(result):
    entries = []
    for item in result.items:
        body = item.plain_text()
        if item.content_extent == "summary" and body:
            body = "页面摘要（非完整正文）\n\n" + body
        # Text blocks are plain text. Escape HTML instead of interpreting page/model markup.
        html = "".join("<p>" + escape(part).replace("\n", "<br>") + "</p>"
                       for part in body.split("\n\n")) if body else None
        entries.append({
            "dedupe_key": hashlib.sha256(safe_url(item.url).encode()).hexdigest(),
            "title": item.title or "无标题", "url": safe_url(item.url),
            "author": item.author, "published_at": item.published_at,
            "summary": item.plain_text()[:2000], "content_html": html,
            "content_text": body or None, "content_source": "web" if body else "none",
        })
    return {"title": result.page_title, "entries": entries}
