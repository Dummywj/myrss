"""Recognize link aggregators without treating their metadata as article prose."""

import re
from html import escape
from urllib.parse import urlsplit

from lxml import html

from myrss.display import image_url

SHORT_FORM_PLATFORMS = {"uestc", "zhihu", "bilibili"}


def teaser(value):
    """Short feed prose ending in a truncation marker, possibly before a source link."""
    root = fragment(value)
    text = " ".join(root.itertext()).strip()
    if len(text) >= 1500:
        return False
    links = root.xpath(".//a[@href]")
    if links:
        label = " ".join(links[-1].itertext()).strip()
        if (re.fullmatch(r"Source|Read more|Continue reading|Read the full story", label, re.I)
                and text.endswith(label)):
            text = text[:-len(label)].rstrip()
    return bool(re.search(r"(?:…|\.{3}|\[…\]|\[\.{3}\])$", text))


def fragment(value):
    return html.fragment_fromstring(value or "", create_parent="div")


def stub(value):
    root = fragment(value)
    text = root.text_content().strip()
    if re.search(r"(?:Article|Comments) URL\s*:", text, re.I):
        return True
    linked = sum(len(a.text_content().strip()) for a in root.xpath(".//a"))
    # Short link lists with little prose are descriptions, even in content:encoded.
    return bool(text and root.xpath(".//a[@href]") and linked / len(text) >= 0.7)


def hn_item(url):
    parts = urlsplit(url or "")
    return parts.hostname == "news.ycombinator.com" and parts.path == "/item"


def article_url(entry):
    url = entry.get("url")
    if url and not hn_item(url) and urlsplit(url).hostname != "lobste.rs":
        return url
    text = " ".join(fragment(entry.get("content_html") or entry.get("summary")).itertext())
    match = re.search(r"Article URL\s*:\s*(https?://[^\s<>]+)", text, re.I)
    return image_url(match.group(1)) if match else url


def footer(entry):
    root = fragment(entry.get("content_html") or entry.get("summary"))
    text = " ".join(root.itertext())
    links = [a.get("href") for a in root.xpath(".//a[@href]")]
    comments = next(
        (u for u in links if image_url(u)
         and (hn_item(u) or urlsplit(u).hostname == "lobste.rs")),
        None,
    )
    if not comments:
        match = re.search(r"Comments URL\s*:\s*(https?://[^\s<>]+)", text, re.I)
        candidate = image_url(match.group(1)) if match else None
        if candidate and (hn_item(candidate) or urlsplit(candidate).hostname == "lobste.rs"):
            comments = candidate
    if not comments:
        return ""
    details = []
    for label in ("Points", "# Comments"):
        match = re.search(re.escape(label) + r"\s*:\s*(\d+)", text, re.I)
        if match:
            details.append(f"{label}: {match.group(1)}")
    details.append(f'<a href="{escape(comments, quote=True)}">Comments</a>')
    return '<p><em>' + " · ".join(details) + '</em></p>'


def self_post_body(entry):
    """hnrss includes HN item text before its metadata; keep that existing prose."""
    if not hn_item(article_url(entry)):
        return None
    root = fragment(entry.get("content_html"))
    for node in list(root.xpath('.//p')):
        text = " ".join(node.itertext()).strip()
        if re.match(r"^(?:Article URL|Comments URL|Points|# Comments)\s*:", text, re.I):
            node.getparent().remove(node)
    if not root.text_content().strip():
        return None
    return html.tostring(root, encoding="unicode")
