"""Reusable translation checks shared by the harness, the CLI and offline regression.

Every check has a name and a level.  Only ``blocking`` issues reject a translation; ``warning``
issues are recorded in the quality report.  In ``plain`` mode (a block translated as bare Chinese
text after slot mode kept failing) only the checks in ``PLAIN_BLOCKING`` stay blocking.
"""

import re
from collections import Counter
from dataclasses import dataclass, replace

from myrss.translation_dom import MARKER, validate_markers

CJK = re.compile(r"[㐀-鿿぀-ヿ가-힯]")
SLOT = re.compile(r"\[\[N(\d+)\]\](.*?)\[\[/N\1\]\]", re.S)
# English the article itself quotes or types as a command stays English in a good translation.
QUOTED_LITERAL = re.compile(r"[“\"「『`][^”\"」』`\n]{1,300}[”\"」』`]")
SLASH_COMMAND = re.compile(r"(?<![A-Za-z0-9_/])/[A-Za-z][\w-]*(?:[ \t]+[A-Za-z0-9][\w'’.-]*)*")
MAX_TRANSLATION_CHARS = 16000
# Chinese characters per source character. Calibrated 2026-12-13 on 397 published articles
# (13,736 blocks of 40+ chars): median 0.26, p1 0.118, p99 0.36, max 1.31. Shorter blocks are
# mostly name lists and credits, so the band is deliberately loose and only warns.
LENGTH_RATIO_BAND = (0.08, 0.6)
# Plain mode relaxes formatting, never the translation: leftover English prose still blocks.
PLAIN_BLOCKING = frozenset({"structure", "no_invented_html", "chinese_present", "untranslated_prose"})


@dataclass(frozen=True)
class Issue:
    check: str
    level: str  # "blocking" | "warning"
    block: int
    detail: str  # short; never more than ~80 characters of article text


CHECKS = {}


def check(name, level):
    """Register ``fn(source_row, translated, mode) -> detail | None`` as a named check."""

    def register(fn):
        def run(source_row, translated, mode="slot"):
            detail = fn(source_row, translated, mode)
            if not detail:
                return []
            return [Issue(name, level, source_row.get("index", -1), detail[:80])]

        run.check_name, run.level, run.__doc__ = name, level, fn.__doc__
        CHECKS[name] = run
        return run

    return register


def absorb_outside(translated):
    """Chinese often needs a word after the last slot ("...由 X 提供"); fold stray text into the
    nearest slot so nothing is lost and order is kept. Fully slot-free text is left as is."""
    found = list(SLOT.finditer(translated))
    if not found:
        return translated
    pieces, cursor = [], 0
    for i, match in enumerate(found):
        lead = translated[cursor:match.start()]
        body = match.group(2)
        if lead.strip():
            body = lead + body if i == 0 else body
            if i > 0:
                pieces[-1] = pieces[-1].replace(f"[[/N{found[i - 1].group(1)}]]",
                                                lead + f"[[/N{found[i - 1].group(1)}]]")
        pieces.append(f"[[N{match.group(1)}]]{body}[[/N{match.group(1)}]]")
        cursor = match.end()
    tail = translated[cursor:]
    if tail.strip():
        last = found[-1].group(1)
        pieces[-1] = pieces[-1].replace(f"[[/N{last}]]", tail + f"[[/N{last}]]")
    return "".join(pieces)


def _strip_literals(text_):
    return SLASH_COMMAND.sub(" ", QUOTED_LITERAL.sub(" ", text_))


def _name_list(label):
    """Bylines and photo credits ("Charles I. Jones, Johannes Hermle, ...") keep their
    Latin names; every entry must be a short run of capitalized words or initials."""
    parts = [part.strip() for part in re.split(r"\s*(?:[,;/|·&]|\band\b)\s*", label)]
    parts = [part for part in parts if part]
    if len(parts) < 3:
        return False
    for part in parts:
        words = part.split()
        if not 1 <= len(words) <= 4:
            return False
        if not all(re.fullmatch(r"(?:[A-Z][A-Za-z'’.-]*|[A-Z]\.)", word) for word in words):
            return False
    return True


def _added_tags(translated, source):
    """Reject HTML the model invented, but keep tag-like text the article itself quotes
    (for example a literal <system-reminder> in a prose paragraph)."""
    return any(tag not in source for tag in re.findall(r"<[^>]+>", translated))


def source_of(row):
    """Marked source when the row has one (stored blocks, request rows), else plain text."""
    return row.get("marked_source") or row.get("source_text") or ""


def _label_segment(bare):
    """One segment of a non-prose block: a name, handle, site name or title-case phrase."""
    bare = re.sub(r"^\s*[A-Z][a-z]+:\s+", "", bare)  # "Photo: jdoe_42"
    tokens = [w for w in re.findall(r"[A-Za-z][\w'’-]*", bare) if len(w) >= 3]
    capitals = sum(w[0].isupper() for w in tokens)
    # One token is an identifier or name; up to three must all be capitalized so a short
    # untranslated sentence ("This works fine") fails; longer labels need a majority.
    title_case = len(tokens) <= 1 or (
        capitals == len(tokens) if len(tokens) <= 3 else capitals * 2 >= len(tokens))
    # Product and identifier labels with digits (GCC：div32, clang 21) keep their Latin text.
    lowercase_words = [w for w in tokens if w.isalpha() and w.islower()]
    title_case = title_case or (bool(re.search(r"\d", bare)) and len(lowercase_words) <= 1)
    return (len(bare.split()) <= 10 and title_case
            and not re.search(r"[.!?]\s+\S", bare)) or _name_list(bare)


def _unchanged_label(translated):
    """Non-prose blocks (names, numbers, formulas, table cells, title-like labels) may carry
    no Chinese. Judge the content, not equality: the model often reformats punctuation.
    Newlines and credit separators ("cupcakelogic / Tumblr") split the block
    and every non-empty segment must be label-like on its own."""
    bare = re.sub(r"(?:https?://|www\.)\S+", " ", MARKER.sub("", translated))
    segments = [seg for seg in re.split(r"\n|\s[/|·]\s", bare) if seg.strip()]
    return all(_label_segment(seg) for seg in segments) if segments else _label_segment(bare)


@check("structure", "blocking")
def structure(row, translated, mode):
    """Non-empty string within the length cap; placeholders intact in slot mode."""
    if not isinstance(translated, str) or not translated.strip() or len(translated) > MAX_TRANSLATION_CHARS:
        return "invalid translation"
    source = source_of(row)
    if mode == "slot" and MARKER.search(source):
        try:
            validate_markers(source, translated)
        except ValueError as exc:
            return str(exc)


@check("no_invented_html", "blocking")
def no_invented_html(row, translated, mode):
    """No tag the source does not itself contain."""
    if _added_tags(translated, source_of(row)):
        return "invalid translation"


@check("chinese_present", "blocking")
def chinese_present(row, translated, mode):
    """Prose must contain Chinese; unchanged labels and name lists are exempt."""
    if not CJK.search(translated) and not _unchanged_label(translated):
        return "translation is not Chinese"


@check("untranslated_prose", "blocking")
def untranslated_prose(row, translated, mode):
    """A long run of English words outside quoted literals and slash commands."""
    prose = _strip_literals(MARKER.sub("", translated))
    if not _unchanged_label(translated) and re.search(r"(?:[A-Za-z][A-Za-z'’-]*[ ,;:]+){7,}[A-Za-z]", prose):
        return "untranslated English prose"


@check("numbers_changed", "warning")
def numbers_changed(row, translated, mode):
    """Source digit groups missing from the translation; extra digits (date conversions such as
    "March 26" -> "3 月 26 日") are ignored. Only warns."""
    before = Counter(re.findall(r"\d+", MARKER.sub("", source_of(row))))
    after = Counter(re.findall(r"\d+", MARKER.sub("", translated)))
    if missing := sorted((before - after).elements()):
        return f"missing {missing[:6]}"


@check("length_ratio", "warning")
def length_ratio(row, translated, mode):
    """Chinese characters per source character outside LENGTH_RATIO_BAND."""
    source = " ".join(MARKER.sub("", source_of(row)).split())
    if len(source) < 40 or not CJK.search(translated):
        return None
    ratio = len(CJK.findall(translated)) / len(source)
    if not LENGTH_RATIO_BAND[0] <= ratio <= LENGTH_RATIO_BAND[1]:
        return f"zh/en ratio {ratio:.2f}"


def run_block_checks(row, translated, mode="slot"):
    """All issues for one block; plain mode downgrades everything outside PLAIN_BLOCKING."""
    issues = []
    for run in CHECKS.values():
        found = run(row, translated, mode)
        issues.extend(found)
        if run.check_name == "structure" and found:
            break  # later checks assume a non-empty string
    if mode == "plain":
        issues = [i if i.check in PLAIN_BLOCKING else replace(i, level="warning") for i in issues]
    return issues


def blocking(issues):
    return [issue for issue in issues if issue.level == "blocking"]


def run_checks(source_rows, translated_by_index, *, mode="slot"):
    """Check every row that has a translation; rows flagged ``plain_text`` use plain mode."""
    issues = []
    for row in source_rows:
        translated = translated_by_index.get(row["index"])
        if translated is None:
            continue
        issues.extend(run_block_checks(row, translated, "plain" if row.get("plain_text") else mode))
    return issues


def blocks_report(blocks):
    """Per-block report for stored translation blocks (read-only)."""
    translated = {b["index"]: b["translated_marked"] for b in blocks if b.get("translated_marked")}
    issues = run_checks(blocks, translated)
    by_block = {}
    for issue in issues:
        by_block.setdefault(issue.block, []).append(
            {"check": issue.check, "level": issue.level, "detail": issue.detail})
    return {
        "blocks": len(blocks),
        "translated": len(translated),
        "untranslated": [b["index"] for b in blocks if b["index"] not in translated],
        "plain_text_blocks": [b["index"] for b in blocks if b.get("plain_text")],
        "blocking_count": sum(i.level == "blocking" for i in issues),
        "warning_count": sum(i.level == "warning" for i in issues),
        "issues": {str(k): v for k, v in sorted(by_block.items())},
    }


