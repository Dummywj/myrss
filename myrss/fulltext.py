"""Scheduled article extraction over the collector's bounded public HTTP transport."""

import re
import secrets
import threading
import time
from urllib.parse import urlsplit, urlunsplit
from urllib.robotparser import RobotFileParser

from lxml import html as lxml_html
from readability import Document
from readability.readability import Unparseable
from sqlalchemy import and_, func, or_
from trafilatura import extract
from trafilatura.utils import load_html

from myrss.aggregator import article_url, footer, hn_item, self_post_body, stub
from myrss.collector import FetchError, fetch, plain
from myrss.display import first_image, keep_attribute, sanitize_html
from myrss.models import COLUMN_LESSON_CONTENT_TYPE

USER_AGENT = "myrss"
MIN_DELAY = 2.0
MAX_WAIT = 30.0
LEGACY_SUMMARY_LIMIT = 2000


def summary_candidate(entry):
    """Include old feed summaries whose display columns were never backfilled."""
    if entry.get("content_type") == COLUMN_LESSON_CONTENT_TYPE:
        return False
    if entry.get("media_kind") not in (None, "text"):
        return False
    if entry.get("content_source") == "feed" and stub(entry.get("content_html")):
        return True
    if entry.get("content_extent") == "summary":
        return True
    body = entry.get("content_text") or ""
    summary = entry.get("summary") or ""
    return (
        entry.get("content_extent") is None
        and entry.get("content_source") == "feed"
        and bool(body and summary)
        # The previous collector clipped summary at 2,000 characters and
        # sanitization can change text without changing its length.
        and (len(body) <= len(summary) or len(summary) == LEGACY_SUMMARY_LIMIT)
    )


def summary_candidate_filter(article):
    """SQL prefilter; link-density candidates are checked in Python before LIMIT."""
    return and_(
        article.content_type.is_distinct_from(COLUMN_LESSON_CONTENT_TYPE),
        or_(article.media_kind == "text", article.media_kind.is_(None)),
        or_(
            article.content_extent == "summary",
            and_(article.content_source == "feed",
                 or_(article.content_html.ilike("%<a %"),
                     article.content_html.ilike("%Article URL:%"),
                     article.content_html.ilike("%Comments URL:%"))),
            and_(
                article.content_extent.is_(None),
                article.content_source == "feed",
                article.content_text.is_not(None),
                article.content_text != "",
                article.summary.is_not(None),
                article.summary != "",
                or_(
                    func.length(article.content_text) <= func.length(article.summary),
                    func.length(article.summary) == LEGACY_SUMMARY_LIMIT,
                ),
            ),
        ),
    )


def complete_body(content, document):
    """Prefer a plausible single semantic article without readability's pruning."""
    try:
        fallback = document.summary(html_partial=True, keep_all_images=True)
    except Unparseable as exc:
        if not isinstance(exc.__context__, LookupError):
            raise
        # Malformed charset declarations can accidentally contain data-URI text.
        # Retry only this decoder failure, leaving ordinary extraction failures visible.
        content = content.decode("utf-8", errors="replace")
        fallback = Document(content).summary(html_partial=True, keep_all_images=True)
    root = lxml_html.fromstring(content)
    articles = root.xpath("//article")
    if len(articles) != 1:
        return fallback
    article = articles[0]
    for node in article.xpath(
        ".//script | .//style | .//nav | .//form | .//footer | .//button | .//noscript"
    ):
        node.drop_tree()
    text = plain(lxml_html.tostring(article, encoding="unicode"))
    reference = plain(fallback)
    linked = sum(len(n.text_content()) for n in article.xpath(".//a"))
    words, expected = set(text.split()), set(reference.split())
    if (
        len(article.xpath(".//p")) >= 3
        and len(text) >= max(200, len(reference) * 0.85)
        and linked < len(text) * 0.4
        and len(words & expected) >= len(expected) * 0.75
    ):
        return lxml_html.tostring(article, encoding="unicode")
    return fallback


def _restore_recalled_lists(body, prefix, items):
    marker = re.compile(prefix + r"([0-9]+)_")
    result = lxml_html.fromstring(body)
    for item in result.iter("li"):
        match = marker.match((item.text or "").lstrip())
        if not match or item.getparent().tag not in {"ul", "ol"}:
            continue
        original = items[int(match[1])]
        parent = original.getparent()
        item.getparent().tag = parent.tag
        if keep_attribute(parent.tag, "start", parent.get("start")):
            item.getparent().set("start", parent.get("start"))
        if keep_attribute("li", "value", original.get("value")):
            item.set("value", original.get("value"))
    # Also remove markers if extraction flattened an item into ordinary prose.
    return marker.sub("", lxml_html.tostring(result, encoding="unicode"))


def recall_body(content, url):
    """Recover sparse prose, restricting recall to main when explicitly supplied."""
    root = load_html(content)
    if root is None:
        return ""
    main = root.xpath("//main")
    if len(main) == 1:
        root = main[0]

    # Trafilatura turns ol into ul, strips attributes and may deduplicate identical
    # items. Carry identity through extraction without inferring numbers from text.
    items = root.xpath(".//ol/li | .//ul/li[@value]")
    if items:
        prefix = f"rss{secrets.token_hex(6)}_"
        for index, item in enumerate(items):
            item.text = f"{prefix}{index}_" + (item.text or "")
    if items or len(main) == 1:
        content = lxml_html.tostring(root, encoding="unicode")
    body = extract(
        content, url=url, favor_recall=True, output_format="html",
        include_links=True, include_images=True, include_comments=False,
    ) or ""
    if body and items:
        return _restore_recalled_lists(body, prefix, items)
    return body


class ArticleExtractor:
    """Process-wide host reservations and cached robots rules, shared by fetch threads."""

    def __init__(self, fetcher=None, clock=time.monotonic, sleeper=time.sleep):
        self.fetcher = fetcher or fetch
        self.clock, self.sleeper = clock, sleeper
        self.lock = threading.RLock()
        self.next_request = {}
        self.last_request = {}
        self.robots = {}
        self.robots_locks = {}

    def pace(self, url, delay=MIN_DELAY):
        host = urlsplit(url).hostname
        with self.lock:
            current = self.clock()
            wait = max(
                0,
                self.next_request.get(host, 0) - current,
                self.last_request.get(host, current - delay) + delay - current,
            )
            if wait > MAX_WAIT:
                raise FetchError("host_cooldown", "原文站点正在限流，等待下次采集")
            self.last_request[host] = current + wait
        if wait:
            self.sleeper(wait)

    def request(self, url, callback, accept):
        last_url = url

        def before_request(target):
            nonlocal last_url
            last_url = target
            callback(target)

        try:
            return self.fetcher(url, public_only=True, before_request=before_request, accept=accept)
        except FetchError as exc:
            if exc.http_status in {429, 503}:
                with self.lock:
                    host = urlsplit(last_url).hostname
                    self.next_request[host] = max(
                        self.next_request.get(host, 0), self.clock() + max(60, exc.retry_after)
                    )
            raise

    def policy(self, url):
        parts = urlsplit(url)
        origin = urlunsplit((parts.scheme, parts.netloc, "", "", ""))
        # Serialize only this origin; unrelated hosts must keep making progress.
        with self.lock:
            origin_lock = self.robots_locks.setdefault(origin, threading.Lock())
        with origin_lock:
            cached = self.robots.get(origin)
            if cached and cached[0] > self.clock():
                policy = cached[1]
                if isinstance(policy, FetchError):
                    raise policy
                return policy
            policy = RobotFileParser()
            try:
                response = self.request(origin + "/robots.txt", self.pace, "text/plain")
                policy.parse(response["content"].decode("utf-8", errors="replace").splitlines())
            except FetchError as exc:
                if exc.http_status is not None and 400 <= exc.http_status < 500:
                    policy.parse([])
                else:
                    error = FetchError("robots_unavailable", "无法确认原文站点 robots 规则")
                    self.robots[origin] = (self.clock() + 300, error)
                    raise error from exc
            self.robots[origin] = (self.clock() + 3600, policy)
            return policy

    def allowed_request(self, url):
        policy = self.policy(url)
        if not policy.can_fetch(USER_AGENT, url):
            raise FetchError("robots_denied", "原文站点 robots 规则禁止采集")
        delay = max(MIN_DELAY, policy.crawl_delay(USER_AGENT) or 0)
        rate = policy.request_rate(USER_AGENT)
        if rate:
            delay = max(delay, rate.seconds / rate.requests)
        if delay > MAX_WAIT:
            raise FetchError("robots_delay", "原文站点要求较长采集间隔，跳过本次采集")
        self.pace(url, delay)

    def enrich(self, entry):
        if not summary_candidate(entry):
            return entry
        is_stub = stub(entry.get("content_html"))
        if entry.get("content_extent") != "summary":
            entry = {**entry, "content_extent": "summary"}
        try:
            target = article_url(entry)
            if not target:
                raise FetchError("missing_article_url", "摘要条目没有原文地址")
            existing_body = self_post_body(entry)
            if existing_body:
                html = sanitize_html(existing_body, target)
                text = plain(html)
                return {
                    **entry, "content_html": html + footer(entry), "content_text": text,
                    "summary": text[:2000], "content_source": "feed", "content_extent": "full",
                    "cover_image_url": first_image(html), "fulltext_error": None,
                }
            response = self.request(
                target, self.allowed_request, "text/html,application/xhtml+xml"
            )
            if response.get("content_type") not in {"text/html", "application/xhtml+xml"}:
                raise FetchError("invalid_article_type", "原文响应不是 HTML")
            try:
                if hn_item(target):
                    root = lxml_html.fromstring(response["content"])
                    nodes = root.xpath('//*[contains(concat(" ", normalize-space(@class), " "), " toptext ")]')
                    if not nodes:
                        raise FetchError("hn_item_empty", "HN 自述条目没有正文")
                    body = lxml_html.tostring(nodes[0], encoding="unicode")
                else:
                    document = Document(response["content"], url=response["url"])
                    body = complete_body(response["content"], document)
                    if len(plain(body)) < 80:
                        recovered = recall_body(response["content"], response["url"])
                        if len(plain(recovered)) >= 80:
                            body = recovered
                html = sanitize_html(body, response["url"])
                text = plain(html)
                if not hn_item(target):
                    # A body under 70% of the recall extraction is probably truncated.
                    try:
                        alt = sanitize_html(recall_body(response["content"], response["url"]),
                                            response["url"])
                    except Exception:
                        alt = None
                    if alt and len(plain(alt)) > 0 and len(text) < 0.7 * len(plain(alt)):
                        html, text = alt, plain(alt)
            except FetchError:
                raise
            except Exception:
                raise FetchError("extraction_failed", "无法提取原文正文") from None
            feed_text = entry.get("content_text") or ""
            if (text and not is_stub and not hn_item(target)
                    and len(feed_text) > LEGACY_SUMMARY_LIMIT and len(text) <= len(feed_text)):
                # The feed already carries a substantial body the page does not beat.
                return {**entry, "content_extent": "full", "fulltext_error": None}
            if not text or (not hn_item(target) and (len(text) < 80 or (
                not is_stub and len(text) <= len(entry.get("content_text") or "")
            ))):
                raise FetchError("extraction_incomplete", "未提取到比摘要更完整的正文")
            return {
                **entry,
                "content_html": html + (footer(entry) if is_stub else ""),
                "summary": text[:2000] if is_stub else entry.get("summary", ""),
                "content_text": text,
                "content_source": "web",
                "cover_image_url": first_image(html),
                "content_extent": "full",
                "fulltext_error": None,
            }
        except FetchError as exc:
            return {**entry, "fulltext_error": exc.json()}


extractor = ArticleExtractor()
