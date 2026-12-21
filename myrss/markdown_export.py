"""Render sanitized feed fragments without fetching linked resources."""

import re
from textwrap import indent

from lxml import etree, html

from myrss.display import list_number


def _code(text, block):
    ticks = max((len(run) for run in re.findall(r"`+", text)), default=0)
    fence = "`" * max(3 if block else 1, ticks + 1)
    pad = "\n" if block else (" " if ticks else "")
    return fence + pad + text.strip("\n") + pad + fence


def _list(node):
    lines = []
    index = list_number(node.get("start"))
    if index is None:
        index = 1
    for item in node.findall("li"):
        if (value := list_number(item.get("value"))) is not None:
            index = value
        marker = f"{index}. " if node.tag == "ol" else "- "
        index += 1
        body = _children(item).strip()
        if body:
            lines.append(marker + indent(body, " " * len(marker)).lstrip())
    return "\n".join(lines)


def _table(node):
    rows = []
    for row in node.xpath("./tr|./thead/tr|./tbody/tr|./tfoot/tr"):
        cells = [
            re.sub(r"\s*\n+\s*", "<br>", _children(cell).strip()).replace("|", r"\|")
            for cell in row.xpath("./th|./td")
        ]
        if cells:
            rows.append(cells)
    if not rows:
        return ""
    width = max(map(len, rows))
    rows.insert(1, ["---"] * width)
    return "\n".join("| " + " | ".join(r + [""] * (width - len(r))) + " |" for r in rows)


def _text(value):
    return re.sub(r"\s+", " ", value or "")


def _children(node):
    return _text(node.text) + "".join(_render(c) + _text(c.tail) for c in node)


def _render(node):
    tag = node.tag
    if not isinstance(tag, str):
        return ""
    if tag == "br":
        return "\n"
    if tag == "hr":
        return "\n\n---\n\n"
    if tag == "img":
        alt = node.get("alt") or node.get("title") or ""
        src = node.get("src", "")
        if not src or src.startswith("data:") or "/api/v1/images/" in src:
            return alt
        return f"![{alt}]({src})"
    if tag in {"code", "pre"}:
        text = node.text_content()
        if not text.strip():
            return ""
        code = _code(text, tag == "pre")
        return f"\n\n{code}\n\n" if tag == "pre" else code
    if tag in {"ul", "ol"}:
        return "\n" + _list(node) + "\n"
    if tag == "table":
        return "\n\n" + _table(node) + "\n\n"
    raw = _children(node)
    body = raw.strip()
    if not body:
        return ""
    if tag in {"strong", "b", "em", "i"}:
        mark = "**" if tag in {"strong", "b"} else "*"
        return mark + body + mark
    if tag == "a" and node.get("href"):
        return f"[{body}]({node.get('href')})"
    if re.fullmatch("h[1-6]", tag):
        body = "#" * int(tag[1]) + " " + body
    elif tag == "blockquote":
        body = indent(body, "> ", lambda _: True)
    elif tag not in {"p", "div", "section", "article", "figure", "figcaption", "header"}:
        return raw
    return f"\n\n{body}\n\n"


def to_markdown(markup, fallback=""):
    if markup:
        try:
            root = html.fragment_fromstring(markup, create_parent="div")
            etree.strip_elements(root, "script", "style", "noscript", "template", with_tail=False)
            output = _children(root).strip()
            if output:
                return re.sub(r"\n(?:[ \t]*\n){2,}", "\n\n", output)
        except (etree.LxmlError, ValueError, RecursionError):
            pass
    return (fallback or "").strip()
