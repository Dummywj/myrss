"""Deterministic Chinese punctuation and CJK/ASCII spacing in editable text."""

import re
from html.parser import HTMLParser

from myrss.content_syntax import MATH

CJK = r"\u2e80-\u2fff\u3040-\u30ff\u3100-\u312f\u3400-\u9fff\uf900-\ufaff\U00020000-\U0003134f"
BOUNDARY = re.compile(rf"(?<=[{CJK}])\s*(?=[A-Za-z0-9])|(?<=[A-Za-z0-9])\s*(?=[{CJK}])")
PROTECTED = re.compile(
    MATH.pattern + r"|(?:https?://|ftp://|www\.)[^\s<>\[\]]+|`[^`]*`|&(?:#\w+|\w+);", re.I
)
MARKERS = re.compile(r"\[\[/?N\d+\]\]")
EXCLUDED = {"pre", "code", "kbd", "samp", "script", "style", "svg", "math"}
INLINE = {"a", "abbr", "b", "bdi", "bdo", "cite", "del", "em", "i", "ins",
          "label", "mark", "q", "s", "small", "span", "strong", "sub", "sup", "u"}


CJK_CHAR = re.compile(rf"[{CJK}]")
PUNCTUATION = str.maketrans(",;:?!", "，；：？！")
FULL_WIDTH = re.compile(r"\s*([，；：？！。、（）“”‘’「」『』【】《》〈〉…])\s*")


def _apply_edits(parts, edits):
    """Keep each original character in its text slot when markup splits a clause."""
    chars = [(char, i) for i, part in enumerate(parts) for char in part]
    for start, end, replacement in sorted(edits, reverse=True):
        # All replacements have a nonempty source span.
        owner = next((slot for char, slot in chars[start:end] if not char.isspace()),
                     chars[start][1])
        chars[start:end] = [(char, owner) for char in replacement]
    result = ["" for _ in parts]
    for char, slot in chars:
        result[slot] += char
    return result


def _punctuated_parts(parts):
    value = "".join(parts)
    protected = [(m.start(), m.end()) for m in PROTECTED.finditer(value)]

    def editable(start, end):
        return not any(a < end and b > start for a, b in protected)

    edits = []
    for match in re.finditer(r"[,;:?!]|\.{3,}|\.", value):
        start, end = match.span()
        if not editable(start, end):
            continue
        left, right = value[:start].rstrip(), value[end:].lstrip()
        before = bool(left and CJK_CHAR.fullmatch(left[-1]))
        after = bool(right and CJK_CHAR.fullmatch(right[0]))
        if match[0] in ",;:?!" and (before or after):
            # Preserve numeric separators and Latin identifiers verbatim.
            if (start and end < len(value)
                    and value[start - 1].isascii() and value[start - 1].isalnum()
                    and value[end].isascii() and value[end].isalnum()):
                continue
            edits.append((start, end, match[0].translate(PUNCTUATION)))
        elif match[0].startswith("...") and before:
            edits.append((start, end, "……"))
        elif (match[0] == "." and start and CJK_CHAR.fullmatch(value[start - 1])
              and (end == len(value) or value[end].isspace()
                   or CJK_CHAR.fullmatch(value[end]))):
            edits.append((start, end, "。"))

    stack = []
    for match in re.finditer(r"[()]", value):
        i = match.start()
        if not editable(i, i + 1):
            continue
        if match[0] == "(":
            stack.append(i)
        elif stack:
            start = stack.pop()
            inner = value[start + 1:i]
            # Calls and Latin-attached parentheses stay ASCII: fma(), Iron(wood), LPDDR5(X).
            if not CJK_CHAR.search(inner) and (not inner.strip() or (
                    start and value[start - 1].isascii() and value[start - 1].isalnum())):
                continue
            left, right = value[:start].rstrip(), value[i + 1:].lstrip()
            if (CJK_CHAR.search(inner)
                    or (left and CJK_CHAR.fullmatch(left[-1]))
                    or (right and CJK_CHAR.fullmatch(right[0]))):
                edits.extend([(start, start + 1, "（"), (i, i + 1, "）")])
    for match in re.finditer(r'"([^"\n]*)"', value):
        if CJK_CHAR.search(match[1]):
            for i, replacement in ((match.start(), "“"), (match.end() - 1, "”")):
                if editable(i, i + 1):
                    edits.append((i, i + 1, replacement))
    parts = _apply_edits(parts, edits)
    value = "".join(parts)
    protected = [(m.start(), m.end()) for m in PROTECTED.finditer(value)]
    return _apply_edits(parts, [(m.start(), m.end(), m[1])
                               for m in FULL_WIDTH.finditer(value)
                               if editable(m.start(), m.end())])


def _spaced_parts(parts):
    """Place spaces in the original text slots, including across inline boundaries."""
    parts = _punctuated_parts(parts)
    joined = "".join(parts)
    protected = [(m.start(), m.end()) for m in PROTECTED.finditer(joined)]
    edits = [m for m in BOUNDARY.finditer(joined)
             if not any(start < m.end() + 1 and end > m.start() for start, end in protected)]
    offsets, offset = [], 0
    for part in parts:
        offsets.append(offset)
        offset += len(part)
    result = list(parts)
    for match in reversed(edits):
        start, end = match.span()
        # Insert in the slot containing the preceding character. Delete whitespace
        # from all intervening slots so the rendered boundary has exactly one space.
        owner = max(i for i, offset in enumerate(offsets) if offset < start) if start else 0
        for i in range(len(parts) - 1, -1, -1):
            left, right = max(start - offsets[i], 0), min(end - offsets[i], len(parts[i]))
            if left < right:
                result[i] = result[i][:left] + result[i][right:]
        position = min(start - offsets[owner], len(parts[owner]))
        result[owner] = result[owner][:position] + " " + result[owner][position:]
    return result


def space_zh_text(value):
    return _spaced_parts([value])[0] if value else value


def space_zh_marked(value):
    if not value:
        return value
    pieces = MARKERS.split(value)
    marked = iter(MARKERS.findall(value))
    return "".join(part + next(marked, "") for part in _spaced_parts(pieces))


def space_zh_html(value):
    if not value:
        return value

    class TextSlots(HTMLParser):
        def __init__(self):
            super().__init__(convert_charrefs=False)
            self.groups, self.slots, self.excluded = [], [], []
            self.lines = [0]
            self.lines.extend(m.end() for m in re.finditer("\n", value))

        def flush(self):
            if self.slots:
                self.groups.append(self.slots)
                self.slots = []

        def handle_starttag(self, tag, attrs):
            if tag not in INLINE:
                self.flush()
            if tag in EXCLUDED or self.excluded:
                self.excluded.append(tag)

        def handle_startendtag(self, tag, attrs):
            if tag not in INLINE:
                self.flush()

        def handle_endtag(self, tag):
            if self.excluded and tag in self.excluded:
                self.excluded = self.excluded[:self.excluded.index(tag)]
            if tag not in INLINE:
                self.flush()

        def handle_data(self, data):
            if not self.excluded:
                line, column = self.getpos()
                start = self.lines[line - 1] + column
                self.slots.append((start, start + len(data)))

        def handle_entityref(self, name):
            # Keep e.g. "&lt;" in the same text run as its math delimiters.
            line, column = self.getpos()
            ref = f"&{name};"
            if has_math and value.startswith(ref, self.lines[line - 1] + column):
                self.handle_data(ref)
            else:
                self.flush()

        def handle_charref(self, name):
            self.handle_entityref("#" + name)

    has_math = MATH.search(value) is not None
    parser = TextSlots()
    parser.feed(value)
    parser.flush()
    edits = []
    for group in parser.groups:
        for (start, end), spaced in zip(group, _spaced_parts([value[a:b] for a, b in group]), strict=True):
            if value[start:end] != spaced:
                edits.append((start, end, spaced))
    for start, end, spaced in reversed(edits):
        value = value[:start] + spaced + value[end:]
    return value


def space_zh_translation(value):
    """Normalize only translated fields; retain sources, indices and fingerprints."""
    if not value:
        return value
    result = dict(value)
    result["blocks"] = [dict(block) for block in value.get("blocks", [])]
    for block in result["blocks"]:
        for field in ("translated_text", "translated_marked"):
            if block.get(field):
                block[field] = space_zh_marked(block[field])
    return result
