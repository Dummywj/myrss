"""Deterministic CJK/ASCII spacing without rewriting markup or protected text."""

import re
from html.parser import HTMLParser

CJK = r"\u2e80-\u2fff\u3040-\u30ff\u3100-\u312f\u3400-\u9fff\uf900-\ufaff\U00020000-\U0003134f"
BOUNDARY = re.compile(rf"(?<=[{CJK}])\s*(?=[A-Za-z0-9])|(?<=[A-Za-z0-9])\s*(?=[{CJK}])")
PROTECTED = re.compile(r"(?:https?://|ftp://|www\.)[^\s<>\[\]]+|`[^`]*`", re.I)
MARKERS = re.compile(r"\[\[/?N\d+\]\]")
EXCLUDED = {"pre", "code", "script", "style", "svg", "math"}
INLINE = {"a", "abbr", "b", "bdi", "bdo", "cite", "del", "em", "i", "ins",
          "label", "mark", "q", "s", "small", "span", "strong", "sub", "sup", "u"}


def _spaced_parts(parts):
    """Place spaces in the original text slots, including across inline boundaries."""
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
            self.flush()

        def handle_charref(self, name):
            self.flush()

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
