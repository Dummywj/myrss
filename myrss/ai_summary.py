"""Article summaries generated during processing or on explicit request."""
import re
import time

import bleach
from lxml import html
from sqlalchemy.orm import Session

from myrss import translation
from myrss.config import settings
from myrss.db import engine
from myrss.models import COLUMN_LESSON_CONTENT_TYPE, Article
from myrss.translation import BudgetExceeded, budgeted_request, request_batch_haiku
from myrss.zh_spacing import space_zh_html


def validate_summary(value, source):
    if not isinstance(value, dict) or set(value) != {"summary_html"}:
        raise ValueError("invalid summary envelope")
    content = value["summary_html"]
    if not isinstance(content, str) or not 10 <= len(content) <= min(6000, max(300, len(source))):
        raise ValueError("invalid summary length")
    root = html.fragment_fromstring(content, create_parent="div")
    text = root.text_content()
    if (not re.search(r"[\u3400-\u9fff]", text) or re.search(
        r"I (?:cannot|can't|am unable)|I'm sorry|I apologize|"
        r"(?:抱歉|对不起|无法|不能).{0,30}(?:总结|摘要|提供|协助|帮助)|"
        r"(?:版权|政策).{0,20}(?:限制|原因|无法)", text, re.I)
            or any(node.tag not in {"p", "ul", "li", "strong"} or node.attrib
                   for node in root.iterdescendants())):
        raise ValueError("invalid summary HTML")
    return space_zh_html(bleach.clean(content, tags={"p", "ul", "li", "strong"}, attributes={}, strip=True))


def ensure_ai_summary(ident, force=False):
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if article is None or article.content_type == COLUMN_LESSON_CONTENT_TYPE or not article.content_html_zh:
            return "unavailable"
        if article.ai_summary_html and not force:
            return "done"
        title = article.title
        source = article.content_text or html.fragment_fromstring(
            article.content_html or "", create_parent="div").text_content()
        original = article.content_html
    batch = [{"index": 0, "source_text": source[:80000], "article_title": title, "_ai_summary": True}]
    sender, key = request_batch_haiku, "claude-cli"
    if settings().translation_backend == "openai":
        sender, key = translation.request_batch_openai, translation.credentials()
        if not key:
            return "failed"
    for attempt in range(3):
        try:
            result = validate_summary(budgeted_request(batch, key, sender=sender), source)
            break
        except BudgetExceeded:
            return "pending"
        except Exception:
            if attempt == 2:
                return "failed"
            time.sleep(attempt + 1)
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if article.content_html != original or article.title != title:
            return "stale"
        article.ai_summary_html = result
        db.commit()
    return "done"
