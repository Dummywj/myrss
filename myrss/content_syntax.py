"""Reader syntax shared by Markdown, HTML repair and translation."""

import re

CALLOUT_TYPES = frozenset({"note", "tip", "important", "warning", "caution"})
CALLOUTS = {
    **{kind: kind for kind in CALLOUT_TYPES},
    "info": "note", "abstract": "note", "summary": "note", "quote": "note",
    "example": "note", "todo": "important", "hint": "tip", "success": "tip",
    "attention": "warning", "danger": "caution", "error": "caution",
}
CALLOUT = re.compile(r"\[!(" + "|".join(CALLOUTS) + r")\]", re.I | re.ASCII)


def callout_header(text: str) -> tuple[str | None, str]:
    stripped = text.lstrip()
    if marker := CALLOUT.match(stripped):
        return CALLOUTS[marker[1].lower()], stripped[marker.end():].lstrip()
    return None, text


# A single dollar must hug its contents and cannot close before another price.
# A numeric start needs a variable or operator, avoiding e.g. "$100 to $200".
MATH = re.compile(
    r"(?<!\\)(?:"
    r"\$\$[\s\S]+?(?<!\\)\$\$"
    r"|\\\[[\s\S]+?\\\]"
    r"|\\\([\s\S]+?\\\)"
    r"|(?<!\$)\$latex\s+(?:\\.|[^\\$])+?\$"
    r"|(?<!\$)\$(?![\s$])(?:(?!\d)|(?=\d+(?:\.\d+)?(?:[a-zA-Z]|[ \t]*[+*/=^_\\<>-])))"
    r"(?:\\[^\n]|[^\\$\n])+(?<!\s)\$(?![\d$])"
    r")"
)


def math_parts(value: str, *, include_padding=False):
    """Yield (is_math, text) without altering delimiters or whitespace."""
    start = 0
    for match in MATH.finditer(value):
        left, right = match.span()
        if include_padding:
            # Translation strips prose at slot boundaries. Keep the original
            # separation around a formula, even if it has a numeric neighbour.
            while left > start and value[left - 1].isspace():
                left -= 1
            while right < len(value) and value[right].isspace():
                right += 1
        if left > start:
            yield False, value[start:left]
        yield True, value[left:right]
        start = right
    if start < len(value):
        yield False, value[start:]
