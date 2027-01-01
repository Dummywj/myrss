"""Render the Markdown syntax used by manually authored column lessons."""

import re
from html import escape, unescape

from myrss.content_syntax import MATH, callout_header

PAIR = re.compile(r"^ {0,3}:::pair(?:[ \t]+(.*))?$")
HEADING = re.compile(r"^ {0,3}(#{1,6})(?:[ \t]+|$)(.*)")
FENCE = re.compile(r"^( {0,3})(`{3,}(?!`)[^`]*|~{3,}(?!~).*)$")
QUOTE = re.compile(r"^ {0,3}>[ \t]?")
LIST_ITEM = re.compile(r"^ {0,3}(?P<marker>[-+*]|[0-9]{1,9}[.)])[ \t]+(?P<text>.*)")
RULE = re.compile(r"^ {0,3}(?:(?:\*[ \t]*){3,}|(?:-[ \t]*){3,}|(?:_[ \t]*){3,})$")
TABLE_DIVIDER = re.compile(r":?-+:?")
TABLE_TOKEN = re.compile(MATH.pattern + r"|\\.|[|]|[^\\|$]+|[\\$]")
DESTINATION = r"<[^<>\n]*>|(?:\\.|[^\s()\\]|\([^()\s]*\))*"
TITLE = r"""(?:"(?:\\.|[^"\\\n])*"|'(?:\\.|[^'\\\n])*')"""
INLINE = re.compile(
    rf"(?P<math>{MATH.pattern})"
    r"|(?P<escaped>\\[!-/:-@[-`{-~])"
    r"|(?P<code>(?<!`)(?P<ticks>`+)(?!`)(?P<code_body>.+?)(?<!`)(?P=ticks)(?!`))"
    rf"|(?P<image>!\[(?P<alt>(?:\\.|[^\[\]\\])*)\]\(\s*"
    rf"(?P<src>{DESTINATION})(?:[ \t]+(?P<image_title>{TITLE}))?[ \t]*\))"
    rf"|(?P<link>\[(?P<label>(?:\\.|[^\[\]\\])+)\]\(\s*"
    rf"(?P<href>{DESTINATION})(?:[ \t]+(?P<title>{TITLE}))?[ \t]*\))"
    r"|(?P<emphasis>(?P<delimiter>\*{1,3}|(?<!\w)_{1,3})(?![\s*_])"
    rf"(?P<emphasis_body>(?>{MATH.pattern}|.)+?)(?<!\s)(?P=delimiter)(?![*_]))"
    r"|(?P<break> {2,}\n|\\\n)",
    re.DOTALL,
)
PUNCTUATION_ESCAPE = re.compile(r"\\([!-/:-@[-`{-~])")
MAX_NESTING = 24


def _destination(value: str) -> str:
    if value.startswith("<"):
        value = value[1:-1]
    return escape(unescape(PUNCTUATION_ESCAPE.sub(r"\1", value)))


def _title_attribute(value: str | None) -> str:
    if not value:
        return ""
    title = unescape(PUNCTUATION_ESCAPE.sub(r"\1", value[1:-1]))
    return f' title="{escape(title)}"'


def _image(token: re.Match[str], *, standalone=False, pair=False, shared=False) -> str:
    alt = unescape(PUNCTUATION_ESCAPE.sub(r"\1", token["alt"]))
    src = _destination(token["src"])
    title = _title_attribute(token["image_title"])
    image = f'<img src="{src}" alt="{escape(alt)}"{title}>'
    if not standalone and not pair:
        return image
    layout = ' data-layout="image-pair-item"' if pair else ""
    caption = f"<figcaption>{escape(alt, quote=False)}</figcaption>" if alt.strip() and not shared else ""
    return f"<figure{layout}>{image}{caption}</figure>"


def _pair_block(lines: list[str], index: int, caption: str) -> tuple[str, int]:
    items = []
    while index < len(lines) and lines[index].strip() != ":::":
        line = lines[index].strip()
        index += 1
        if not line:
            continue
        token = INLINE.fullmatch(line)
        if not token or not token["image"] or not token["src"]:
            raise ValueError(":::pair requires one image per nonempty line.")
        items.append(_image(token, pair=True, shared=bool(caption)))
    if index == len(lines) or len(items) != 2:
        raise ValueError(":::pair requires exactly two images and a closing :::.")
    if caption:
        items.append(f'<figcaption data-layout="image-pair-caption">{_inline(caption)}</figcaption>')
    return '<figure data-layout="image-pair">' + "".join(items) + "</figure>", index + 1


def _inline(text: str, depth: int = 0) -> str:
    if depth >= MAX_NESTING:
        return escape(unescape(text), quote=False)
    parts = []
    end = 0
    for token in INLINE.finditer(text):
        parts.append(escape(unescape(text[end:token.start()]), quote=False))
        if token["math"]:
            parts.append(escape(token["math"], quote=False))
        elif token["escaped"]:
            parts.append(escape(token["escaped"][1:], quote=False))
        elif token["code"]:
            code = token["code_body"].replace("\n", " ")
            if code.startswith(" ") and code.endswith(" ") and code.strip(" "):
                code = code[1:-1]
            parts.append(f"<code>{escape(code, quote=False)}</code>")
        elif token["image"]:
            parts.append(_image(token))
        elif token["link"]:
            href = _destination(token["href"])
            title = _title_attribute(token["title"])
            parts.append(f'<a href="{href}"{title}>{_inline(token["label"], depth + 1)}</a>')
        elif token["emphasis"]:
            body = _inline(token["emphasis_body"], depth + 1)
            match len(token["delimiter"]):
                case 1:
                    parts.append(f"<em>{body}</em>")
                case 2:
                    parts.append(f"<strong>{body}</strong>")
                case 3:
                    parts.append(f"<em><strong>{body}</strong></em>")
        else:
            parts.append("<br>\n")
        end = token.end()
    parts.append(escape(unescape(text[end:]), quote=False))
    return "".join(parts)


def _cells(line: str) -> list[str] | None:
    cells = [""]
    has_pipe = False
    for token in TABLE_TOKEN.findall(line.strip()):
        if token == "|":
            cells.append("")
            has_pipe = True
        else:
            cells[-1] += "|" if token == r"\|" else token
    if not has_pipe:
        return None
    if not cells[0]:
        cells.pop(0)
    if cells and not cells[-1]:
        cells.pop()
    return [cell.strip() for cell in cells]


def _table_header(lines: list[str], index: int) -> list[str] | None:
    if index + 1 >= len(lines):
        return None
    header = _cells(lines[index])
    divider = _cells(lines[index + 1])
    if header and divider and len(header) == len(divider) and all(
        TABLE_DIVIDER.fullmatch(cell) for cell in divider
    ):
        return header
    return None


def _table_row(tag: str, cells: list[str]) -> str:
    return "<tr>" + "".join(f"<{tag}>{_inline(cell)}</{tag}>" for cell in cells) + "</tr>"


def _heading_text(heading: re.Match[str]) -> str:
    return re.sub(r"(?:^|[ \t]+)#+[ \t]*$", "", heading[2]).strip()


def _fenced_block(lines: list[str], index: int, fence: re.Match[str]) -> tuple[str, int]:
    opening = fence[2]
    marker = opening[0]
    length = len(opening) - len(opening.lstrip(marker))
    closing = re.compile(rf"^ {{0,3}}{marker}{{{length},}}[ \t]*$")
    indent = len(fence[1])
    body = []
    index += 1
    while index < len(lines) and not closing.fullmatch(lines[index]):
        line = lines[index]
        padding = min(indent, len(line) - len(line.lstrip(" ")))
        body.append(line[padding:] + "\n")
        index += 1
    code = escape("".join(body), quote=False)
    return f"<pre><code>{code}</code></pre>", min(index + 1, len(lines))


def _list_block(lines: list[str], index: int, depth: int) -> tuple[str, int]:
    first = LIST_ITEM.match(lines[index])
    marker = first["marker"]
    ordered = marker[0].isdigit()
    tag = "ol" if ordered else "ul"
    start = f' start="{int(marker[:-1])}"' if ordered and int(marker[:-1]) != 1 else ""
    items = []
    loose = False
    while index < len(lines):
        item = LIST_ITEM.match(lines[index])
        if not item or item["marker"][-1] != marker[-1] or RULE.fullmatch(lines[index]):
            break
        indent = item.start("text")
        body = [item["text"]]
        index += 1
        blank_lines = []
        while index < len(lines):
            line = lines[index]
            if not line.strip():
                blank_lines.append(line)
                index += 1
                continue
            if not line.startswith(" " * indent):
                next_item = LIST_ITEM.match(line)
                loose |= bool(blank_lines and next_item and next_item["marker"][-1] == marker[-1])
                break
            if blank_lines:
                body.extend(blank_line[indent:] for blank_line in blank_lines)
                blank_lines.clear()
                loose = True
            body.append(line[indent:])
            index += 1
        items.append(_blocks(body, depth + 1))
    if not loose:
        items = [re.sub(r"^<p>(.*?)</p>", r"\1", item, count=1, flags=re.DOTALL) for item in items]
    return f"<{tag}{start}>\n" + "\n".join(f"<li>{item}</li>" for item in items) + f"\n</{tag}>", index


def _blocks(lines: list[str], depth: int = 0) -> str:
    if depth >= MAX_NESTING:
        return "<p>" + escape("\n".join(lines), quote=False) + "</p>"
    blocks = []
    index = 0
    while index < len(lines):
        line = lines[index]
        if not line.strip():
            index += 1
        elif fence := FENCE.match(line):
            block, index = _fenced_block(lines, index, fence)
            blocks.append(block)
        elif pair := PAIR.fullmatch(line):
            block, index = _pair_block(lines, index + 1, (pair[1] or "").strip())
            blocks.append(block)
        elif line.lstrip().startswith(("$$", r"\[")) and (
            formula := MATH.match("\n".join(lines[index:]).lstrip())
        ) and "\n" in formula[0]:
            # Lines within display math can look like lists, quotes or rules.
            end = index + formula[0].count("\n") + 1
            blocks.append("<p>" + _inline("\n".join(lines[index:end]).lstrip()) + "</p>")
            index = end
        elif heading := HEADING.match(line):
            level = max(2, min(4, len(heading[1])))
            blocks.append(f"<h{level}>{_inline(_heading_text(heading))}</h{level}>")
            index += 1
        elif RULE.fullmatch(line):
            blocks.append("<hr>")
            index += 1
        elif QUOTE.match(line):
            quoted = []
            while index < len(lines) and (prefix := QUOTE.match(lines[index])):
                quoted.append(lines[index][prefix.end():])
                index += 1
            kind, quoted[0] = callout_header(quoted[0])
            attr = f' data-callout="{kind}"' if kind else ""
            blocks.append(f"<blockquote{attr}>\n{_blocks(quoted, depth + 1)}\n</blockquote>")
        elif LIST_ITEM.match(line):
            block, index = _list_block(lines, index, depth)
            blocks.append(block)
        elif header := _table_header(lines, index):
            rows = []
            index += 2
            while index < len(lines) and (cells := _cells(lines[index])):
                cells = (cells + [""] * len(header))[:len(header)]
                rows.append(_table_row("td", cells))
                index += 1
            head = _table_row("th", header)
            body = "<tbody>\n" + "\n".join(rows) + "\n</tbody>" if rows else ""
            blocks.append(f"<table>\n<thead>{head}</thead>\n{body}</table>")
        else:
            paragraph = [line.lstrip()]
            index += 1
            while index < len(lines) and lines[index].strip():
                line = lines[index]
                if (
                    HEADING.match(line) or FENCE.match(line) or RULE.fullmatch(line)
                    or QUOTE.match(line) or LIST_ITEM.match(line) or _table_header(lines, index)
                    or PAIR.fullmatch(line) or line.lstrip().startswith(("$$", r"\["))
                ):
                    break
                paragraph.append(line.lstrip())
                index += 1
            text = "\n".join(paragraph)
            if (image := INLINE.fullmatch(text.strip())) and image["image"]:
                blocks.append(_image(image, standalone=True))
            else:
                blocks.append("<p>" + _inline(text) + "</p>")
    return "\n".join(blocks)


def render_markdown(markdown: str) -> tuple[str, str | None]:
    """Return semantic HTML and the optional leading Markdown title."""
    markdown = markdown.removeprefix("\ufeff").replace("\r\n", "\n").replace("\r", "\n")
    lines = markdown.removesuffix("\n").split("\n")
    first = next((index for index, line in enumerate(lines) if line.strip()), len(lines))
    heading = HEADING.match(lines[first]) if first < len(lines) else None
    if heading and heading[1] == "#":
        headline = re.sub(r"<[^>]+>", "", _inline(_heading_text(heading)))
        return _blocks(lines[first + 1:]), unescape(headline).strip() or None
    return _blocks(lines), None
