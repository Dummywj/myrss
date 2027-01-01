"""Final HTML linting and small, deterministic repairs.

This module deliberately operates on an lxml fragment and never asks a model to
make a formatting decision.  Repairs are limited to text nodes outside code and
preformatted content, and are safe to run repeatedly.
"""

from __future__ import annotations

import re
from collections import Counter
from dataclasses import dataclass
from html import unescape
from urllib.parse import urljoin, urlsplit, urlunsplit

from lxml import html

from myrss.content_syntax import CALLOUT, MATH, callout_header, math_parts
from myrss.display import image_url
from myrss.translation_dom import serialize

PROTECTED = {"a", "code", "pre", "script", "style"}
CODE_ONLY = {"code", "pre"}
MEDIA = {"img", "svg", "video", "audio", "iframe", "table", "hr", "math"}
BLOCKS = {"p", "li", "blockquote", "figcaption", "td", "th", "h1", "h2", "h3", "h4", "h5", "h6"}

MARKDOWN_LINK = re.compile(
    r"(?:(?P<double>\[\[(?P<double_label>[^\]\n]+)\]\])|"
    r"(?P<single>(?<!\!)\[(?P<single_label>[^\]\n]+)\]))"
    r"\(\s*(?P<href>https?://[^\s)]+)(?:\s+[^)]*)?\)", re.I
)
IMAGE_MARKDOWN = re.compile(r"!\[[^\]\n]*\]\(\s*[^)\n]+\)", re.I)
PAIR_FENCE = re.compile(r"(?<!:):::pair\b|(?<!\S):::(?!\S)", re.I)
BARE_URL = re.compile(r"https?://[^\s<>\"']+", re.I)
TRAILING_URL_PUNCT = ".,;:!?)]}" + "，。！？；：、）》」』】〉》」』〕］）"
DOUBLE_ENTITY = re.compile(r"&amp;(?:lt|gt|quot|amp|#(?:x[0-9a-f]+|[0-9]+));", re.I)
# A tag-shaped fragment that never reached a closing ``>`` is what survives
# malformed extraction as visible prose.  Complete escaped examples such as
# ``&lt;div&gt;`` are ordinary text and are intentionally ignored.
RAW_TAG_FRAGMENT = re.compile(r"(?<!&lt;)<\s*/?[a-z][^>\n]{0,120}$", re.I)
BROKEN_SOURCE_TAG = re.compile(r"<\s*/?[a-z][^>\n]{0,120}$", re.I | re.M)
TAG_TOKEN = re.compile(r"</?\s*([a-z][\w:-]*)\b[^>]*>", re.I)


@dataclass(frozen=True)
class HTMLViolation:
    """One lint finding with a stable machine-readable code and evidence."""

    code: str
    evidence: str

    def as_dict(self) -> dict[str, str]:
        return {"code": self.code, "evidence": self.evidence}


def _finding(code: str, evidence: str) -> dict[str, str]:
    return HTMLViolation(code, evidence[:240]).as_dict()


def _root(value: str | None):
    return html.fragment_fromstring(value or "", create_parent="div")


def _protected(element, tags: set[str] = PROTECTED) -> bool:
    return any((ancestor.tag or "").lower() in tags for ancestor in (element, *element.iterancestors()))


def _text_nodes(root):
    for text_node in root.xpath(".//text()"):
        node = text_node.getparent()
        yield text_node, node, bool(text_node.is_tail)


def _safe_url(value: str) -> str:
    return value.rstrip(TRAILING_URL_PUNCT)


def _parts(value: str):
    for protected, text in math_parts(value):
        if protected:
            yield text, None
        else:
            yield from _prose_parts(text)


def _prose_parts(value: str):
    """Yield text and href parts, with Markdown links taking precedence."""
    matches = []
    for match in MARKDOWN_LINK.finditer(value):
        label = match["double_label"] or match["single_label"]
        href = match["href"]
        end = match.end()
        matches.append((match.start(), end, label, href))
    occupied = [(start, end) for start, end, _, _ in matches]
    for match in BARE_URL.finditer(value):
        if any(start <= match.start() < end for start, end in occupied):
            continue
        href = _safe_url(match.group())
        end = match.start() + len(href)
        matches.append((match.start(), end, href, href))
        occupied.append((match.start(), end))
    matches.sort(key=lambda item: item[0])
    cursor = 0
    for start, end, label, href in matches:
        if start < cursor:
            continue
        if start > cursor:
            yield value[cursor:start], None
        yield label, href
        cursor = end
    if cursor < len(value):
        yield value[cursor:], None


def _anchor(label: str, href: str):
    node = html.Element("a", href=href, target="_blank", rel="noopener noreferrer")
    node.text = label
    return node


def _replace_text(node, is_tail: bool, parts):
    """Replace one lxml text or tail node while retaining sibling order."""
    if not is_tail:
        owner = node
        if owner is None:
            return
        node.text = None
        insertion_index = 0
    else:
        owner = node
        parent = owner.getparent() if owner is not None else None
        if parent is None:
            return
        insertion_index = parent.index(owner) + 1
    elements = []
    prefix = ""
    for text, href in parts:
        if href:
            elements.append(_anchor(text, href))
        elif text:
            if elements:
                elements[-1].tail = (elements[-1].tail or "") + text
            else:
                prefix += text
    first_text = prefix or None
    if not is_tail:
        node.text = first_text
        for child in elements:
            node.insert(insertion_index, child)
            insertion_index += 1
    else:
        parent = owner.getparent()
        if first_text is not None:
            owner.tail = first_text
        else:
            owner.tail = None
        for child in elements:
            parent.insert(insertion_index, child)
            insertion_index += 1


def _normalize_text_blocks(root) -> bool:
    changed = False
    for block in root.iter():
        if (block.tag or "").lower() not in BLOCKS:
            continue
        all_text = list(block.xpath(".//text()"))
        values = []
        for text_node in all_text:
            owner = text_node.getparent()
            if not _protected(owner, {"code", "pre", "script", "style"}):
                values.append((text_node, owner, bool(text_node.is_tail)))
        if not values:
            continue
        for index, (text_node, owner, is_tail) in enumerate(values):
            normalized = "".join(
                part if formula else re.sub(r"[ \t\r\n]+", " ", part)
                for formula, part in math_parts(str(text_node))
            )
            if text_node is all_text[0]:
                normalized = normalized.lstrip()
            if text_node is all_text[-1]:
                normalized = normalized.rstrip()
            if normalized != str(text_node):
                if is_tail:
                    owner.tail = normalized
                else:
                    owner.text = normalized
                changed = True
    return changed


def _drop_element(element):
    parent = element.getparent()
    if parent is None:
        return
    tail = element.tail or ""
    previous = element.getprevious()
    if previous is not None:
        previous.tail = (previous.tail or "") + tail
    else:
        parent.text = (parent.text or "") + tail
    parent.remove(element)


def _remove_empty_paragraphs(root) -> bool:
    changed = False
    for paragraph in list(root.iter("p")):
        if any((child.tag or "").lower() in MEDIA for child in paragraph.iterdescendants()):
            continue
        text = (paragraph.text_content() or "").replace("\xa0", "").strip()
        non_break = [child for child in paragraph.iterdescendants() if (child.tag or "").lower() != "br"]
        if not text and not non_break:
            _drop_element(paragraph)
            changed = True
    return changed


def _repair_callouts(root) -> bool:
    changed = False
    for quote in root.iter("blockquote"):
        for text, node, tail in _text_nodes(quote):
            if not text.strip():
                continue
            parent = node.getparent() if tail else node
            kind, body = callout_header(str(text))
            nearest = next(item for item in (parent, *parent.iterancestors()) if item.tag == "blockquote")
            if not kind or _protected(parent) or nearest is not quote:
                break
            quote.set("data-callout", kind)
            setattr(node, "tail" if tail else "text", body)
            following = node.getnext() if tail else next(iter(node), None)
            if not body and following is not None and following.tag == "br":
                _drop_element(following)
            changed = True
            break
    return changed


def repair_html(value: str | None, base: str = "") -> str | None:
    """Apply one idempotent repair pass and sanitize only when it changed DOM."""
    if not value:
        return value
    root = _root(value)
    changed = _repair_callouts(root)
    generated_hrefs: set[str] = set()
    for text_node, owner, is_tail in list(_text_nodes(root)):
        if _protected(owner.getparent() if is_tail else owner):
            continue
        parts = list(_parts(str(text_node)))
        if any(href for _, href in parts):
            _replace_text(owner, is_tail, parts)
            changed = True
            generated_hrefs.update(href for _, href in parts if href)
    changed |= _normalize_text_blocks(root)
    changed |= _remove_empty_paragraphs(root)
    if not changed:
        return value
    from myrss.display import sanitize_html

    cleaned = sanitize_html(serialize(root), base, strip_promotional_links=False) or ""
    if cleaned:
        cleaned_root = _root(cleaned)
        if _remove_empty_paragraphs(cleaned_root):
            cleaned = serialize(cleaned_root)
    # sanitize_html intentionally strips target/rel from ordinary source HTML.
    # Restore only the attributes created by this repair pass, after Bleach has
    # performed its safety filtering.
    if generated_hrefs and cleaned:
        safe_root = _root(cleaned)
        for anchor in safe_root.iter("a"):
            if anchor.get("href") in generated_hrefs:
                anchor.set("target", "_blank")
                anchor.set("rel", "noopener noreferrer")
        cleaned = serialize(safe_root)
    return cleaned


def _raw_nonprotected_matches(value: str, pattern: re.Pattern[str]) -> list[str]:
    """Find patterns in raw HTML while ignoring code/pre/script/style blocks."""
    protected_ranges = []
    for match in re.finditer(r"<(code|pre|script|style)\b[^>]*>.*?</\1\s*>", value or "", re.I | re.S):
        protected_ranges.append((match.start(), match.end()))
    return [m.group() for m in pattern.finditer(value or "")
            if not any(start <= m.start() < end for start, end in protected_ranges)]


def _normalized_url(value: str, base: str = "") -> str:
    value = unescape((value or "").strip())
    absolute = urljoin(base or "", value)
    try:
        parts = urlsplit(absolute)
    except ValueError:
        return value
    if not parts.scheme:
        return value
    host = (parts.hostname or "").lower()
    try:
        port = parts.port
    except ValueError:
        return value
    netloc = host
    if parts.username:
        netloc = parts.netloc.lower()
    elif port and not ((parts.scheme == "http" and port == 80) or (parts.scheme == "https" and port == 443)):
        netloc += f":{port}"
    return urlunsplit((parts.scheme.lower(), netloc, parts.path or "/", parts.query, parts.fragment))


def _hrefs(value: str | None, base: str = "") -> list[str]:
    root = _root(value)
    return [_normalized_url(anchor.get("href", ""), base) for anchor in root.iter("a") if anchor.get("href")]


def _images(value: str | None, base: str = "") -> list[str]:
    root = _root(value)
    return [_normalized_url(image.get("src", ""), base) for image in root.iter("img") if image.get("src")]


def _code_blocks(value: str | None) -> list[str]:
    root = _root(value)
    blocks = root.xpath(".//pre | .//code[not(ancestor::pre)]")
    return [element.text_content() for element in blocks]


def lint_html(value: str | None, *, base: str = "") -> list[dict[str, str]]:
    """Return stable final-HTML violations with short evidence strings."""
    if not value:
        return []
    findings: list[dict[str, str]] = []
    try:
        root = _root(value)
    except Exception as exc:  # pragma: no cover - parser-specific edge cases
        return [_finding("broken_html", f"fragment parse failed: {exc}")]
    for text_node, owner, tail in _text_nodes(root):
        if tail:
            owner = owner.getparent()
        if _protected(owner, {"code", "pre", "script", "style"}):
            continue
        text = MATH.sub(" ", str(text_node))
        if _protected(owner, {"blockquote"}) and (match := CALLOUT.search(text)):
            findings.append(_finding("raw_callout", match.group()))
        if (match := MARKDOWN_LINK.search(text) or IMAGE_MARKDOWN.search(text) or PAIR_FENCE.search(text)):
            findings.append(_finding("raw_markdown_leak", match.group()))
        elif (match := re.search(r"(?m)^\s*#{1,6}\s+", text)) or (match := re.search(r"(?m)^\s*```", text)):
            findings.append(_finding("raw_markdown_leak", match.group()))
        if not _protected(owner) and (match := BARE_URL.search(text)):
            findings.append(_finding("bare_url_in_text", _safe_url(match.group())))
        if match := DOUBLE_ENTITY.search(text):
            findings.append(_finding("double_escaped_entity", match.group()))
        if match := RAW_TAG_FRAGMENT.search(text):
            findings.append(_finding("broken_html", match.group()))
    for match in _raw_nonprotected_matches(value, DOUBLE_ENTITY):
        if not any(item["code"] == "double_escaped_entity" for item in findings):
            findings.append(_finding("double_escaped_entity", match))
    for match in _raw_nonprotected_matches(value, BROKEN_SOURCE_TAG):
        if not any(item["code"] == "broken_html" for item in findings):
            findings.append(_finding("broken_html", match))
    for paragraph in root.iter("p"):
        if any((child.tag or "").lower() in MEDIA for child in paragraph.iterdescendants()):
            continue
        text = (paragraph.text_content() or "").replace("\xa0", "").strip()
        children = [child for child in paragraph.iterdescendants() if (child.tag or "").lower() != "br"]
        if not text and not children:
            findings.append(_finding("empty_paragraph", "<p>"))
    for pair in root.xpath('.//figure[@data-layout="image-pair"]'):
        images = list(pair.iter("img"))
        if len(images) != 2 or not all(
            image_url(img.get("src", "").strip(), base or "https://example.invalid/")
            for img in images
        ):
            findings.append(_finding("invalid_image_pair", "Expected exactly two valid images"))
    for image in root.iter("img"):
        src = (image.get("src") or "").strip()
        if re.match(r"(?i)^(?:file://|/(?:tmp|home|Users)(?:/|$))", src):
            findings.append(_finding("local_media_leak", src))
    # Keep one evidence item per rule.  The gate only needs the code, while the
    # first location makes diagnostics useful to operators.
    return list({item["code"]: item for item in findings}.values())


def parity_violations(original: str | None, translated: str | None, *, base: str = "") -> list[dict[str, str]]:
    """Compare immutable URL and code slots between source and translation."""
    findings = []
    if Counter(_hrefs(original, base)) != Counter(_hrefs(translated, base)):
        findings.append(_finding("link_href_parity", f"source={_hrefs(original, base)!r} translated={_hrefs(translated, base)!r}"))
    if Counter(_images(original, base)) != Counter(_images(translated, base)):
        findings.append(_finding("image_src_parity", f"source={_images(original, base)!r} translated={_images(translated, base)!r}"))
    source_code, translated_code = _code_blocks(original), _code_blocks(translated)
    if source_code != translated_code:
        findings.append(_finding("code_immutability", f"source={source_code!r} translated={translated_code!r}"))
    return findings


def lint_article(article, *, base: str | None = None) -> list[dict[str, str]]:
    """Lint one Article-like object, including bilingual parity when present."""
    base = base if base is not None else getattr(article, "url", None) or getattr(article, "canonical_url", "") or ""
    findings = []
    for field in ("content_html", "content_html_zh"):
        value = getattr(article, field, None)
        if value:
            findings.extend(lint_html(value, base=base))
    original, translated = getattr(article, "content_html", None), getattr(article, "content_html_zh", None)
    if original and translated:
        findings.extend(parity_violations(original, translated, base=base))
    return list({(item["code"], item["evidence"]): item for item in findings}.values())


# Explicit aliases make the small public surface convenient for callers and
# preserve readable names in tests and operational scripts.
check_html = lint_html
check_article = lint_article
repair = repair_html

