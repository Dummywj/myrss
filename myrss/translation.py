"""Bounded, cached translation; never invoked by reads or manual refresh."""

import contextvars
import hashlib
import json
import logging
import math
import os
import random
import re
import subprocess
import threading
import time
import uuid
from datetime import UTC, datetime
from html import escape
from pathlib import Path
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen

from langdetect import DetectorFactory, LangDetectException, detect_langs
from lxml import html
from sqlalchemy import or_, select, text
from sqlalchemy.orm import Session

from myrss.config import settings
from myrss.db import engine
from myrss.models import (
    COLUMN_LESSON_CONTENT_TYPE,
    Article,
    Feed,
    FeedTask,
    Job,
    JobItem,
    TranslationBudget,
    TranslationRun,
)
from myrss.schedule import latest_slot
from myrss.translation_checks import (
    SLOT as SLOT,
)
from myrss.translation_checks import (
    absorb_outside as absorb_outside,
)
from myrss.translation_checks import (
    blocking,
    blocks_report,
    run_block_checks,
    run_checks,
)
from myrss.translation_dom import MARKER, prepare, render, validate_markers
from myrss.translation_dom import fingerprint as dom_fingerprint
from myrss.translation_prompts import (
    AI_SUMMARY_PROMPT as AI_SUMMARY_PROMPT,
)
from myrss.translation_prompts import (
    AI_SUMMARY_TOOL_SCHEMA,
    BATCH_TRANSLATE_BRIEF_TEMPLATE,
    BATCH_TRANSLATE_SYSTEM_PROMPT,
    BATCH_TRANSLATE_TOOL_SCHEMA,
    BATCH_TRANSLATE_USER_TEMPLATE,
    GITHUB_DIGEST_TOOL_SCHEMA,
    PLAIN_BLOCK_SYSTEM_PROMPT,
    PLAIN_BLOCK_TOOL_SCHEMA,
    PLAIN_BLOCK_USER_TEMPLATE,
    PREPASS_SYSTEM_PROMPT,
    PREPASS_TOOL_SCHEMA,
    PREPASS_USER_TEMPLATE,
    REFLECT_SYSTEM_PROMPT,
    REFLECT_TOOL_SCHEMA,
    REFLECT_USER_TEMPLATE,
    SUMMARY_TOOL_SCHEMA,
    TITLE_TOOL_SCHEMA,
)
from myrss.translation_prompts import (
    GITHUB_DIGEST_PROMPT as GITHUB_DIGEST_PROMPT,
)
from myrss.translation_prompts import (
    HAIKU_PREAMBLE as HAIKU_PREAMBLE,
)
from myrss.translation_prompts import (
    PROPER_NOUNS_PROMPT as PROPER_NOUNS_PROMPT,
)
from myrss.translation_prompts import (
    SUMMARY_PROMPT as SUMMARY_PROMPT,
)
from myrss.translation_prompts import (
    SYSTEM_PROMPT as SYSTEM_PROMPT,
)
from myrss.translation_prompts import (
    TITLE_PROMPT as TITLE_PROMPT,
)
from myrss.zh_spacing import space_zh_html, space_zh_marked, space_zh_text, space_zh_translation

DetectorFactory.seed = 0
TAGS = {"p", "li", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "figcaption"}
CJK = re.compile(r"[\u3400-\u9fff\u3040-\u30ff\uac00-\ud7af]")
LOCK = 726202614
log = logging.getLogger(__name__)

def split_blocks(content):
    root = html.fragment_fromstring(content or "<div></div>", create_parent="div")
    # Feeds often supply bare text/inline HTML rather than explicit paragraphs.
    inline = {"a", "em", "strong", "b", "i", "span", "br", "img", "small"}
    for container in list(root.iter()):
        if container.tag not in {"div", "article", "section"}:
            continue
        if any(a.tag in TAGS | {"pre", "code"} for a in container.iterancestors()):
            continue
        if ((container.text or "").strip() or len(container)) and all(c.tag in inline for c in container):
            paragraph = html.Element("p")
            paragraph.text, container.text = container.text, None
            for child in list(container):
                paragraph.append(child)
            container.append(paragraph)
    for element in root.xpath('//*[@data-block-index]'):
        element.attrib.pop("data-block-index", None)
    blocks = []
    for element in root.iterdescendants():
        if element.tag not in TAGS or any(
            ancestor.tag in TAGS | {"pre", "code"} for ancestor in element.iterancestors()
        ):
            continue
        copy = html.fromstring(html.tostring(element, encoding="unicode"))
        for excluded in copy.xpath('.//pre | .//code | .//script | .//style'):
            excluded.drop_tree()
        source = " ".join(" ".join(copy.itertext()).split())
        if not source:
            continue
        index = len(blocks)
        element.set("data-block-index", str(index))
        blocks.append({"index": index, "source_text": source, "translated_text": None})
    annotated = escape(root.text or "") + "".join(
        html.tostring(child, encoding="unicode") for child in root
    )
    fingerprint = hashlib.sha256(
        json.dumps([b["source_text"] for b in blocks], ensure_ascii=False).encode()
    ).hexdigest()
    return annotated, blocks, fingerprint


_detect_lock = threading.Lock()


def english(blocks):
    content = " ".join(b["source_text"] for b in blocks)
    letters = sum(c.isalpha() for c in content)
    if letters < 20 or len(CJK.findall(content)) / letters >= 0.2:
        return False
    try:
        # langdetect loads its profiles lazily and is not safe for concurrent first use;
        # a swallowed init error here would silently skip an article's translation.
        with _detect_lock:
            languages = detect_langs(content[:20000])
        return languages[0].lang == "en" and languages[0].prob >= 0.8
    except LangDetectException:
        return False


def english_title(title):
    """Titles need a lower minimum length than article prose for language detection."""
    if not title or CJK.search(title) or len(re.findall(r"[A-Za-z]", title)) < 3:
        return False
    # Short headlines lack enough context for langdetect ("New AI models" can score
    # Dutch). Clear English function words/verbs provide a conservative fallback.
    if re.search(r"\b(?:the|this|that|these|those|my|your|our|how|why|what|which|"
                 r"new|introducing|announcing|building|using|understanding)\b", title, re.I):
        return True
    try:
        with _detect_lock:
            languages = detect_langs(title)
        return languages[0].lang == "en" and languages[0].prob >= 0.5
    except LangDetectException:
        return False


def validate_titles(value, batch):
    if not isinstance(value, dict) or set(value) != {"titles"}:
        raise ValueError("invalid title envelope")
    rows = value["titles"]
    if not isinstance(rows, list) or len(rows) != len(batch):
        raise ValueError("missing titles")
    sources = {b["index"]: b["source_text"] for b in batch}
    result = {}
    refusal = re.compile(
        r"I (?:cannot|can't|am unable)|I'm sorry|I apologize|"
        r"(?:抱歉|对不起|无法|不能).{0,30}(?:翻译|提供|协助|帮助)|"
        r"(?:版权|政策).{0,20}(?:限制|原因|无法)", re.I)
    for row in rows:
        # Models sometimes echo the request key ("title") for the translation; accept it.
        if isinstance(row, dict) and set(row) == {"index", "title"}:
            row = {"index": row["index"], "title_zh": row["title"]}
        if not isinstance(row, dict) or set(row) != {"index", "title_zh"}:
            raise ValueError("invalid title row")
        index, translated = row["index"], row["title_zh"]
        if (type(index) is not int or index not in sources or index in result
                or not isinstance(translated, str) or not translated.strip()
                or not re.search(r"[\u3400-\u9fff]", translated)
                or len(translated) > 3 * len(sources[index])
                or re.search(r"<[^>]+>|[\r\n]", translated) or refusal.search(translated)):
            raise ValueError("invalid title translation")
        translated = space_zh_text(translated.strip())
        if len(translated) > 3 * len(sources[index]):
            raise ValueError("title too long")
        result[index] = translated
    return result


def translate_titles(titles, key, sender=None):
    """Translate at most 40 titles atomically; rejected responses never reach storage."""
    if not titles:
        return {}
    if len(titles) > 40:
        raise ValueError("title batch exceeds 40")
    batch = [{"index": i, "source_text": title, "_title_batch": True}
             for i, title in enumerate(titles)]
    sender = sender or limited_request
    for attempt in range(3):
        try:
            return validate_titles(sender(batch, key), batch)
        except BudgetExceeded:
            raise
        except Exception:
            if attempt < 2:
                time.sleep(attempt + 1)
    raise ValueError("title translation failed")


def ensure_title(ident, key, sender=None):
    with Session(engine()) as db:
        article = db.get(Article, ident)
        title = article.title
        if article.content_type == COLUMN_LESSON_CONTENT_TYPE or not english_title(title) or article.title_zh:
            return "done"
    try:
        translated = translate_titles([title], key, sender)[0]
    except BudgetExceeded:
        return "pending"
    except ValueError:
        return "failed"
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if article.title != title:
            return "stale"
        article.title_zh = translated
        db.commit()
    return "done"


def summary_source(article):
    """Plain list-summary excerpt, bounded at a sentence or word near 400 characters."""
    from myrss.articles import list_summary

    root = html.fragment_fromstring(list_summary(article) or "<div></div>", create_parent="div")
    for node in root.xpath('.//script | .//style'):
        node.drop_tree()
    source = " ".join(" ".join(root.itertext()).split())
    if len(source) <= 400:
        return source
    excerpt = source[:400]
    sentences = list(re.finditer(r"[.!?。！？](?:\s|$)", excerpt))
    if sentences and sentences[-1].end() >= 200:
        return excerpt[:sentences[-1].end()].strip()
    return excerpt.rsplit(" ", 1)[0] if " " in excerpt else excerpt


def needs_summary(article):
    """Use article prose (falling back to summary), never its headline, for language."""
    if getattr(article, "content_type", None) == COLUMN_LESSON_CONTENT_TYPE:
        return False
    source = summary_source(article)
    if not source:
        return False
    _, blocks, _ = prepare(article.content_html)
    body = article.content_text or source
    return english(blocks) if blocks else english([{"source_text": body}])


def validate_summaries(value, batch):
    if not isinstance(value, dict) or set(value) != {"summaries"}:
        raise ValueError("invalid summary envelope")
    rows = value["summaries"]
    if not isinstance(rows, list) or len(rows) != len(batch):
        raise ValueError("missing summaries")
    sources = {b["index"]: b["source_text"] for b in batch}
    result = {}
    refusal = re.compile(
        r"I (?:cannot|can't|am unable)|I'm sorry|I apologize|"
        r"(?:抱歉|对不起|无法|不能).{0,30}(?:翻译|提供|协助|帮助)|"
        r"(?:版权|政策).{0,20}(?:限制|原因|无法)", re.I)
    for row in rows:
        # Models sometimes echo the request key ("summary") for the translation; accept it.
        if isinstance(row, dict) and set(row) == {"index", "summary"}:
            row = {"index": row["index"], "summary_zh": row["summary"]}
        if not isinstance(row, dict) or set(row) != {"index", "summary_zh"}:
            raise ValueError("invalid summary row")
        index, translated = row["index"], row["summary_zh"]
        if (type(index) is not int or index not in sources or index in result
                or not isinstance(translated, str) or not translated.strip()
                or not re.search(r"[\u3400-\u9fff]", translated)
                or len(translated) > 3 * len(sources[index])
                or re.search(r"<[^>]+>|[\r\n]", translated) or refusal.search(translated)):
            raise ValueError("invalid summary translation")
        translated = space_zh_text(translated.strip())
        if len(translated) > 3 * len(sources[index]):
            raise ValueError("summary too long")
        result[index] = translated
    return result


def translate_summaries(summaries, key, sender=None):
    """Translate at most 20 summaries atomically; rejected responses never reach storage."""
    if not summaries:
        return {}
    if len(summaries) > 20:
        raise ValueError("summary batch exceeds 20")
    batch = [{"index": i, "source_text": summary, "_summary_batch": True}
             for i, summary in enumerate(summaries)]
    sender = sender or limited_request
    for attempt in range(3):
        try:
            return validate_summaries(sender(batch, key), batch)
        except BudgetExceeded:
            raise
        except Exception:
            if attempt < 2:
                time.sleep(attempt + 1)
    raise ValueError("summary translation failed")


def ensure_summary(ident, key, sender=None):
    with Session(engine()) as db:
        article = db.get(Article, ident)
        summary = summary_source(article)
        if not needs_summary(article) or article.summary_zh:
            return "done"
    try:
        translated = translate_summaries([summary], key, sender)[0]
    except BudgetExceeded:
        return "pending"
    except ValueError:
        return "failed"
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if summary_source(article) != summary or not needs_summary(article):
            return "stale"
        article.summary_zh = translated
        db.commit()
    return "done"


def anthropic_credentials():
    """Resolve the token and URL independently, filling missing values from Claude settings."""
    config = settings()
    key = config.anthropic_api_key.get_secret_value() if config.anthropic_api_key else None
    key = key or os.getenv("ANTHROPIC_API_KEY") or os.getenv("ANTHROPIC_AUTH_TOKEN")
    base_url = config.anthropic_base_url or os.getenv("ANTHROPIC_BASE_URL")
    for filename in (
        config.claude_settings, config.chat_claude_settings,
        "/etc/claude-code/managed-settings.json", "~/.claude/settings.json",
    ):
        if key and base_url:
            break
        if not filename:
            continue
        try:
            value = json.loads(Path(filename).expanduser().read_text(encoding="utf-8"))
        except (OSError, ValueError, RuntimeError):
            continue
        env = value.get("env") if isinstance(value, dict) else None
        if not isinstance(env, dict):
            continue
        if not key:
            key = next(
                (env[name] for name in ("ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY")
                 if isinstance(env.get(name), str) and env[name].strip()),
                None,
            )
        found_url = env.get("ANTHROPIC_BASE_URL")
        if not base_url and isinstance(found_url, str) and found_url.strip():
            base_url = found_url
    return key, base_url or "https://api.anthropic.com"


def resolve_anthropic_model():
    config = settings()
    if config.anthropic_model:
        return config.anthropic_model
    return {
        "haiku": "claude-haiku-5-5",
        "sonnet": "claude-sonnet-5-5",
        "opus": "claude-opus-5-5",
    }.get(config.claude_model, config.claude_model)


def credentials():
    """Resolve the selected translation backend's credentials."""
    config = settings()
    if config.translation_backend == "haiku":
        return "claude-cli" if config.haiku_transport == "cli" else anthropic_credentials()[0]
    key = config.deepseek_api_key
    if key:
        return key.get_secret_value()
    if os.getenv("DEEPSEEK_API_KEY"):
        return os.environ["DEEPSEEK_API_KEY"]
    try:
        value = json.loads((Path.home() / ".pi/agent/auth.json").read_text())["deepseek"]
        if value.get("type") == "api_key" and isinstance(value.get("key"), str):
            return value["key"]
    except (OSError, ValueError, KeyError, TypeError):
        pass
    return None


def request_data(batch):
    if batch and batch[0].get("_ai_summary"):
        return {"title": batch[0]["article_title"], "text": batch[0]["source_text"]}
    if batch and batch[0].get("_github_digest"):
        data = {"candidates": json.loads(batch[0]["source_text"])}
        if batch[0].get("_github_digest_retry_error"):
            data["validation_error"] = batch[0]["_github_digest_retry_error"]
        return data
    if batch and batch[0].get("_summary_batch"):
        return {"summaries": [{"index": b["index"], "summary": b["source_text"]} for b in batch]}
    if batch and batch[0].get("_title_batch"):
        return {"titles": [{"index": b["index"], "title": b["source_text"]} for b in batch]}
    if batch and batch[0].get("_plain_block"):
        return {"article_title": batch[0].get("article_title", ""),
                "previous_zh": batch[0].get("previous_zh", ""), "text": batch[0]["source_text"]}
    data = {"blocks": [{"index": b["index"], "source_text": b["source_text"]} for b in batch]}
    if batch and "article_title" in batch[0]:
        data.update(article_title=batch[0]["article_title"],
                    previous_context=batch[0].get("previous_context", ""))
    return data


def request_batch(batch, key, usage_callback=None):
    config = settings()
    payload = {
        "model": config.deepseek_model,
        "temperature": 0,
        "thinking": {"type": "disabled"},
        "max_tokens": 8192,
        "response_format": {"type": "json_object"},
        "messages": [
            {"role": "system", "content": (
                HAIKU_PREAMBLE + SUMMARY_PROMPT if batch and batch[0].get("_summary_batch") else
                HAIKU_PREAMBLE + GITHUB_DIGEST_PROMPT if batch and batch[0].get("_github_digest") else
                HAIKU_PREAMBLE + TITLE_PROMPT
                if batch and batch[0].get("_title_batch") else
                PLAIN_BLOCK_JSON_PROMPT if batch and batch[0].get("_plain_block") else SYSTEM_PROMPT)},
            {"role": "user", "content": json.dumps(request_data(batch), ensure_ascii=False)},
        ],
    }
    request = Request(
        config.deepseek_base_url.rstrip("/") + "/chat/completions",
        data=json.dumps(payload).encode(),
        headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"},
    )
    with urlopen(request, timeout=60) as response:
        value = json.loads(response.read(2_000_000))
    if usage_callback:
        usage_callback(value.get("usage"))
    choice = value["choices"][0]
    if choice.get("finish_reason") != "stop":
        raise ValueError("incomplete response")
    return json.loads(choice["message"]["content"])


PLAIN_BLOCK_JSON_PROMPT = (
    PLAIN_BLOCK_SYSTEM_PROMPT.rsplit("\n\n", 1)[0]
    + '\n\n仅返回 JSON：{"translated_text":"中文译文"}，不含其他字段。')

_ANTHROPIC_TASKS = {
    "_article_brief": (PREPASS_SYSTEM_PROMPT, PREPASS_TOOL_SCHEMA, 4096, "translation_thinking_effort"),
    "_review_patch": (REFLECT_SYSTEM_PROMPT, REFLECT_TOOL_SCHEMA, 8192, "translation_thinking_effort"),
    "_title_batch": (TITLE_PROMPT, TITLE_TOOL_SCHEMA, 4096, None),
    "_summary_batch": (SUMMARY_PROMPT, SUMMARY_TOOL_SCHEMA, 4096, None),
    "_ai_summary": (AI_SUMMARY_PROMPT, AI_SUMMARY_TOOL_SCHEMA, 4096, "translation_thinking_effort"),
    "_github_digest": (
        HAIKU_PREAMBLE + GITHUB_DIGEST_PROMPT, GITHUB_DIGEST_TOOL_SCHEMA, 8192, "translation_thinking_effort",
    ),
    "_plain_block": (
        PLAIN_BLOCK_SYSTEM_PROMPT, PLAIN_BLOCK_TOOL_SCHEMA, 8192, "translation_batch_thinking_effort",
    ),
    "_body": (
        BATCH_TRANSLATE_SYSTEM_PROMPT, BATCH_TRANSLATE_TOOL_SCHEMA, 12000, "translation_batch_thinking_effort",
    ),
}


def _anthropic_user_content(task, batch, first):
    if task == "_article_brief":
        user_text = PREPASS_USER_TEMPLATE.format(
            title=escape(first.get("article_title", ""), quote=False),
            feed_name=escape(first.get("feed_name", ""), quote=False),
            text_excerpt=escape(first["source_text"], quote=False),
        )
    elif task == "_review_patch":
        user_text = REFLECT_USER_TEMPLATE.format(
            source_blocks_json=json.dumps(first["source_blocks"], ensure_ascii=False),
            draft_blocks_json=json.dumps(first["draft_blocks"], ensure_ascii=False),
        )
        if brief := first["article_brief"]:
            return [
                {"type": "text", "text": brief, "cache_control": {"type": "ephemeral"}},
                {"type": "text", "text": user_text},
            ]
    elif task in {"_body", "_plain_block"}:
        previous = first.get("previous_zh", "")
        previous_context_block = f"<previous_zh>\n{escape(previous, quote=False)}\n</previous_zh>\n" if previous else ""
        if task == "_plain_block":
            user_text = PLAIN_BLOCK_USER_TEMPLATE.format(
                previous_context_block=previous_context_block,
                text=json.dumps(first["source_text"], ensure_ascii=False),
            )
        else:
            user_text = BATCH_TRANSLATE_USER_TEMPLATE.format(
                previous_context_block=previous_context_block,
                blocks_json=json.dumps(request_data(batch)["blocks"], ensure_ascii=False),
            )
        if brief := first.get("article_brief"):
            return [
                {"type": "text", "text": brief, "cache_control": {"type": "ephemeral"}},
                {"type": "text", "text": user_text},
            ]
        if context := _article_tags(first.get("article_title", ""), first.get("feed_name", "")):
            user_text = f"{context}\n{user_text}"
    else:
        user_text = json.dumps(request_data(batch), ensure_ascii=False)
    return [{"type": "text", "text": user_text}]


def _anthropic_payload(batch, config):
    first = batch[0] if batch else {}
    task = next((task for task in _ANTHROPIC_TASKS if first.get(task)), "_body")
    prompt, schema, max_tokens, effort_setting = _ANTHROPIC_TASKS[task]
    payload = {
        "model": resolve_anthropic_model(),
        "max_tokens": max_tokens,
        "system": [{"type": "text", "text": prompt, "cache_control": {"type": "ephemeral"}}],
        "messages": [{"role": "user", "content": _anthropic_user_content(task, batch, first)}],
        "tools": [schema],
        "tool_choice": {"type": "tool", "name": schema["name"]},
    }
    effort = getattr(config, effort_setting) if effort_setting else "none"
    if effort != "none":
        payload.update(thinking={"type": "adaptive"}, output_config={"effort": effort})
    return payload


def request_batch_haiku(batch, key, usage_callback=None):
    """Send a structured Anthropic request or dispatch to the legacy CLI."""
    config = settings()
    if config.haiku_transport == "cli":
        return _request_batch_haiku_cli(batch, key, usage_callback)
    found_key, base_url = anthropic_credentials()
    if key in (None, "", "claude-cli"):
        key = found_key
    if not key:
        raise ValueError("Anthropic credentials are unavailable")
    payload = _anthropic_payload(batch, config)
    request = Request(
        base_url.rstrip("/") + "/v1/messages",
        data=json.dumps(payload, ensure_ascii=False).encode(),
        headers={
            "anthropic-version": "2023-06-01",
            "content-type": "application/json",
            "user-agent": "myrss/0.1",
        },
    )
    request.add_unredirected_header("X-api-key", key)
    with urlopen(request, timeout=120) as response:
        value = json.loads(response.read(2_000_000))
    if not isinstance(value, dict):
        raise ValueError("incomplete response")
    if usage_callback and isinstance(value.get("usage"), dict):
        usage_callback({**value["usage"], "provider": "anthropic"})
    content = value.get("content")
    if value.get("stop_reason") != "max_tokens" and isinstance(content, list):
        for block in content:
            if (isinstance(block, dict) and block.get("type") == "tool_use"
                    and block.get("name") == payload["tool_choice"]["name"]):
                if isinstance(block.get("input"), dict):
                    return block["input"]
                break
    raise ValueError("incomplete response")


def _request_batch_haiku_cli(batch, key, usage_callback=None):
    config = settings()
    process = subprocess.run(
        [config.claude_executable, "-p", "--model", config.claude_model, "--tools", "",
         "--no-session-persistence", "--output-format", "json",
         "--system-prompt", (
             AI_SUMMARY_PROMPT if batch and batch[0].get("_ai_summary") else
             HAIKU_PREAMBLE + GITHUB_DIGEST_PROMPT if batch and batch[0].get("_github_digest") else
             SUMMARY_PROMPT if batch and batch[0].get("_summary_batch") else
             TITLE_PROMPT if batch and batch[0].get("_title_batch") else
             HAIKU_PREAMBLE + PLAIN_BLOCK_JSON_PROMPT if batch and batch[0].get("_plain_block") else
             HAIKU_PREAMBLE + SYSTEM_PROMPT)],
        input=json.dumps(request_data(batch), ensure_ascii=False),
        capture_output=True, text=True, timeout=300, check=False,
    )
    if process.returncode:
        raise ValueError("claude failed")
    value = json.loads(process.stdout)
    if usage_callback:
        usage_callback({"cost_usd": value.get("total_cost_usd")})
    if value.get("is_error") or value.get("stop_reason") not in {"end_turn", None}:
        raise ValueError("incomplete response")
    text_ = re.sub(r"^```(?:json)?\s*|\s*```$", "", value["result"].strip())
    return json.loads(text_)


def validate(value, batch, warnings=None):
    """Raise ValueError on envelope problems or blocking issues; warning-level issues are
    appended to ``warnings`` (when given) and never reject the translation."""
    if not isinstance(value, dict) or set(value) != {"blocks"}:
        raise ValueError("invalid envelope")
    rows = value["blocks"]
    if not isinstance(rows, list) or len(rows) != len(batch):
        raise ValueError("missing blocks")
    sources = {b["index"]: b for b in batch}
    result = {}
    for row in rows:
        # Extra keys (the model sometimes echoes source_text) are harmless; missing ones are not.
        if not isinstance(row, dict) or not {"index", "translated_text"} <= set(row):
            raise ValueError("invalid block")
        index, translated = row["index"], row["translated_text"]
        if isinstance(translated, str):
            translated = absorb_outside(translated)
        if type(index) is not int or index in result:
            raise ValueError("invalid translation")
        issues = run_block_checks(sources.get(index, {"index": index}), translated)
        if failed := blocking(issues):
            raise ValueError(failed[0].detail)
        if warnings is not None:
            warnings.extend(issues)
        result[index] = space_zh_marked(translated.strip())
    if set(result) != {b["index"] for b in batch}:
        raise ValueError("indices mismatch")
    return result


def translate_blocks(blocks, key, sender=None):
    sender = sender or request_batch
    # Chunk long paragraphs, then reassemble them under the original public index.
    remaining = settings().translation_max_chars
    selected, parts = [], {}
    next_index = len(blocks)
    for block in blocks[:200]:
        size = len(block["source_text"])
        if block["translated_text"] is None and size <= remaining:
            parts[block["index"]] = []
            for offset in range(0, size, 4000):
                index = block["index"] if offset == 0 else next_index
                if offset:
                    next_index += 1
                parts[block["index"]].append(index)
                selected.append({"index": index, "source_text": block["source_text"][offset:offset + 4000]})
            remaining -= size
    batches, batch, size = [], [], 0
    for block in selected:
        length = len(block["source_text"])
        if batch and (size + length > 4000 or len(batch) >= 40):
            batches.append(batch)
            batch, size = [], 0
        batch.append(block)
        size += length
    if batch:
        batches.append(batch)
    result = [dict(b) for b in blocks]
    completed = {}
    for batch in batches:
        for attempt in range(3):
            try:
                values = validate(sender(batch, key), batch)
                completed.update(values)
                break
            except Exception:
                # Provider bodies and exception strings may contain credentials or article data.
                if attempt < 2:
                    time.sleep(attempt + 1)
    for index, indices in parts.items():
        if all(part in completed for part in indices):
            result[index]["translated_text"] = space_zh_text("\n".join(completed[part] for part in indices))
    return result


def status(blocks):
    count = sum(b["translated_text"] is not None for b in blocks)
    return "done" if count == len(blocks) else "partial" if count else "failed"


def settled_status(blocks):
    """status(), but an unfinished document stopped by the budget fuse waits as "pending"
    (it resumes later, reusing the translated blocks) instead of failing or ending up partial."""
    state = status(blocks)
    if state != "done" and any(b.get("budget_exhausted") for b in blocks):
        return "pending"
    return state


# translate_document installs a dict here to total the spend of its own requests.
_usage_sink = contextvars.ContextVar("translation_usage_sink", default=None)


class BudgetExceeded(Exception):
    """The durable UTC daily reservation has reached its configured ceiling."""


# Offline replay (myrss.translation_replay) sets a ledger object here so requests are charged to
# memory instead of the translation_budgets table. Unset in production.
_replay_ledger = contextvars.ContextVar("translation_replay_ledger", default=None)


def anthropic_cost(input_tokens, cache_write, cache_read, output_tokens, config):
    """Official per-request price; prompts over the threshold pay the multiplier on every category."""
    long_context = input_tokens + cache_write + cache_read > config.anthropic_long_context_threshold_tokens
    factor = config.anthropic_long_context_multiplier if long_context else 1
    return factor * (input_tokens * config.anthropic_input_usd_per_million
                     + cache_write * config.anthropic_cache_write_usd_per_million
                     + cache_read * config.anthropic_cache_read_usd_per_million
                     + output_tokens * config.anthropic_output_usd_per_million) / 1_000_000


def request_cost(batch, sender=None):
    config = settings()
    if config.haiku_transport == "api" and (
        sender is request_batch_haiku or (sender is None and config.translation_backend == "haiku")
    ):
        payload = _anthropic_payload(batch, config)
        input_tokens = len(json.dumps(payload, ensure_ascii=False).encode())
        return anthropic_cost(input_tokens, 0, 0, payload["max_tokens"], config)
    # UTF-8 bytes upper-bound input tokens, plus room for system prompt/envelope.
    input_tokens = len(json.dumps(request_data(batch), ensure_ascii=False).encode()) + 3000
    return (input_tokens * config.translation_input_usd_per_million
            + 8192 * config.translation_output_usd_per_million) / 1_000_000


def _record_usage(input_tokens, output_tokens, cost_usd=0.0):
    sink = _usage_sink.get()
    if sink is not None:
        sink["input_tokens"] += input_tokens
        sink["output_tokens"] += output_tokens
        sink["cost_usd"] += cost_usd


def budgeted_request(batch, key, sender=None):
    cost = request_cost(batch, sender)
    ledger = _replay_ledger.get()
    if ledger is not None:
        ledger.reserve(cost)  # raises BudgetExceeded past the replay cap
    else:
        with Session(engine()) as db:
            db.execute(text("SELECT pg_advisory_xact_lock(:key)"), {"key": LOCK + 1})
            day = datetime.now(UTC).date().isoformat()
            budget = db.get(TranslationBudget, day)
            if budget is None:
                budget = TranslationBudget(day=day, reserved_usd=0.0)
                db.add(budget)
            if budget.reserved_usd + cost > settings().translation_daily_usd:
                raise BudgetExceeded()
            budget.reserved_usd += cost
            db.commit()  # Failed requests/retries also count; never refund uncertain spend.

    def settle(usage):
        if not isinstance(usage, dict):
            return
        config = settings()
        if usage.get("provider") == "anthropic":
            tokens = [usage.get(name, 0) for name in (
                "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens",
            )]
            if any(type(count) is not int or count < 0 for count in tokens):
                return
            input_count, cache_write, cache_read, output_count = tokens
            _record_usage(input_count + cache_write + cache_read, output_count)
            actual = anthropic_cost(input_count, cache_write, cache_read, output_count, config)
        elif "cost_usd" in usage:
            actual = usage["cost_usd"]
            if type(actual) not in {int, float} or actual < 0 or not math.isfinite(actual):
                return
        else:
            prompt, completion = usage.get("prompt_tokens"), usage.get("completion_tokens")
            if type(prompt) is not int or type(completion) is not int or min(prompt, completion) < 0:
                return
            _record_usage(prompt, completion)
            hit = usage.get("prompt_cache_hit_tokens", 0)
            miss = usage.get("prompt_cache_miss_tokens", prompt - hit if type(hit) is int else -1)
            # Reject inconsistent cache counters rather than undercount uncertain spend.
            if (type(hit) is not int or type(miss) is not int
                    or min(hit, miss) < 0 or hit + miss != prompt):
                hit, miss = 0, prompt
            actual = (miss * config.translation_input_usd_per_million
                      + hit * config.translation_cache_hit_usd_per_million
                      + completion * config.translation_output_usd_per_million) / 1_000_000
            actual = min(cost, actual)  # DeepSeek keeps its original refund-only accounting.
        _record_usage(0, 0, actual)
        if ledger is not None:
            ledger.settle(cost, actual)
            return
        with Session(engine()) as db:
            db.execute(text("SELECT pg_advisory_xact_lock(:key)"), {"key": LOCK + 1})
            budget = db.get(TranslationBudget, day)
            budget.reserved_usd = max(0, budget.reserved_usd + actual - cost)
            db.commit()

    sender = sender or (request_batch_haiku if settings().translation_backend == "haiku" else request_batch)
    return sender(batch, key, usage_callback=settle)


def extract_prepass_excerpt(blocks, max_chars=7500):
    source = "\n\n".join(row["source_text"] for row in blocks)
    if len(source) <= max_chars:
        return source
    section = max_chars // 5
    if not section:
        return source[:max_chars]
    middle = (len(source) - section) // 2
    return "\n...\n".join((source[:max_chars - 2 * section], source[middle:middle + section], source[-section:]))


def validate_article_brief(value):
    if not isinstance(value, dict):
        raise ValueError("invalid article brief")
    tone, entries = value.get("register_and_tone"), value.get("glossary")
    if not isinstance(tone, str) or not tone.strip() or not isinstance(entries, list):
        raise ValueError("invalid article brief")
    glossary, seen = [], set()
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        source, target, note = (entry.get(name) for name in ("source", "target", "note"))
        if not isinstance(source, str) or not source.strip() or not isinstance(target, str) or not target.strip():
            continue
        normalized = source.strip().lower()
        if normalized in seen:
            continue
        seen.add(normalized)
        glossary.append({"source": source.strip(), "target": target.strip(),
                         "note": note.strip() if isinstance(note, str) else ""})
        if len(glossary) == 20:
            break
    return {"register_and_tone": tone.strip()[:400], "glossary": glossary}


def _article_tags(title, feed_name):
    if title or feed_name:
        return f"<title>{escape(title, quote=False)}</title>\n<source>{escape(feed_name, quote=False)}</source>"
    return ""


def render_article_brief(title, feed_name, brief):
    lines = [
        f'{entry["source"]} → {entry["target"]}　{entry["note"]}'.rstrip()
        for entry in brief["glossary"]
    ]
    return BATCH_TRANSLATE_BRIEF_TEMPLATE.format(
        title=escape(title, quote=False),
        feed_name=escape(feed_name, quote=False),
        register_and_tone=escape(brief["register_and_tone"], quote=False),
        glossary_lines=escape("\n".join(lines), quote=False),
    )


def _document_batches(blocks, max_chars, max_blocks=None):
    batch, size = [], 0
    for row in blocks:
        length = len(row["marked_source"])
        if batch and (size + length > max_chars or (max_blocks is not None and len(batch) >= max_blocks)):
            yield batch
            batch, size = [], 0
        batch.append(row)
        size += length
    if batch:
        yield batch


def _marked_source_rows(blocks):
    return [{"index": row["index"], "source_text": row["marked_source"]} for row in blocks]


def _store_translation(row, translated):
    row["translated_marked"] = translated
    row["translated_text"] = space_zh_text(MARKER.sub("", translated))


def _split_plain(text_, max_chars):
    pieces = []
    while len(text_) > max_chars:
        spaces = list(re.finditer(r"\s+", text_[:max_chars]))
        end = spaces[-1].end() if spaces and spaces[-1].end() >= max_chars // 2 else max_chars
        pieces.append(text_[:end])
        text_ = text_[end:]
    if text_:
        pieces.append(text_)
    return pieces


def _plain_marked(row, chinese):
    """Whole Chinese text in one slot, every other slot empty; render() accepts that for
    plain_text rows. Prefer a slot owned by the block element itself so no link/code/emphasis
    wrapper is left around the text; fall back to the first slot."""
    idents = re.findall(r"\[\[N(\d+)\]\]", row["marked_source"])
    target = str(row.get("plain_slot"))
    target = target if target in idents else idents[0]
    return "".join(f"[[N{i}]]{chinese if i == target else ''}[[/N{i}]]" for i in idents)


def validate_plain(value, source_row):
    if not isinstance(value, dict) or not isinstance(value.get("translated_text"), str):
        raise ValueError("invalid plain response")
    text_ = MARKER.sub("", value["translated_text"]).strip()
    issues = run_block_checks(source_row, text_, "plain")
    if failed := blocking(issues):
        raise ValueError(failed[0].detail)
    return space_zh_text(text_)


def _translate_plain_block(row, key, sender, context, previous_zh, max_chars):
    """Last rung of the ladder: translate the block as bare Chinese text and drop its inline
    formatting. Never fills the block with English; a block that still fails stays untranslated."""
    pieces = []
    for number, chunk in enumerate(_split_plain(row["source_text"], max_chars)):
        request = [{
            "_plain_block": True, "index": row["index"], "source_text": chunk,
            "article_title": context.get("article_title", ""), "feed_name": context.get("feed_name", ""),
            "article_brief": context.get("article_brief", ""),
            "previous_zh": previous_zh, "previous_context": context.get("previous_context", ""),
        }]
        for attempt in range(2):
            try:
                translated = validate_plain(sender(request, key), {"index": row["index"], "source_text": chunk})
                break
            except BudgetExceeded:
                raise
            except ValueError as exc:
                # An invalid answer (or an "incomplete response") is simply retried once.
                log.info("translation_plain_rejected block=%s reason=%s", row["index"], exc)
            except Exception as exc:
                log.warning("translation_plain_failed error_type=%s", type(exc).__name__)
                if attempt < 1:
                    time.sleep(attempt + 1)
        else:
            return None
        pieces.append(translated)
        previous_zh = (previous_zh + " " + translated)[-800:]
    _store_translation(row, _plain_marked(row, "".join(pieces)))
    row["plain_text"] = True
    return row["translated_text"][-800:]


def _translate_document_batch(batch, key, sender, targets, previous_zh, plain_chars=None, invalid=None):
    """Validate a batch atomically and split rejected batches down to individual blocks.

    A single block whose answers kept failing validation is translated in plain-text mode
    (``plain_chars`` is the request size cap; None disables the fallback). Provider errors never
    trigger it. ``invalid`` collects the indices that failed validation."""
    request = [
        {**row, "previous_zh": previous_zh,
         "previous_context": row["previous_context"] + "\nPrevious Chinese: " + previous_zh}
        for row in batch
    ]
    rejected = False
    for attempt in range(3):
        try:
            response = sender(request, key)
        except BudgetExceeded:
            raise
        except Exception:
            pass
        else:
            try:
                values = validate(response, batch)
                for row in batch:
                    validate_markers(row["source_text"], values[row["index"]])
            except Exception:
                rejected = True
            else:
                for row in batch:
                    index = row["index"]
                    _store_translation(targets[index], values[index])
                return " ".join(targets[row["index"]]["translated_text"] for row in batch)[-800:]
        if attempt < 2:
            time.sleep(attempt + 1)
    if rejected and invalid is not None:
        invalid.update(row["index"] for row in batch)
    if len(batch) == 1:
        if rejected and plain_chars:
            row = targets[batch[0]["index"]]
            plain = _translate_plain_block(row, key, sender, batch[0], previous_zh, plain_chars)
            return previous_zh if plain is None else plain
        return previous_zh
    middle = len(batch) // 2
    previous_zh = _translate_document_batch(
        batch[:middle], key, sender, targets, previous_zh, plain_chars, invalid)
    return _translate_document_batch(batch[middle:], key, sender, targets, previous_zh, plain_chars, invalid)


def _split_marked_block(marked, max_chars):
    """Keep original slot IDs while splitting source text into request-sized fragments."""
    fragments = []
    for ident, text_ in SLOT.findall(marked):
        opening, closing = f"[[N{ident}]]", f"[[/N{ident}]]"
        capacity = max_chars - len(opening) - len(closing)
        while len(text_) > capacity:
            spaces = list(re.finditer(r"\s+", text_[:capacity]))
            end = spaces[-1].end() if spaces and spaces[-1].end() >= capacity // 2 else capacity
            fragments.append({"index": len(fragments), "marked_source": opening + text_[:end] + closing})
            text_ = text_[end:]
        if text_:
            fragments.append({"index": len(fragments), "marked_source": opening + text_ + closing})
    return fragments


def _translate_oversized_block(row, key, sender, max_chars, context, previous_zh):
    fragments = _split_marked_block(row["marked_source"], max_chars)
    targets = {fragment["index"]: fragment for fragment in fragments}
    original_previous = previous_zh
    invalid = set()

    def plain():
        # Slot mode could not finish the block (validation, not transport): drop its formatting.
        if not invalid:
            return original_previous
        done = _translate_plain_block(row, key, sender, context, original_previous, max_chars)
        return original_previous if done is None else done

    for rows in _document_batches(fragments, max_chars, 30):
        batch = [{**source, **context} for source in _marked_source_rows(rows)]
        previous_zh = _translate_document_batch(batch, key, sender, targets, previous_zh, invalid=invalid)
        if any("translated_marked" not in fragment for fragment in rows):
            return plain()
    translated_slots = {}
    for fragment in fragments:
        for ident, value in SLOT.findall(fragment["translated_marked"]):
            translated_slots.setdefault(ident, []).append(value)
    merged = "".join(
        f"[[N{ident}]]{''.join(values)}[[/N{ident}]]" for ident, values in translated_slots.items()
    )
    index = row["index"]
    try:
        merged = validate({"blocks": [{"index": index, "translated_text": merged}]}, [row])[index]
        validate_markers(row["marked_source"], merged)
    except ValueError:
        invalid.add(index)
        return plain()
    _store_translation(row, merged)
    return row["translated_text"][-800:]


def _reflect_document(blocks, key, sender, article_brief):
    patches = {}
    # Plain-text rows carry no inline markers to review; reflection would reintroduce them.
    for shard in _document_batches([row for row in blocks if not row.get("plain_text")], 6000, 35):
        targets = {row["index"]: row for row in shard}
        batch = [{
            "_review_patch": True,
            "article_brief": article_brief,
            "source_blocks": _marked_source_rows(shard),
            "draft_blocks": [
                {"index": row["index"], "translated_text": row["translated_marked"]} for row in shard
            ],
        }]
        try:
            response = sender(batch, key)
            if not isinstance(response, dict) or not isinstance(response.get("patches"), list):
                raise ValueError("invalid review response")
        except Exception as exc:
            log.warning("translation_reflection_failed error_type=%s", type(exc).__name__)
            break
        for patch in response["patches"]:
            if not isinstance(patch, dict):
                continue
            index, revised = patch.get("index"), patch.get("revised_text")
            if type(index) is not int or index not in targets or not isinstance(revised, str):
                continue
            row = targets[index]
            try:
                translated = validate(
                    {"blocks": [{"index": index, "translated_text": revised}]}, [row],
                )[index]
                validate_markers(row["marked_source"], translated)
            except ValueError:
                continue
            patches[index] = (row, translated)
    for row, translated in patches.values():
        _store_translation(row, translated)


def _counting(send, usage):
    def counted(batch, key):
        usage["requests"] += 1
        return send(batch, key)

    return counted


def build_quality(rows, usage, prior=None):
    """Compact quality report; requests/tokens/cost add up across resumed runs."""
    issues = run_checks(rows, {r["index"]: r["translated_marked"] for r in rows if r.get("translated_marked")})
    warnings = [i for i in issues if i.level == "warning"]
    prior = prior if isinstance(prior, dict) else {}
    return {
        "warnings": [{"block": i.block, "check": i.check, "detail": i.detail} for i in warnings[:50]],
        "warning_count": len(warnings),
        "plain_text_blocks": [r["index"] for r in rows if r.get("plain_text")],
        "untranslated_blocks": [r["index"] for r in rows if not r.get("translated_marked")][:50],
        "requests": prior.get("requests", 0) + usage["requests"],
        "input_tokens": prior.get("input_tokens", 0) + usage["input_tokens"],
        "output_tokens": prior.get("output_tokens", 0) + usage["output_tokens"],
        "cost_usd": round(prior.get("cost_usd", 0.0) + usage["cost_usd"], 6),
    }


def translate_document(
    blocks, key, title, sender=None, *, feed_name: str = "",
    enable_prepass: bool | None = None, enable_reflect: bool | None = None,
    report: dict | None = None,
):
    """Translate pending blocks and return the block rows.

    ``report`` (optional) is both input and output: pass the stored ``brief``/``quality`` of an
    earlier run to resume with the same article brief and cumulative usage; on return it holds
    the current ``brief`` (when one exists) and ``quality``."""
    usage = {"requests": 0, "input_tokens": 0, "output_tokens": 0, "cost_usd": 0.0}
    token = _usage_sink.set(usage)
    try:
        result = _translate_document(
            blocks, key, title, sender, feed_name, enable_prepass, enable_reflect, report, usage)
    finally:
        _usage_sink.reset(token)
    if report is not None:
        report["quality"] = build_quality(result, usage, report.get("quality"))
    return result


def _translate_document(blocks, key, title, sender, feed_name, enable_prepass, enable_reflect, report, usage):
    config = settings()
    harness_active = (
        sender in (None, budgeted_request, limited_request)
        and config.translation_backend == "haiku" and config.haiku_transport == "api"
    )
    sender = _counting(sender or budgeted_request, usage)
    # A fuse trip from an earlier run must not stick to the cached blocks forever.
    result = [{k: v for k, v in row.items() if k != "budget_exhausted"} for row in blocks]
    if not result:
        return result
    total_chars = sum(len(row["source_text"]) for row in result)
    if enable_prepass is None:
        enable_prepass = (
            harness_active and config.translation_prepass_enabled
            and total_chars >= config.translation_prepass_min_chars
        )
    if enable_reflect is None:
        enable_reflect = harness_active and (
            config.translation_reflect_mode == "always" or (
                config.translation_reflect_mode == "long" and total_chars >= config.translation_reflect_min_chars
            )
        )
    targets = {row["index"]: row for row in result}
    article_brief = ""
    cached_brief = report.pop("brief", None) if report is not None else None
    try:
        if enable_prepass:
            excerpt = extract_prepass_excerpt(result)
            brief_fingerprint = hashlib.sha256(
                json.dumps(["brief-v1", title, feed_name, excerpt], ensure_ascii=False).encode()
            ).hexdigest()
            if (isinstance(cached_brief, dict) and cached_brief.get("fingerprint") == brief_fingerprint
                    and isinstance(cached_brief.get("text"), str) and cached_brief["text"]):
                article_brief = cached_brief["text"]
            else:
                try:
                    batch = [{
                        "_article_brief": True, "article_title": title, "feed_name": feed_name,
                        "source_text": excerpt,
                    }]
                    article_brief = render_article_brief(
                        title, feed_name, validate_article_brief(sender(batch, key)))
                except BudgetExceeded:
                    raise
                except Exception as exc:
                    log.warning("translation_prepass_failed error_type=%s", type(exc).__name__)
            if article_brief and report is not None:
                report["brief"] = {"fingerprint": brief_fingerprint, "text": article_brief}
        first_pending = next(
            (index for index, row in enumerate(result) if not row.get("translated_marked")), len(result),
        )
        completed = result[:first_pending]
        pending = (row for row in result[first_pending:] if not row.get("translated_marked"))
        max_chars = config.translation_batch_chars if harness_active else 10000
        previous_zh = " ".join(
            space_zh_text(MARKER.sub("", row["translated_marked"])) for row in completed
        )[-800:]
        previous_source = " ".join(row["source_text"] for row in completed)[-1500:]
        for rows in _document_batches(pending, max_chars, 30 if harness_active else None):
            context = {"article_title": title, "feed_name": feed_name, "article_brief": article_brief,
                       "previous_context": previous_source}
            if harness_active and len(rows[0]["marked_source"]) > max_chars:
                previous_zh = _translate_oversized_block(rows[0], key, sender, max_chars, context, previous_zh)
            else:
                batch = [{**source, **context} for source in _marked_source_rows(rows)]
                previous_zh = _translate_document_batch(
                    batch, key, sender, targets, previous_zh, plain_chars=max_chars)
            previous_source = " ".join(row["source_text"] for row in rows)[-1500:]
    except BudgetExceeded:
        for row in result:
            row["budget_exhausted"] = True
        return result
    if enable_reflect and all(row.get("translated_marked") for row in result):
        _reflect_document(result, key, sender, article_brief or _article_tags(title, feed_name))
    return result


def check_article(ident):
    """Read-only per-block check report for a stored translation."""
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if article is None:
            raise LookupError("article not found")
        stored = article.translation or {}
        if not stored.get("blocks"):
            raise LookupError("article has no stored translation")
        return {"id": article.id, "title": (article.title or "")[:80], "status": stored.get("status"),
                **blocks_report(stored["blocks"])}


def review_articles(limit, warn_threshold=10):
    """Articles that are partial/failed, used plain-text mode, or carry many warnings."""
    found = []
    with Session(engine()) as db:
        rows = db.execute(select(Article.id, Article.title, Article.translation)
                          .order_by(Article.first_seen_at.desc(), Article.id))
        for ident, title, stored in rows:
            if not isinstance(stored, dict) or not stored.get("blocks"):
                continue
            quality = stored.get("quality") or {}
            plain = [b["index"] for b in stored["blocks"] if b.get("plain_text")]
            untranslated = sum(not b.get("translated_marked") for b in stored["blocks"])
            warnings = quality.get("warning_count", 0)
            if (stored.get("status") in {"partial", "failed"} or plain or warnings > warn_threshold):
                found.append({"id": ident, "title": (title or "")[:60], "status": stored.get("status"),
                              "warnings": warnings, "plain_text_blocks": len(plain),
                              "untranslated": untranslated})
                if len(found) >= limit:
                    break
    return found


def detail_translation(article):
    if article.content_type == COLUMN_LESSON_CONTENT_TYPE:
        return {
            "translation": None,
            "content_html_zh": article.content_html_zh,
            "title_zh": article.title_zh,
        }
    cached = article.translation
    if not cached or cached.get("fingerprint") != dom_fingerprint(article.content_html):
        return {"translation": None, "content_html_zh": None,
                "title_zh": space_zh_text(article.title_zh)}
    annotated, legacy, _ = split_blocks(article.content_html)
    if cached["status"] == "done" and article.content_html_zh:
        _, chinese, _ = split_blocks(article.content_html_zh)
        if len(legacy) == len(chinese):
            for block, translated in zip(legacy, chinese, strict=True):
                block["translated_text"] = translated["source_text"]
    return {"content_html": annotated,
            "content_html_zh": article.content_html_zh if cached["status"] == "done" else None,
            "title_zh": space_zh_text(article.title_zh),
            "translation": {"lang": cached["lang"], "status": cached["status"], "blocks": legacy}}


def _carried(cached, fingerprint):
    """The brief/quality of an earlier run on the same source, kept across status saves."""
    if cached.get("fingerprint") != fingerprint:
        return {}
    return {name: cached[name] for name in ("brief", "quality") if name in cached}


def run_translation(run_id, limit, feed_id=None, key=None):
    key = key or credentials()
    totals = {"done": 0, "partial": 0, "failed": 0, "pending": 0}
    if not key:
        return totals
    # Session-level lock spans network I/O; prevents duplicate billing across workers/CLI.
    with engine().connect() as lock:
        lock.execute(text("SELECT pg_advisory_lock(:key)"), {"key": LOCK})
        lock.commit()
        try:
            with Session(engine()) as db:
                query = select(Article.id).where(
                    Article.content_type.is_distinct_from(COLUMN_LESSON_CONTENT_TYPE)
                ).order_by(Article.first_seen_at.desc(), Article.id)
                if feed_id:
                    from myrss.models import ArticleFeed

                    query = query.where(
                        or_(
                            Article.feed_id == feed_id,
                            Article.id.in_(select(ArticleFeed.article_id).where(ArticleFeed.feed_id == feed_id)),
                        )
                    )
                identifiers = list(db.scalars(query))
                db.rollback()
                for ident in identifiers:
                    article = db.get(Article, ident)
                    if article is None:
                        continue
                    _, blocks, _ = prepare(article.content_html)
                    fingerprint = dom_fingerprint(article.content_html)
                    if not blocks or not english(blocks):
                        db.rollback()
                        continue
                    cached = article.translation or {}
                    if cached.get("fingerprint") == fingerprint:
                        if (cached["status"] == "done" and article.content_html_zh
                                and (not english_title(article.title) or article.title_zh)):
                            db.rollback()
                            continue
                        blocks = cached["blocks"]
                    run = db.get(TranslationRun, run_id)
                    if run is None:
                        run = TranslationRun(id=run_id, articles=0)
                        db.add(run)
                    if limit and run.articles >= limit:
                        if cached.get("fingerprint") != fingerprint:
                            article.translation = {
                                "fingerprint": fingerprint, "lang": "zh-CN",
                                "status": "pending", "blocks": blocks,
                            }
                            db.commit()
                        break
                    title_state = ensure_title(ident, key)
                    if title_state != "done":
                        totals[title_state if title_state in totals else "failed"] += 1
                        if title_state == "pending":
                            break
                        continue
                    run.articles += 1
                    report = _carried(cached, fingerprint)
                    article.translation = {
                        "fingerprint": fingerprint, "lang": "zh-CN", "status": "pending",
                        "blocks": blocks, **report,
                    }
                    db.commit()  # Persist pending state; each provider request reserves spend separately.
                    feed = db.get(Feed, article.feed_id)
                    translated = space_zh_translation({"blocks": translate_document(
                        blocks, key, article.title, feed_name=(feed.title or "") if feed else "",
                        report=report,
                    )})["blocks"]
                    db.expire_all()
                    article = db.get(Article, ident)
                    if article and dom_fingerprint(article.content_html) == fingerprint:
                        state = settled_status(translated)
                        article.title_zh = space_zh_text(article.title_zh)
                        article.content_html_zh = (space_zh_html(render(article.content_html, translated))
                                                   if state == "done" else None)
                        article.translation = {
                            "fingerprint": fingerprint, "lang": "zh-CN", "status": state,
                            "blocks": translated, **report,
                        }
                        totals[state] += 1
                        db.commit()
                return totals
        finally:
            lock.execute(text("SELECT pg_advisory_unlock(:key)"), {"key": LOCK})
            lock.commit()


def translate_scheduled(task_id, generation):
    with Session(engine()) as db:
        task = db.get(FeedTask, task_id)
        if not task or task.generation != generation or task.status != "succeeded":
            return
        job = db.scalar(select(Job).join(JobItem, JobItem.job_id == Job.id).where(
            JobItem.task_id == task_id, Job.trigger == "scheduled"
        ).order_by(Job.created_at.desc()).limit(1))
        if not job:
            return
        slot = latest_slot(job.created_at).isoformat()
        feed_id = task.feed_id
    return run_translation("scheduled:" + slot, settings().translation_max_articles, feed_id)


def backfill(feed_id=None, limit=0):
    if not credentials():
        raise ValueError("DeepSeek credentials unavailable")
    return run_translation("backfill:" + uuid.uuid4().hex, limit, feed_id)


_gate = {"lock": threading.Lock(), "semaphore": None}
backoff_sleep = time.sleep


def gate():
    with _gate["lock"]:
        if _gate["semaphore"] is None:
            _gate["semaphore"] = threading.BoundedSemaphore(settings().translation_concurrency)
        return _gate["semaphore"]


def limited_request(batch, key):
    """Retry transient provider failures without holding a concurrency slot during backoff."""
    for attempt in range(6):
        try:
            with gate():
                return budgeted_request(batch, key)
        except (URLError, TimeoutError, ConnectionResetError) as exc:
            retry = None
            if isinstance(exc, HTTPError):
                if exc.code not in {429, 502, 503, 504, 529}:
                    raise
                retry = exc.headers.get("Retry-After") if exc.headers else None
            if attempt == 5:
                raise
            delay = float(retry) if retry and retry.replace(".", "", 1).isdigit() else 2 ** attempt * 5
            backoff_sleep(min(delay, 120) + random.uniform(0, 1))


def translate_one(ident, key, sender=None):
    """Translate one article without the global run lock; returns the resulting status."""
    sender = sender or limited_request
    title_state = ensure_title(ident, key, sender)
    if title_state != "done":
        return title_state
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if article.content_type == COLUMN_LESSON_CONTENT_TYPE:
            return "skipped"
        _, blocks, _ = prepare(article.content_html)
        content, title = article.content_html, article.title
        feed = db.get(Feed, article.feed_id)
        feed_name = (feed.title or "") if feed else ""
        fingerprint = dom_fingerprint(content)
        if not blocks or not english(blocks):
            return "skipped"
        cached = article.translation or {}
        if cached.get("fingerprint") == fingerprint:
            if cached["status"] == "done" and article.content_html_zh:
                return "done"
            blocks = cached["blocks"]
        report = _carried(cached, fingerprint)
        article.translation = {"fingerprint": fingerprint, "lang": "zh-CN",
                               "status": "pending", "blocks": blocks, **report}
        db.commit()
    translated = space_zh_translation({"blocks": translate_document(
        blocks, key, title, sender, feed_name=feed_name, report=report,
    )})["blocks"]
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if dom_fingerprint(article.content_html) != fingerprint:
            return "stale"
        state = settled_status(translated)
        rendered = None
        if state == "done":
            try:
                rendered = space_zh_html(render(article.content_html, translated))
            except ValueError:
                state = "failed"
        article.content_html_zh = rendered
        article.translation = {"fingerprint": fingerprint, "lang": "zh-CN",
                               "status": state, "blocks": translated, **report}
        db.commit()
        return state


def redo(idents, backup_dir):
    """Back up the current translation, clear it, and translate again with the configured backend."""
    key = credentials()
    if not key:
        raise RuntimeError("translation credentials unavailable")
    folder = Path(backup_dir)
    folder.mkdir(parents=True, exist_ok=True)
    results = {}
    for ident in idents:
        with Session(engine()) as db:
            article = db.get(Article, ident)
            if article.content_type == COLUMN_LESSON_CONTENT_TYPE:
                results[ident] = "skipped"
                continue
            (folder / f"{ident}.json").write_text(json.dumps(
                {"content_html_zh": article.content_html_zh, "title_zh": article.title_zh,
                 "translation": article.translation}, ensure_ascii=False))
            article.translation = None
            db.commit()
        results[ident] = translate_one(ident, key)
        if results[ident] != "done":  # never leave a published article without its old translation
            old = json.loads((folder / f"{ident}.json").read_text())
            with Session(engine()) as db:
                article = db.get(Article, ident)
                article.content_html_zh = old["content_html_zh"]
                article.title_zh = old["title_zh"]
                article.translation = old["translation"]
                db.commit()
    return results


def title_backfill(limit=0):
    """Fill only missing English titles, without altering publication or pipeline state."""
    key = credentials()
    if not key:
        raise ValueError("Translation credentials unavailable")
    totals = {"selected": 0, "done": 0, "failed": 0, "pending": 0}
    # Same lock as legacy backfill: repeated administrative runs cannot double bill.
    with engine().connect() as lock:
        lock.execute(text("SELECT pg_advisory_lock(:key)"), {"key": LOCK})
        lock.commit()
        try:
            with Session(engine()) as db:
                rows = db.execute(select(Article.id, Article.title).where(
                    Article.title_zh.is_(None),
                    Article.content_type.is_distinct_from(COLUMN_LESSON_CONTENT_TYPE),
                ).order_by(Article.first_seen_at.desc(), Article.id))
                candidates = []
                for ident, title in rows:
                    if english_title(title):
                        candidates.append((ident, title))
                        if limit and len(candidates) >= limit:
                            break
                db.rollback()
            totals["selected"] = len(candidates)
            for start in range(0, len(candidates), 40):
                batch = candidates[start:start + 40]
                try:
                    translated = translate_titles([title for _, title in batch], key)
                except BudgetExceeded:
                    totals["pending"] = len(candidates) - start
                    break
                except ValueError:
                    totals["failed"] += len(batch)
                    continue
                with Session(engine()) as db:
                    for i, (ident, title) in enumerate(batch):
                        article = db.get(Article, ident)
                        if article and article.title == title and article.title_zh is None:
                            article.title_zh = translated[i]
                            totals["done"] += 1
                    db.commit()
            return totals
        finally:
            lock.execute(text("SELECT pg_advisory_unlock(:key)"), {"key": LOCK})
            lock.commit()


def summary_backfill(limit=0):
    """Fill missing previews without changing publication, retry or body state."""
    key = credentials()
    if not key:
        raise ValueError("Translation credentials unavailable")
    totals = {"selected": 0, "done": 0, "failed": 0, "pending": 0}
    with engine().connect() as lock:
        lock.execute(text("SELECT pg_advisory_lock(:key)"), {"key": LOCK})
        lock.commit()
        try:
            with Session(engine()) as db:
                candidates = []
                for article in db.scalars(select(Article).where(Article.summary_zh.is_(None))
                                          .order_by(Article.first_seen_at.desc(), Article.id)):
                    if needs_summary(article):
                        candidates.append((article.id, summary_source(article)))
                        if limit and len(candidates) >= limit:
                            break
            totals["selected"] = len(candidates)

            def save(batch, translated):
                with Session(engine()) as db:
                    for i, (ident, source) in enumerate(batch):
                        article = db.get(Article, ident)
                        if (article and article.summary_zh is None and needs_summary(article)
                                and summary_source(article) == source):
                            article.summary_zh = translated[i]
                            totals["done"] += 1
                    db.commit()

            for start in range(0, len(candidates), 20):
                batch = candidates[start:start + 20]
                try:
                    translated = translate_summaries([source for _, source in batch], key)
                except BudgetExceeded:
                    totals["pending"] = len(candidates) - start
                    break
                except ValueError:
                    for offset, item in enumerate(batch):
                        try:
                            translated = translate_summaries([item[1]], key)
                        except BudgetExceeded:
                            totals["pending"] = len(candidates) - start - offset
                            return totals
                        except ValueError:
                            totals["failed"] += 1
                        else:
                            save([item], translated)
                else:
                    save(batch, translated)
            return totals
        finally:
            lock.execute(text("SELECT pg_advisory_unlock(:key)"), {"key": LOCK})
            lock.commit()
