"""Translate prose slots while retaining the original parsed HTML tree verbatim."""

import hashlib
import re
from html import escape

from lxml import html

EXCLUDED = {"pre", "code", "script", "style", "svg", "math"}
BLOCKS = {"p", "li", "blockquote", "figcaption", "td", "th", "caption",
          "h1", "h2", "h3", "h4", "h5", "h6"}
MARKER = re.compile(r"\[\[(/?)N(\d+)\]\]")


class StructureValidationError(ValueError):
    """A translated block changed the source text-node marker structure."""


def fingerprint(content):
    return hashlib.sha256(("zh-dom-v1:" + (content or "")).encode()).hexdigest()


def serialize(root):
    return escape(root.text or "") + "".join(
        html.tostring(child, encoding="unicode") for child in root
    )


def prepare(content):
    root = html.fragment_fromstring(content or "", create_parent="div")
    groups = []
    slots = []
    linked_slots = set()
    # XPath text() returns text and tails in reading order, including comment tails.
    for text_node in root.xpath(".//text()"):
        node = text_node.getparent()
        attribute = "tail" if text_node.is_tail else "text"
        parent = node.getparent() if text_node.is_tail else node
        if parent is None:
            continue
        ancestry = [parent, *parent.iterancestors()]
        if any(a.tag in EXCLUDED for a in ancestry):
            continue
        value = str(text_node)
        if not value.strip():
            continue
        owner = next((a for a in ancestry if a.tag in BLOCKS), parent)
        if not groups or groups[-1][0] is not owner:
            groups.append((owner, []))
        # Oversized text nodes are split at sentence/word boundaries, never truncated.
        pieces = re.findall(r".{1,2500}(?:\s+|$)|\S{1,2500}", value, re.S)
        for piece in pieces:
            ident = len(slots)
            slots.append((node, attribute, piece))
            if any(a.tag == "a" for a in ancestry):
                linked_slots.add(ident)
            groups[-1][1].append((ident, piece))
    rows = []
    for owner, entries in groups:
        marked, plain = "", ""
        for ident, value in entries:
            segment = f"[[N{ident}]]{value}[[/N{ident}]]"
            if marked and len(marked) + len(segment) > 6000:
                rows.append({"index": len(rows), "source_text": plain,
                             "marked_source": marked, "translated_text": None,
                             "linked_slots": [ident for ident, _ in entries
                                              if ident in linked_slots
                                              and f"[[N{ident}]]" in marked]})
                marked, plain = "", ""
            marked += segment
            plain += value
        if marked:
            rows.append({"index": len(rows), "source_text": plain,
                         "marked_source": marked, "translated_text": None,
                         "linked_slots": [ident for ident, _ in entries
                                          if ident in linked_slots
                                          and f"[[N{ident}]]" in marked]})
        owner.set("data-block-index", str(len(rows) - 1))
    return root, rows, slots


def validate_markers(source, translated, linked_slots=()):
    expected = MARKER.findall(source)
    if MARKER.findall(translated) != expected:
        raise StructureValidationError("damaged or reordered text placeholders")
    pattern = r"\[\[N(\d+)\]\](.*?)\[\[/N\1\]\]"
    matches = list(re.finditer(pattern, translated, re.S))
    if re.sub(pattern, "", translated, flags=re.S).strip():
        raise StructureValidationError("text outside placeholders")
    linked_slots = set(linked_slots)
    for match in matches:
        original = re.search(r"\[\[N" + match[1] + r"\]\](.*?)\[\[/N" + match[1]
                             + r"\]\]", source, re.S)[1]
        # Chinese often absorbs a leading "The"/"A" into the next slot; tolerate that only
        # for short fragments while the block as a whole still carries translated text.
        absorbed = (int(match[1]) not in linked_slots
                    and original.strip().lower() in {"the", "a", "an"}
                    and any(m[2].strip() for m in matches))
        if original.strip() and not match[2].strip() and not absorbed:
            raise StructureValidationError("missing translated text node")
    return {int(m[1]): m[2] for m in matches}


def render(content, rows):
    root, expected, slots = prepare(content)
    if len(expected) != len(rows):
        raise ValueError("missing DOM blocks")
    translated = {}
    for source, row in zip(expected, rows, strict=True):
        if row["index"] != source["index"] or not row.get("translated_marked"):
            raise ValueError("missing DOM translation")
        translated.update(validate_markers(source["marked_source"], row["translated_marked"]))
    values = {}
    for ident, (node, attribute, original) in enumerate(slots):
        value = translated[ident].strip()
        values.setdefault((node, attribute), []).append(value)
    for (node, attribute), parts in values.items():
        setattr(node, attribute, "".join(parts))
    # Annotations belong only to the compatibility HTML, not the translated DOM.
    original_root = html.fragment_fromstring(content or "", create_parent="div")
    for node, original in zip(root.iter(), original_root.iter(), strict=True):
        node.attrib.clear()
        node.attrib.update(original.attrib)
    return serialize(root)
