"""Conservative removal of standalone publisher cross-promotion links."""

import re
from dataclasses import dataclass

from lxml import html

from myrss.translation_dom import serialize

BLOCKS = {"p", "div", "h2", "h3", "h4", "h5", "h6", "li", "ul", "ol", "blockquote"}
PROTECTED = {"figure", "figcaption", "pre", "code", "table", "img", "video", "audio", "picture"}
PROMO_LABEL = re.compile(r"(?:Read(?:\s+more)?|Related(?:\s+reading)?|See\s+also|More|Listen|Watch)\s*:\s*", re.I)


def _compact(value):
    return re.sub(r"\s+", "", value)


def is_related_link_block(node):
    if node.tag not in BLOCKS - {"ul", "ol"} or any(a.tag in PROTECTED for a in node.iterancestors()):
        return False
    if any(child.tag in PROTECTED for child in node.iterdescendants()):
        return False
    nested = [child for child in node.iterdescendants() if child.tag in BLOCKS]
    if nested:
        # Match the leaf block instead of deleting its surrounding article container.
        return False
    links = node.xpath('.//a')
    if len(links) != 1 or not links[0].get("href"):
        return False
    link = links[0]
    visible = "".join(node.itertext()).strip()
    link_text = _compact("".join(link.itertext()))
    if not link_text:
        return False
    if (visible.startswith("[") and visible.endswith("]")) or (
        visible.startswith("【") and visible.endswith("】")
    ):
        inner = _compact(visible[1:-1])
        # Bracketed numeric citations are editorial content, including linked [1].
        if re.fullmatch(r"\d+(?:[-,，–]\d+)*", inner):
            return False
        return bool(inner) and len(link_text) / len(inner) >= 0.8
    outside = "".join(
        str(part) for part in node.xpath('.//text()')
        if not any(a is link for a in (
            part.getparent().iterancestors() if part.is_tail else
            [part.getparent(), *part.getparent().iterancestors()]
        ))
    ).strip()
    return bool(
        PROMO_LABEL.fullmatch(outside)
        and _compact(visible) == _compact(outside) + link_text
    )


def related_link_blocks(root):
    return [node for node in root.iterdescendants() if is_related_link_block(node)]


def drop_blocks(nodes):
    parents = []
    for node in nodes:
        parents.append(node.getparent())
        node.drop_tree()  # Preserve tail text belonging to the surrounding article.
    # A list of promo-only li blocks should not leave an empty list behind.
    for parent in dict.fromkeys(parents):
        if (parent is not None and parent.getparent() is not None and parent.tag in {"ul", "ol"}
                and not len(parent) and not (parent.text or "").strip()):
            parent.drop_tree()


@dataclass
class CleanedRelatedLinks:
    content_html: str | None
    removed: list[str]


def strip_related_links(value):
    if not value:
        return CleanedRelatedLinks(value, [])
    root = html.fragment_fromstring(value, create_parent="div")
    nodes = related_link_blocks(root)
    if not nodes:
        return CleanedRelatedLinks(value, [])
    removed = [" ".join(node.itertext()).strip() for node in nodes]
    drop_blocks(nodes)
    return CleanedRelatedLinks(serialize(root), removed)
