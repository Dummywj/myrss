"""Bilingual article text preparation and hybrid ranking."""

import hashlib
import math
import re
import unicodedata
from collections import Counter
from dataclasses import dataclass
from itertools import pairwise

from lxml import etree, html
from sqlalchemy import any_, case, select

from myrss.config import settings
from myrss.models import Article, ArticleSearchChunk
from myrss.search_embeddings import EmbeddingError, chunk_vectors, log, query_vectors
from myrss.translation_dom import BLOCKS

BODY_MIN = 450
BODY_MAX = 650
BODY_OVERLAP = 80
SNIPPET_LENGTH = 128
TITLE_MAX = 200
SUMMARY_MAX = 400
AI_SUMMARY_MAX = 800
SUMMARY_CHUNK_MAX = 1500
MIN_SIMILARITY = 0.45
RRF_K = 60
FIELD_WEIGHTS = {"title": 3.5, "summary": 1.6, "body": 1.0}
HTML_MARKUP = re.compile(r"</?[a-zA-Z][^<>]*>|&(?:\w+|#[xX]?[0-9a-fA-F]+);")
HTML_BREAKS = BLOCKS | {"article", "br", "dd", "div", "dt", "hr", "section", "tr"}
CJK = r"\u3400-\u4dbf\u4e00-\u9fff\uf900-\ufaff\U00020000-\U000323af"
CJK_RUNS = re.compile(f"[{CJK}]+")
WORDS = re.compile(r"[a-z0-9]+(?:[-_./][a-z0-9]+)*")
BODY_BREAKS = re.compile(r"\n\n|[。！？；]+|[.!?](?=\s)|\s+")


def compact(value):
    return " ".join(unicodedata.normalize("NFC", value).split())


def paragraphs(markup):
    if not markup or not markup.strip():
        return []
    root = html.fragment_fromstring(markup, create_parent="div")
    for node in root.xpath(".//script | .//style | .//template | .//noscript | .//iframe"):
        node.drop_tree()
    parts = []
    for event, node in etree.iterwalk(root, events=("start", "end")):
        if event == "start":
            if node.tag in HTML_BREAKS:
                parts.append("\n\n")
            if isinstance(node.tag, str) and node.text:
                parts.append(node.text.replace("\r", " ").replace("\n", " "))
        else:
            if node.tag in HTML_BREAKS:
                parts.append("\n\n")
            if node.tail:
                parts.append(node.tail.replace("\r", " ").replace("\n", " "))
    return [clean for part in "".join(parts).split("\n\n") if (clean := compact(part))]


def plain(value):
    if not value:
        return ""
    if HTML_MARKUP.search(value):
        return " ".join(paragraphs(value))
    return compact(value)


def body_chunks(paragraph_list):
    body = "\n\n".join(paragraph_list)
    start = 0
    while len(body) - start > BODY_MAX:
        end = start + BODY_MAX
        breaks = list(BODY_BREAKS.finditer(body, start + BODY_MIN, end))
        if breaks:
            boundary = max(breaks, key=lambda match: (
                match[0] == "\n\n", not match[0].isspace(), match.end(),
            ))
            end = boundary.end()
        yield body[start:end].strip()
        start = end - BODY_OVERLAP
        if internal_space := re.match(r"\w{1,15}\s+", body[start:end]):
            if body[start - 1].isalnum():
                start += internal_space.end()
    if final := body[start:].strip():
        yield final


@dataclass(frozen=True)
class Chunk:
    kind: str
    content: str

    @property
    def fingerprint(self):
        return hashlib.sha256(self.content.encode()).hexdigest()


def prepare_chunks(article):
    title_zh = plain(article.title_zh)[:TITLE_MAX]
    title = plain(article.title)[:TITLE_MAX]
    ai_summary = plain(article.ai_summary_html)[:AI_SUMMARY_MAX]
    summary_zh = plain(article.summary_zh)[:SUMMARY_MAX]
    summary = plain(article.summary)[:SUMMARY_MAX]
    summary_fields = dict.fromkeys(filter(None, (
        title_zh, title, ai_summary, summary_zh, summary,
    )))
    summary_content = "\n\n".join(summary_fields)[:SUMMARY_CHUNK_MAX]
    chunks = [Chunk("summary", summary_content)]
    body = paragraphs(article.content_html_zh) or paragraphs(article.content_html)
    if not body:
        body = [clean for part in (article.content_text or "").splitlines() if (clean := plain(part))]
    chunks.extend(Chunk("body", content) for content in body_chunks(body))
    return chunks


def fold(text):
    if text.isascii():
        return text.lower()
    return "".join(
        char for char in unicodedata.normalize("NFKD", text.casefold())
        if not unicodedata.combining(char)
    )


def tokenize(text):
    normalized = fold(text)
    terms = set(WORDS.findall(normalized))
    for run in CJK_RUNS.findall(normalized):
        terms.add(run)
        terms.update(a + b for a, b in pairwise(run))
    return terms


def term_pattern(term):
    escaped = re.escape(term)
    left = "(?<![a-z0-9])" if term[0].isascii() and term[0].isalnum() else ""
    right = "(?![a-z0-9])" if term[-1].isascii() and term[-1].isalnum() else ""
    return re.compile(left + escaped + right)


class LexicalQuery:
    def __init__(self, query):
        phrase = fold(compact(query))
        self.phrase = term_pattern(phrase) if phrase else None
        self.words = {term: term_pattern(term) for term in sorted(tokenize(query))}

    def matches(self, text):
        folded = fold(text)
        counts = {
            term: count for term, pattern in self.words.items()
            if (count := sum(1 for _ in pattern.finditer(folded)))
        }
        return counts, bool(self.phrase and self.phrase.search(folded))

    def snippet(self, text):
        parts = [fold(char) for char in text]
        folded = "".join(parts)
        offsets = [index for index, part in enumerate(parts) for _ in part]
        ranges = [
            (offsets[match.start()], offsets[match.end() - 1] + 1)
            for pattern in self.words.values() for match in pattern.finditer(folded)
        ]
        phrase = self.phrase.search(folded) if self.phrase else None
        if phrase:
            focus = offsets[phrase.start()]
            ranges.append((focus, offsets[phrase.end() - 1] + 1))
        elif ranges:
            focus = min(ranges, key=lambda pair: (pair[0], pair[0] - pair[1]))[0]
        else:
            focus = 0
        start = min(max(0, focus - 40), max(0, len(text) - SNIPPET_LENGTH))
        end = min(len(text), start + SNIPPET_LENGTH)
        snippet = ("…" if start else "") + text[start:end].strip()
        if end < len(text):
            snippet += "…"
        spans = []
        for left, right in sorted(ranges):
            if not start <= left < right <= end:
                continue
            if spans and left < spans[-1][1]:
                spans[-1] = (spans[-1][0], max(spans[-1][1], right))
            else:
                spans.append((left, right))
        highlights = list(dict.fromkeys(text[left:right] for left, right in spans))
        return snippet, [highlight for highlight in highlights if highlight in snippet]


@dataclass(frozen=True)
class Passage:
    source: str
    text: str
    counts: dict
    phrase: bool


@dataclass(frozen=True)
class Hit:
    article_id: str
    snippet: str
    highlights: list[str]
    match_source: str
    score: float


def record_match(matches, query, source, text):
    if text:
        counts, phrase = query.matches(text)
        if counts or phrase:
            matches.append(Passage(source, text, counts, phrase))


def lexical_rank(passages, document_count):
    frequencies = Counter(
        term for matches in passages.values()
        for term in {word for match in matches for word in match.counts}
    )
    weights = {
        term: math.log1p((document_count - count + 0.5) / (count + 0.5))
        for term, count in frequencies.items()
    }
    results = {}
    for article_id, matches in passages.items():
        best_by_source = {}
        best_score = 0.0
        best_match = matches[0]
        for match in matches:
            strength = FIELD_WEIGHTS[match.source] * (
                sum(weights[word] * count / (count + 1.2) for word, count in match.counts.items())
                + 2.0 * match.phrase
            )
            best_by_source[match.source] = max(best_by_source.get(match.source, 0.0), strength)
            if strength > best_score:
                best_match, best_score = match, strength
        results[article_id] = (sum(best_by_source.values()), best_match)
    return results


def semantic_rank(db, query, chunks):
    config = settings()
    if not config.embedding_base_url.strip() or not chunks:
        return False, {}
    vectors = chunk_vectors.get(db, config, {chunk.id: chunk.updated_at for chunk in chunks})
    if not vectors:
        return False, {}
    try:
        query_vector = query_vectors.get(config, query)
    except EmbeddingError as exc:
        log.warning("search_query_embedding_failed reason=%s", exc)
        return False, {}
    strongest = {}
    counts = Counter()
    for chunk in chunks:
        vector = vectors.get(chunk.id)
        if vector is None:
            continue
        similarity = math.sumprod(vector, query_vector)
        if similarity < MIN_SIMILARITY:
            continue
        counts[chunk.article_id] += 1
        if chunk.article_id not in strongest or similarity > strongest[chunk.article_id][0]:
            strongest[chunk.article_id] = (similarity, chunk)
    return True, {
        article_id: (score + 0.01 * min(3, counts[article_id] - 1), chunk)
        for article_id, (score, chunk) in strongest.items()
    }


def fuse_ranks(lexical, semantic, latest):
    scores = Counter()
    for results in (lexical, semantic):
        ordered = sorted(results, key=lambda article_id: (-results[article_id][0], latest[article_id]))
        for rank, article_id in enumerate(ordered, start=1):
            scores[article_id] += 1 / (RRF_K + rank)
    return scores


def rank_articles(db, candidates, query, *, limit, offset=0, sort="relevance"):
    lexical_query = LexicalQuery(query)
    rows = db.execute(candidates.with_only_columns(
        Article.id, Article.published_at, Article.search_chunks_current, Article.title,
        Article.title_zh, Article.summary, Article.summary_zh, Article.ai_summary_html,
        case((Article.search_chunks_current.is_(False), Article.content_text)).label("body"),
        maintain_column_froms=True,
    ))
    latest = {}
    passages = {}
    current = []
    for row in rows:
        latest[row.id] = (-(row.published_at.timestamp()) if row.published_at else math.inf, row.id)
        matches = []
        for text in (row.title_zh, row.title):
            record_match(matches, lexical_query, "title", plain(text))
        for text in (row.summary_zh, row.summary, row.ai_summary_html):
            record_match(matches, lexical_query, "summary", plain(text))
        if row.search_chunks_current:
            current.append(row.id)
        else:
            record_match(matches, lexical_query, "body", plain(row.body))
        if matches:
            passages[row.id] = matches

    chunk = ArticleSearchChunk
    chunks = []
    if current:
        chunks = list(db.execute(select(
            chunk.id, chunk.article_id, chunk.kind, chunk.content, chunk.updated_at,
        ).join(Article, Article.id == chunk.article_id).where(
            chunk.article_id == any_(current),
            Article.stage == "published",
            Article.search_chunks_current.is_(True),
        ).order_by(chunk.chunk_index, chunk.id)))
        for row in chunks:
            if row.kind == "body":
                matches = passages.get(row.article_id, [])
                record_match(matches, lexical_query, "body", compact(row.content))
                if matches:
                    passages[row.article_id] = matches

    lexical = lexical_rank(passages, len(latest))
    hybrid, semantic = semantic_rank(db, query, chunks)
    scores = fuse_ranks(lexical, semantic, latest) if hybrid else {
        article_id: score for article_id, (score, _) in lexical.items()
    }
    ordered = sorted(scores, key=lambda ident: latest[ident] if sort == "latest" else (
        -scores[ident], *latest[ident],
    ))
    hits = []
    for ident in ordered[offset:offset + limit]:
        if ident in lexical:
            match = lexical[ident][1]
            source, content = match.source, match.text
        else:
            match = semantic[ident][1]
            source, content = match.kind, compact(match.content)
        snippet, highlights = lexical_query.snippet(content)
        hits.append(Hit(ident, snippet, highlights, source, scores[ident]))
    return ("hybrid" if hybrid else "lexical"), len(ordered), hits
