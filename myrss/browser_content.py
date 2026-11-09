"""Bounded observation matching and safe conversion into the existing article fields.

Matching establishes provenance in this run's visible data, not general semantic truth.
No raw page data leaves the runner, and media is never downloaded or proxied here.
"""

import hashlib
import re
from html import escape
from urllib.parse import urlsplit

from myrss.browser_dates import publication_date, valid_publication
from myrss.browser_security import safe_url
from myrss.display import display_metadata, first_image, image_url
from myrss.models import now
from myrss.uestc import profile_id, thread_id


def normalized(text):
    return " ".join((text or "").split())


def content_identity(url):
    parts = urlsplit(safe_url(url) or "")
    path = parts.path.rstrip("/")
    if thread_id(url):
        return (parts.hostname, "/thread/" + thread_id(url))
    if parts.hostname in {"www.zhihu.com", "zhihu.com"}:
        answer = re.fullmatch(r"/(?:question/\d+/)?answer/(\d+)", path)
        if answer:
            # Answer IDs are global; only these two explicit paths are equivalent.
            path = "/answer/" + answer[1]
    return (parts.hostname, path)


def profile_identity(url):
    if profile_id(url):
        return ("bbs.uestc.edu.cn", profile_id(url))
    parts = urlsplit(safe_url(url) or "")
    if parts.hostname == "space.bilibili.com":
        match = re.fullmatch(r"/(\d+)(?:/(?:upload/)?video)?/?", parts.path)
        if match:
            return (parts.hostname, match[1])
    if parts.hostname in {"www.zhihu.com", "zhihu.com"}:
        # Zhihu redirects institutional /people/SLUG targets to /org/SLUG.
        match = re.fullmatch(r"/(?:people|org)/([^/]+)(?:/activities)?/?", parts.path)
        if match:
            return ("www.zhihu.com", match[1])
    return None


def author_name(value):
    # The site's author spans append invisible formatting marks to display names.
    return normalized(value).replace("\u200b", "").replace("\ufeff", "")


def content_url(url, target):
    source, item = urlsplit(target), urlsplit(url)
    if profile_id(target):
        return bool(thread_id(url))
    if source.hostname in {"www.zhihu.com", "zhihu.com"}:
        return (
            item.hostname in {"www.zhihu.com", "zhihu.com"}
            and re.fullmatch(
                r"/(?:question/\d+(?:/answer/\d+)?|answer/\d+|pin/\d+|zvideo/\d+)/?", item.path
            )
        ) or (item.hostname == "zhuanlan.zhihu.com" and re.fullmatch(r"/p/\d+/?", item.path))
    if source.hostname in {"space.bilibili.com", "www.bilibili.com"}:
        return item.hostname == "www.bilibili.com" and re.fullmatch(
            r"/video/(?:BV[0-9A-Za-z]+|av\d+)/?", item.path
        )
    # New sites need an explicit content-link policy before browser articles are published.
    return False


def audit_content(result, observations, task=None):
    urls = titles = texts = text_matches = media = media_matches = 0
    errors = []

    def mismatch(path, message=None):
        errors.append(
            {
                "path": path,
                "code": "content_mismatch",
                "message": message
                or (
                    "Copy an exact title/link/text excerpt from cited read_page data; "
                    "do not paraphrase or add ellipses. Use none and empty blocks for link-only items."
                ),
            }
        )

    if (
        task
        and result.status == "succeeded"
        and len(result.items) >= task.policy.max_items
        and not task.backfill_urls
    ):
        mismatch("$.status")
    if task and task.backfill_urls:
        assigned = {content_identity(url) for url in task.backfill_urls}
        returned = {content_identity(item.url) for item in result.items}
        if not returned <= assigned or (result.status == "succeeded" and returned != assigned):
            mismatch("$.items")
    if task and task.watermark and not task.backfill_urls and result.status == "succeeded":
        known = {content_identity(url) for url in task.known_urls}
        if any(
            item.published_at is None and content_identity(item.url) not in known
            for item in result.items
        ):
            # An unresolved new URL may be newer than the boundary. A completed
            # scan must not promote other partial dates past this unresolved gap.
            mismatch("$.status")
    if (
        result.status == "succeeded"
        and profile_identity(result.target_url)
        and not result.source_author
    ) or (
        result.source_author
        and not any(
            profile_identity(v.get("source_url")) == profile_identity(result.target_url)
            and profile_identity(result.target_url) is not None
            and author_name(result.source_author)
            in {author_name(n) for n in v.get("source_authors") or []}
            for v in observations.values()
        )
    ):
        mismatch(
            "$.source_author",
            "Use an exact source_authors name from the assigned profile document; titles, body text and detail authors do not prove the source blogger.",
        )
    for index, item in enumerate(result.items):
        cited = [observations[ref] for ref in item.evidence_ids if ref in observations]
        visible = [
            normalized(" ".join(str(value.get(k) or "") for k in ("text", "body", "description")))
            for value in cited
        ]
        links = [link for value in cited for link in value.get("links", [])]
        if item.activity_label and not any(
            content_identity(item.url) == content_identity(link["url"])
            and normalized(item.activity_label) == normalized(link.get("activity"))
            for link in links
        ):
            mismatch(f"$.items[{index}].activity_label", "Activity label must match the linked listing action")
        matched_url = bool(content_url(item.url, result.target_url)) and any(
            content_identity(item.url) == content_identity(link["url"]) for link in links
        )
        matched_title = bool(normalized(item.title)) and (
            any(normalized(item.title) in text for text in visible)
            or any(normalized(item.title) == normalized(link.get("text")) for link in links)
        )
        urls += matched_url
        titles += matched_title
        if not matched_url:
            mismatch(f"$.items[{index}].url")
        if not matched_title:
            mismatch(
                f"$.items[{index}].title",
                "Copy exact observed link text for this URL or a short contiguous excerpt from its cited detail body/text. Untitled pins may use an exact body phrase; never synthesize a headline, add ellipses, or use an unobserved generic label.",
            )
        details = [
            v for v in cited if content_identity(v.get("source_url")) == content_identity(item.url)
        ]
        if result.status == "succeeded" and not details:
            mismatch(f"$.items[{index}].evidence_ids")
        detail_visible = [
            normalized(" ".join(str(value.get(k) or "") for k in ("text", "body", "description")))
            for value in details
        ]
        documents = {
            v.get("document_time_origin")
            for v in details
            if v.get("document_time_origin") is not None
        }
        if len(documents) > 1:
            mismatch(f"$.items[{index}].evidence_ids")
        detail_authors = {
            author_name(n) for v in details for n in v.get("authors") or [] if author_name(n)
        }
        if result.status == "succeeded" and not item.author:
            mismatch(
                f"$.items[{index}].author",
                "A successful item requires its actual detail author; wait/read the structured authors node or return partial with author=null.",
            )
        if item.author and author_name(item.author) not in detail_authors:
            mismatch(
                f"$.items[{index}].author",
                "Use an exact name from this detail document's structured authors nodes. Titles, body text, comments and generic author meta do not prove authorship; wait/read again or return partial with author=null.",
            )
        if (
            urlsplit(item.url).hostname == "www.bilibili.com"
            and result.source_author
            and author_name(result.source_author) in detail_authors
            and author_name(item.author) != author_name(result.source_author)
        ):
            mismatch(
                f"$.items[{index}].author",
                "The source blogger is an explicitly observed coauthor of this video; use that source author name.",
            )
        if item.published_at is not None:
            evidence = item.published_evidence
            date = publication_date(evidence)
            edited_only = (
                bool(evidence)
                and any(
                    ("编辑于" in line or "更新于" in line) and evidence in line
                    for value in details
                    for line in (
                        (value.get("text") or "") + "\n" + (value.get("publication_text") or "")
                    ).splitlines()
                )
                and not any(evidence in (value.get("dates") or []) for value in details)
            )
            if (
                edited_only
                or (evidence and ("编辑于" in evidence or "更新于" in evidence))
                or not date
                or date != item.published_at
                or not valid_publication(date, now())
                or not any(
                    normalized(evidence) in normalized(v.get("text"))
                    or evidence in (v.get("dates") or [])
                    or normalized(evidence) == normalized(v.get("publication_text"))
                    for v in details
                )
            ):
                mismatch(
                    f"$.items[{index}].published_at",
                    "published_evidence must be copied exactly from this detail's publication_text/dates or explicit original publication line, and published_at must equal that parsed instant (Chinese local dates use +08:00, not Z). Never use edit/update time, infer a year, or add missing seconds. If no original publication evidence is available, set both fields null and report partial for a new unknown-date URL at an established watermark.",
                )
        if urlsplit(item.url).hostname == "www.bilibili.com":
            ready = [v for v in details if v.get("description_present")]
            if ready and item.introduction_kind != "video_description":
                mismatch(f"$.items[{index}].introduction")
            if not ready and result.status == "succeeded":
                mismatch(f"$.items[{index}].introduction")
            for value in details:
                explicit = publication_date(value.get("publication_text"))
                if (
                    explicit
                    and valid_publication(explicit, now())
                    and item.published_at != explicit
                ):
                    mismatch(f"$.items[{index}].published_at")
        if (
            any(len(normalized(v.get("body"))) >= 80 for v in details)
            and (urlsplit(item.url).hostname or "").endswith("zhihu.com")
            and item.introduction_kind != "generated"
            and result.status == "succeeded"
        ):
            mismatch(f"$.items[{index}].introduction")
        body_chunks = sorted(
            [v for v in details if isinstance(v.get("body_total"), int)],
            key=lambda v: v.get("body_offset") or 0,
        )
        body_end = 0
        valid_ranges = True
        for chunk in body_chunks:
            start = chunk.get("body_offset") or 0
            # DOM codepoint ranges are recorded before sanitization. Redaction and
            # URL normalization may change the model-visible string length.
            end = chunk.get("body_end", start + len(chunk.get("body") or ""))
            if (
                type(start) is not int
                or type(end) is not int
                or not 0 <= start <= end <= chunk["body_total"]
            ):
                valid_ranges = False
                break
            if start > body_end:
                break
            body_end = max(body_end, end)
        body_complete = not body_chunks or (
            valid_ranges
            and len({v["body_total"] for v in body_chunks}) == 1
            and body_end >= body_chunks[0]["body_total"]
            and any(v.get("body_truncated") is False for v in body_chunks)
        )
        if item.content_extent == "full" and body_chunks:
            original = "".join(v.get("body") or "" for v in body_chunks)
            returned = "".join(b.text for b in item.blocks if b.type == "text")
            if not body_complete or normalized(original) != normalized(returned):
                mismatch(
                    f"$.items[{index}].content_extent",
                    "Full content must preserve every observed body chunk in order.",
                )
        if item.introduction_kind == "generated" and not body_complete:
            mismatch(
                f"$.items[{index}].introduction",
                "Read and cite all contiguous body ranges from one document generation before generating an introduction.",
            )
        if item.introduction_kind == "generated":

            def supports_introduction(value, block):
                if block.type != "text":
                    return False
                body, quote = normalized(value.get("body")), normalized(block.text)
                if len(body) >= 80:
                    return len(quote) >= 80 and quote in body
                return (
                    20 <= len(body) < 80
                    and quote == body
                    and value.get("body_offset") == 0
                    and type(value.get("body_total")) is int
                    and value.get("body_end") == value["body_total"]
                    and value.get("body_truncated") is False
                )

            if (
                not (urlsplit(item.url).hostname or "").endswith("zhihu.com")
                or not any(
                    any(supports_introduction(v, block) for block in item.blocks) for v in details
                )
                or not item.introduction
                or not 20 <= len(item.introduction) <= 160
            ):
                mismatch(
                    f"$.items[{index}].introduction",
                    "A generated introduction must be 20..160 characters. Cite an exact detail BODY excerpt of at least 80 characters; for a complete 20..79-character body, quote the ENTIRE body with a confirmed complete range. A short prefix of a longer body is insufficient. Generated prose is not the evidence block.",
                )
        elif item.introduction_kind == "video_description":
            if (
                urlsplit(item.url).hostname != "www.bilibili.com"
                or not details
                or not any(
                    normalized(item.introduction) == normalized(v.get("description"))
                    for v in details
                )
            ):
                mismatch(f"$.items[{index}].introduction")
        elif item.introduction is not None:
            mismatch(f"$.items[{index}].introduction")
        if item.cover_image_url and not any(
            safe_url(item.cover_image_url) == safe_url(image["url"])
            for value in details
            for image in value.get("images", [])
        ):
            mismatch(f"$.items[{index}].cover_image_url")
        for block_index, block in enumerate(item.blocks):
            if block.type == "text":
                texts += 1
                matched_text = any(normalized(block.text) in text for text in detail_visible)
                text_matches += matched_text
                if not matched_text:
                    mismatch(f"$.items[{index}].blocks[{block_index}].text")
            else:
                media += 1
                asset = next(asset for asset in result.assets if asset.id == block.asset_id)
                matched_media = any(
                    safe_url(asset.url) == safe_url(image["url"])
                    for value in details
                    for image in value.get("images", [])
                )
                media_matches += matched_media
                if not matched_media:
                    mismatch(f"$.items[{index}].blocks[{block_index}].asset_id")
    return {
        "scope": "cited_bounded_observations",
        "items": len(result.items),
        "url_matches": urls,
        "title_matches": titles,
        "text_blocks": texts,
        "text_matches": text_matches,
        "media_blocks": media,
        "media_matches": media_matches,
        "errors": errors[:50],
        "matched": not errors
        and urls == titles == len(result.items)
        and texts == text_matches
        and media == media_matches,
    }


def article_entries(result):
    entries = []
    for item in result.items:
        introduction = item.introduction or ""
        body = introduction
        if body:
            body = (
                ("视频简介" if item.introduction_kind == "video_description" else "文章简介")
                + "\n\n"
                + body
            )
        # Keep original blocks in their observed order, including inline images.
        assets = {asset.id: asset for asset in result.assets}
        fragments = []
        omitted_image = False
        for block in item.blocks:
            if block.type == "text":
                fragments.append("<p>" + escape(block.text).replace("\n", "<br>") + "</p>")
            else:
                asset = assets[block.asset_id]
                src = image_url(safe_url(asset.url))
                if asset.kind == "image" and (asset.access != "public" or not src):
                    omitted_image = True
                if asset.kind == "image" and asset.access == "public" and src:
                    fragments.append(
                        '<img src="'
                        + escape(src, quote=True)
                        + '" alt="'
                        + escape(block.alt or "", quote=True)
                        + '">'
                    )
        html = "".join(fragments) or (
            "<p>" + escape(body).replace("\n", "<br>") + "</p>" if body else None
        )
        body = item.plain_text() or body
        metadata = display_metadata(item.url, result.target_url, content_type=item.content_type, activity_title=item.activity_label or item.title)
        cover = first_image(html)
        if metadata["media_kind"] == "video":
            cover = image_url(safe_url(item.cover_image_url)) or cover
        entries.append(
            {
                "dedupe_key": hashlib.sha256(
                    (
                        "https://"
                        + (content_identity(item.url)[0] or "")
                        + content_identity(item.url)[1]
                    ).encode()
                ).hexdigest(),
                "title": item.title or "无标题",
                "url": "https://"
                + (urlsplit(item.url).hostname or "")
                + urlsplit(item.url).path.rstrip("/"),
                "author": item.author,
                "published_at": item.published_at,
                "browser_metadata": {
                    "author_verified": item.author is not None,
                    "publication_verified": item.published_at is not None,
                    "watermark_eligible": result.status == "succeeded",
                    "published_evidence": item.published_evidence,
                    "introduction_kind": item.introduction_kind,
                    "introduction_verified": item.introduction_kind is not None,
                    "model": "gpt-6.1-sol",
                },
                "summary": introduction,
                "content_html": html,
                "content_text": body,
                "content_source": "web" if html else "none",
                "cover_image_url": cover,
                "content_extent": ("summary" if omitted_image else item.content_extent)
                if item.blocks
                else ("summary" if html else "none"),
                **metadata,
            }
        )
    return {
        "title": result.source_author,
        "entries": entries,
        "scan_completed": result.status == "succeeded",
    }
