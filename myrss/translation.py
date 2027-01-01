"""Bounded, cached translation; never invoked by reads or manual refresh."""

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
    FEED_FILTER_PROMPT,
    FEED_FILTER_TOOL_SCHEMA,
    GITHUB_DIGEST_TOOL_SCHEMA,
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


def active_translation_model() -> str:
    config = settings()
    if config.translation_backend == "openai":
        return config.openai_model
    if config.translation_backend == "haiku":
        return resolve_anthropic_model()
    return config.deepseek_model


def credentials():
    """Resolve the selected translation backend's credentials."""
    config = settings()
    if config.translation_backend == "haiku":
        return "claude-cli" if config.haiku_transport == "cli" else anthropic_credentials()[0]
    if config.translation_backend == "openai":
        if config.openai_api_key:
            return config.openai_api_key.get_secret_value()
        return os.getenv("OPENAI_API_KEY") or os.getenv("DASHSCOPE_API_KEY") or None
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
    if batch and batch[0].get("_feed_filter"):
        return {
            "filter_prompt": batch[0]["filter_prompt"],
            "title": batch[0].get("article_title", ""),
            "summary": batch[0].get("article_summary", ""),
            "content_excerpt": batch[0].get("content_excerpt", ""),
        }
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
                if batch and batch[0].get("_title_batch") else SYSTEM_PROMPT)},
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


_STRUCTURED_TASKS = {
    "_article_brief": (PREPASS_SYSTEM_PROMPT, PREPASS_TOOL_SCHEMA, 4096, "translation_thinking_effort"),
    "_review_patch": (REFLECT_SYSTEM_PROMPT, REFLECT_TOOL_SCHEMA, 8192, "translation_thinking_effort"),
    "_title_batch": (TITLE_PROMPT, TITLE_TOOL_SCHEMA, 4096, None),
    "_summary_batch": (SUMMARY_PROMPT, SUMMARY_TOOL_SCHEMA, 4096, None),
    "_ai_summary": (AI_SUMMARY_PROMPT, AI_SUMMARY_TOOL_SCHEMA, 4096, "translation_thinking_effort"),
    "_feed_filter": (FEED_FILTER_PROMPT, FEED_FILTER_TOOL_SCHEMA, 256, None),
    "_github_digest": (
        HAIKU_PREAMBLE + GITHUB_DIGEST_PROMPT, GITHUB_DIGEST_TOOL_SCHEMA, 8192, "translation_thinking_effort",
    ),
    "_body": (
        BATCH_TRANSLATE_SYSTEM_PROMPT, BATCH_TRANSLATE_TOOL_SCHEMA, 12000, "translation_batch_thinking_effort",
    ),
}


def _structured_user_content(task, batch, first):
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
    elif task == "_body":
        previous = first.get("previous_zh", "")
        previous_context_block = f"<previous_zh>\n{escape(previous, quote=False)}\n</previous_zh>\n" if previous else ""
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


def _structured_task(batch):
    first = batch[0] if batch else {}
    return next((task for task in _STRUCTURED_TASKS if first.get(task)), "_body"), first


def _anthropic_payload(batch, config):
    task, first = _structured_task(batch)
    prompt, schema, max_tokens, effort_setting = _STRUCTURED_TASKS[task]
    payload = {
        "model": resolve_anthropic_model(),
        "max_tokens": max_tokens,
        "system": [{"type": "text", "text": prompt, "cache_control": {"type": "ephemeral"}}],
        "messages": [{"role": "user", "content": _structured_user_content(task, batch, first)}],
        "tools": [schema],
        "tool_choice": {"type": "tool", "name": schema["name"]},
    }
    effort = getattr(config, effort_setting) if effort_setting else "none"
    if effort != "none":
        payload.update(thinking={"type": "adaptive"}, output_config={"effort": effort})
    return payload


def _json_shape(schema):
    if schema["type"] == "object":
        return {name: _json_shape(schema["properties"][name]) for name in schema["required"]}
    if schema["type"] == "array":
        return [_json_shape(schema["items"])]
    return schema["type"]


def _openai_payload(batch, config):
    task, first = _structured_task(batch)
    prompt, schema, max_tokens, _ = _STRUCTURED_TASKS[task]
    shape = json.dumps(_json_shape(schema["input_schema"]))
    user_text = "\n".join(part["text"] for part in _structured_user_content(task, batch, first))
    payload = {
        "model": config.openai_model,
        "temperature": 0,
        "max_tokens": min(max_tokens, 8192),
        "response_format": {"type": "json_object"},
        "messages": [
            {"role": "system", "content": (
                f"{prompt}\n\nFor this request, reply directly with a single JSON object "
                "with exactly these keys "
                f"(values shown as types): {shape}\n{schema['description']}"
            )},
            {"role": "user", "content": user_text},
        ],
    }
    if task == "_feed_filter":
        # Filtering must never expose provider reasoning in its decision payload.
        payload["enable_thinking"] = False
    elif config.openai_enable_thinking is not None:
        payload["enable_thinking"] = config.openai_enable_thinking
    return payload


def _openai_cached_tokens(usage):
    details = usage.get("prompt_tokens_details")
    if isinstance(details, dict) and details.get("cached_tokens") is not None:
        return details["cached_tokens"]
    return usage.get("prompt_cache_hit_tokens", 0)


def request_batch_openai(batch, key, usage_callback=None):
    """Send a JSON-mode Chat Completions request."""
    if not key:
        raise ValueError("OpenAI credentials are unavailable")
    config = settings()
    request = Request(
        config.openai_base_url.rstrip("/") + "/chat/completions",
        data=json.dumps(_openai_payload(batch, config), ensure_ascii=False).encode(),
        headers={"Content-Type": "application/json", "User-Agent": "myrss/0.1"},
    )
    request.add_unredirected_header("Authorization", "Bearer " + key)
    with urlopen(request, timeout=120) as response:
        value = json.loads(response.read(2_000_000))
    if not isinstance(value, dict):
        raise ValueError("incomplete response")
    if usage_callback and isinstance(usage := value.get("usage"), dict):
        usage_callback({
            "provider": "openai",
            "prompt_tokens": usage.get("prompt_tokens"),
            "completion_tokens": usage.get("completion_tokens"),
            "prompt_cache_hit_tokens": _openai_cached_tokens(usage),
        })
    choices = value.get("choices")
    if not isinstance(choices, list) or not choices or not isinstance(choices[0], dict):
        raise ValueError("incomplete response")
    choice = choices[0]
    if choice.get("finish_reason") != "stop":
        raise ValueError("incomplete response")
    message = choice.get("message")
    if not isinstance(message, dict) or not isinstance(content := message.get("content"), str):
        raise ValueError("incomplete response")
    return json.loads(re.sub(r"^```(?:json)?\s*|\s*```$", "", content.strip(), flags=re.I))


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
             TITLE_PROMPT if batch and batch[0].get("_title_batch") else HAIKU_PREAMBLE + SYSTEM_PROMPT)],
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


SLOT = re.compile(r"\[\[N(\d+)\]\](.*?)\[\[/N\1\]\]", re.S)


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


QUOTED_LITERAL = re.compile(r'[“"「『`][^”"」』`\n]{1,300}[”"」』`]')
SLASH_COMMAND = re.compile(r"(?<![A-Za-z0-9_/])/[A-Za-z][\w-]*(?:[ \t]+[A-Za-z0-9][\w'’.-]*)*")


def _strip_literals(text_):
    return SLASH_COMMAND.sub(" ", QUOTED_LITERAL.sub(" ", text_))


_NAME_PARTICLES = {"de", "del", "della", "van", "von", "la", "le", "da", "di", "du", "al", "bin", "ibn"}
_AFFILIATION_CONNECTORS = {"of", "for", "and", "at", "in", "on", "the", "de", "du", "des", "&"}
_PAREN_GROUP = re.compile(r"[（(]([^()（）]{1,120})[)）]")
_CSS_BLOCK = re.compile(r"\{[^{}]*:[^{}]+\}")
_CSS_SELECTOR_HINT = re.compile(
    r"\[[^\]]+\]|::?[a-z-]+|@[a-z-]+|\.[a-z_-][a-z0-9_-]*|#[a-z_-][a-z0-9_-]*",
    re.I,
)
_NUMERIC_UNIT_TOKEN = re.compile(
    r"\b\d+(?:[.,:/-]\d+)*(?:am|pm|hz|khz|mhz|ghz|kb|mb|gb|tb|pb|ms|us|ns|ps|fps|bps|px|em|rem|°[cf]?|%)?\b",
    re.I,
)


def _is_name_token(word: str) -> bool:
    return bool(re.fullmatch(r"[A-ZÀ-ÖØ-Þ][A-Za-zÀ-ÖØ-öø-ÿ'’.-]*", word))


def _valid_affiliation(content: str) -> bool:
    items = [p.strip() for p in re.split(r"[,;/|·&、，；]", content) if p.strip()]
    if not items:
        return False
    for item in items:
        words = item.split()
        if not 1 <= len(words) <= 6:
            return False
        if not any(_is_name_token(w) for w in words):
            return False
        if not all(_is_name_token(w) or w.lower() in _AFFILIATION_CONNECTORS or re.fullmatch(r"[A-Z0-9-]+", w) for w in words):
            return False
    return True


def _name_list(label):
    """Recognize bylines, acknowledgments, and author/affiliation credits."""
    cleaned = label.strip().rstrip(".。")
    if not cleaned:
        return False
    # Validate and strip parenthetical institutional affiliations, e.g. "(EPFL, StarkWare)".
    for match in _PAREN_GROUP.finditer(cleaned):
        if not _valid_affiliation(match.group(1)):
            return False
    without_parens = _PAREN_GROUP.sub(" ", cleaned)
    if any(ch in without_parens for ch in "()（）"):
        return False
    parts = re.split(r"[,;/|·&、，；]|\b(?:and|et\s+al\.?)\b|[和与及]", without_parens)
    entries = [part.strip().rstrip(".。").split() for part in parts if part.strip().rstrip(".。")]
    if len(entries) < 3:
        return False
    for words in entries:
        if not 1 <= len(words) <= 4:
            return False
        if not _is_name_token(words[0]) or not _is_name_token(words[-1]):
            return False
        if not all(_is_name_token(word) or word.lower() in _NAME_PARTICLES for word in words):
            return False
    return True


def _is_css_ruleset(label: str) -> bool:
    if not _CSS_BLOCK.search(label):
        return False
    remainder = _CSS_BLOCK.sub(" ", label).strip()
    if not remainder:
        return True
    return bool(_CSS_SELECTOR_HINT.search(remainder)) and not re.search(
        r"[.!?]\s+[A-Z][a-z]+\s+[a-z]+", remainder,
    )


def _is_numeric_data_series(label: str) -> bool:
    if not re.search(r"\d", label):
        return False
    cleaned = _NUMERIC_UNIT_TOKEN.sub(" ", label)
    cleaned = re.sub(r"\d+(?:\.\d+)?(?:am|pm|°[cf]?|%)", " ", cleaned, flags=re.I)
    return not re.search(r"[A-Za-z\u3400-\u9fff]{2,}", cleaned)


def _is_chart_or_metric_labels(label: str) -> bool:
    words = label.split()
    if not words:
        return False
    digit_tokens = sum(bool(re.search(r"\d", w)) for w in words)
    if digit_tokens == 0 or digit_tokens * 5 < len(words) * 2:
        return False
    alpha_tokens = [w for w in re.findall(r"[A-Za-z][\w'’-]*", label) if len(w) >= 3]
    return all(not (w.isalpha() and w.islower()) for w in alpha_tokens)


def _is_code_identifier(label: str) -> bool:
    stripped = label.strip()
    if not stripped or len(stripped.split()) != 1:
        return False
    if not re.fullmatch(r"[A-Za-z0-9_./:@#$-]+", stripped):
        return False
    # Exclude ordinary single words with trailing sentence punctuation (e.g. "Pending.").
    core = stripped.rstrip(".")
    return bool(re.search(r"[A-Za-z0-9][._:/@-][A-Za-z0-9]|^[.#/@$]|--|_", core))


def _is_passthrough_source(label: str) -> bool:
    bare = re.sub(r"(?:https?://|www\.)\S+", " ", label).strip()
    if not bare:
        return False
    return (
        _is_css_ruleset(bare)
        or _is_numeric_data_series(bare)
        or _is_chart_or_metric_labels(bare)
        or _is_code_identifier(bare)
    )


def _added_tags(translated, source):
    """Allow tag-like literals that already occur in the source block."""
    return any(tag not in source for tag in re.findall(r"<[^>]+>", translated))


def validate(value, batch):
    if not isinstance(value, dict) or set(value) != {"blocks"}:
        raise ValueError("invalid envelope")
    rows = value["blocks"]
    if not isinstance(rows, list) or len(rows) != len(batch):
        raise ValueError("missing blocks")
    sources = {b["index"]: b.get("source_text", "") for b in batch}
    result = {}
    for row in rows:
        # Extra keys (the model sometimes echoes source_text) are harmless; missing ones are not.
        if not isinstance(row, dict) or not {"index", "translated_text"} <= set(row):
            raise ValueError("invalid block")
        index, translated = row["index"], row["translated_text"]
        if isinstance(translated, str):
            translated = absorb_outside(translated)
        if (type(index) is not int or index in result or not isinstance(translated, str)
                or not translated.strip() or len(translated) > 16000
                or _added_tags(translated, sources.get(index, ""))):
            raise ValueError("invalid translation")
        # Numbers and proper names can legitimately remain unchanged.
        label = MARKER.sub("", translated)
        # Non-prose blocks (names, numbers, formulas, table cells, title-like labels) may carry
        # no Chinese. Judge the content, not equality: the model often reformats punctuation.
        bare = re.sub(r"(?:https?://|www\.)\S+", " ", label)
        tokens = [w for w in re.findall(r"[A-Za-z][\w'’-]*", bare) if len(w) >= 3]
        capitals = sum(w[0].isupper() for w in tokens)
        # One token is an identifier or name; up to three must all be capitalized so a short
        # untranslated sentence ("This works fine") fails; longer labels need a majority.
        title_case = len(tokens) <= 1 or (
            capitals == len(tokens) if len(tokens) <= 3 else capitals * 2 >= len(tokens))
        # Product and identifier labels with digits (GCC：div32, clang 21) keep their Latin text.
        lowercase_words = [w for w in tokens if w.isalpha() and w.islower()]
        title_case = title_case or (bool(re.search(r"\d", bare)) and len(lowercase_words) <= 1)
        label_no_initials = re.sub(r"\b[A-Z]\.\s+", " ", label)
        unchanged_label = (
            (len(bare.split()) <= 10 and title_case and not re.search(r"[.!?]\s+\S", label_no_initials))
            or _name_list(bare)
            or _is_passthrough_source(bare)
        )
        if not CJK.search(translated) and not unchanged_label:
            raise ValueError("translation is not Chinese")
        prose = _strip_literals(label)
        if not unchanged_label and re.search(r"(?:[A-Za-z][A-Za-z'’-]*[ ,;:]+){7,}[A-Za-z]", prose):
            raise ValueError("untranslated English prose")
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


class BudgetExceeded(Exception):
    """The durable UTC daily reservation has reached its configured ceiling."""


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
    if sender is request_batch_openai or (sender is None and config.translation_backend == "openai"):
        payload = _openai_payload(batch, config)
        input_tokens = len(json.dumps(payload, ensure_ascii=False).encode())
        return _openai_cost(input_tokens, 0, payload["max_tokens"], config)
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


def _openai_cost(prompt, cached, completion, config):
    return ((prompt - cached) * config.openai_input_usd_per_million
            + cached * config.openai_cache_hit_usd_per_million
            + completion * config.openai_output_usd_per_million) / 1_000_000


def budgeted_request(batch, key, sender=None):
    sender = sender or {
        "deepseek": request_batch, "haiku": request_batch_haiku, "openai": request_batch_openai,
    }[settings().translation_backend]
    cost = request_cost(batch, sender)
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
            actual = anthropic_cost(input_count, cache_write, cache_read, output_count, config)
        elif sender is request_batch_openai or usage.get("provider") == "openai":
            prompt, completion = usage.get("prompt_tokens"), usage.get("completion_tokens")
            if type(prompt) is not int or type(completion) is not int or min(prompt, completion) < 0:
                return
            cached = _openai_cached_tokens(usage)
            if type(cached) is not int or not 0 <= cached <= prompt:
                cached = 0
            actual = _openai_cost(prompt, cached, completion, config)
        elif "cost_usd" in usage:
            actual = usage["cost_usd"]
            if type(actual) not in {int, float} or actual < 0 or not math.isfinite(actual):
                return
        else:
            prompt, completion = usage.get("prompt_tokens"), usage.get("completion_tokens")
            if type(prompt) is not int or type(completion) is not int or min(prompt, completion) < 0:
                return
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
        with Session(engine()) as db:
            db.execute(text("SELECT pg_advisory_xact_lock(:key)"), {"key": LOCK + 1})
            budget = db.get(TranslationBudget, day)
            budget.reserved_usd = max(0, budget.reserved_usd + actual - cost)
            db.commit()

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
        if len(glossary) == 35:
            break
    return {"register_and_tone": tone.strip()[:400], "glossary": glossary}


class TranslatedBlocks(list):
    """List of translated blocks carrying harness stage metadata."""

    def __init__(self, items, *, prepass_ok: bool = False):
        super().__init__(items)
        self.prepass_ok = prepass_ok


_SECRET_LOG_PATTERN = re.compile(
    r"(?:Bearer\s+\S+|sk-[A-Za-z0-9_-]+|https?://\S+|"
    r"(?:api[_-]?key|token|password|secret)\s*[:=]\s*\S+)",
    re.I,
)


def _sanitize_error_text(value: str, limit: int = 200) -> str:
    cleaned = _SECRET_LOG_PATTERN.sub("[REDACTED]", value)
    return " ".join(cleaned.split())[:limit]


def _format_error_for_log(exc: Exception) -> tuple[int | None, str]:
    status_code = exc.code if isinstance(exc, HTTPError) else None
    parts = []
    if isinstance(exc, HTTPError):
        if exc.reason:
            parts.append(str(exc.reason))
        try:
            if getattr(exc, "fp", None) is not None:
                body = exc.read(1024).decode("utf-8", errors="replace")
                if body:
                    try:
                        parsed = json.loads(body)
                        err = parsed.get("error") if isinstance(parsed, dict) else None
                        if isinstance(err, dict):
                            summary = " ".join(
                                str(err[k]) for k in ("type", "code", "message") if err.get(k)
                            )
                            parts.append(summary or body)
                        elif isinstance(parsed, dict) and parsed.get("message"):
                            parts.append(str(parsed["message"]))
                        else:
                            parts.append(body)
                    except ValueError:
                        parts.append(body)
        except Exception:
            pass
    elif isinstance(exc, URLError):
        parts.append(str(exc.reason))
    else:
        parts.append(str(exc))
    return status_code, _sanitize_error_text("; ".join(p for p in parts if p))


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


def _translate_document_batch(batch, key, sender, targets, previous_zh):
    """Validate a batch atomically and split rejected batches down to individual blocks."""
    request = [
        {**row, "previous_zh": previous_zh,
         "previous_context": row["previous_context"] + "\nPrevious Chinese: " + previous_zh}
        for row in batch
    ]
    for attempt in range(3):
        try:
            values = validate(sender(request, key), batch)
            for row in batch:
                validate_markers(row["source_text"], values[row["index"]])
        except BudgetExceeded:
            raise
        except Exception:
            if attempt < 2:
                time.sleep(attempt + 1)
            continue
        for row in batch:
            index = row["index"]
            _store_translation(targets[index], values[index])
        return " ".join(targets[row["index"]]["translated_text"] for row in batch)[-800:]
    if len(batch) == 1:
        return previous_zh
    middle = len(batch) // 2
    previous_zh = _translate_document_batch(batch[:middle], key, sender, targets, previous_zh)
    return _translate_document_batch(batch[middle:], key, sender, targets, previous_zh)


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
    for rows in _document_batches(fragments, max_chars, 30):
        batch = [{**source, **context} for source in _marked_source_rows(rows)]
        previous_zh = _translate_document_batch(batch, key, sender, targets, previous_zh)
        if any("translated_marked" not in fragment for fragment in rows):
            return original_previous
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
        return original_previous
    _store_translation(row, merged)
    return row["translated_text"][-800:]


def _reflect_document(blocks, key, sender, article_brief):
    patches = {}
    for shard in _document_batches(blocks, 6000, 35):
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
            status_code, detail = _format_error_for_log(exc)
            log.warning(
                "translation_reflection_failed error_type=%s http_status=%s detail=%s",
                type(exc).__name__, status_code, detail,
            )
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


def translate_document(
    blocks, key, title, sender=None, *, feed_name: str = "",
    enable_prepass: bool | None = None, enable_reflect: bool | None = None,
):
    config = settings()
    harness_active = (
        sender in (None, budgeted_request, limited_request)
        and (config.translation_backend == "openai"
             or (config.translation_backend == "haiku" and config.haiku_transport == "api"))
    )
    sender = sender or budgeted_request
    # A fuse trip from an earlier run must not stick to the cached blocks forever.
    result = [{k: v for k, v in row.items() if k != "budget_exhausted"} for row in blocks]
    if not result:
        return TranslatedBlocks(result, prepass_ok=False)
    for row in result:
        if not row.get("translated_marked") and _is_passthrough_source(row.get("source_text", "")):
            _store_translation(row, row["marked_source"])
    if not any(not row.get("translated_marked") for row in result):
        return TranslatedBlocks(result, prepass_ok=False)
    translatable_rows = [row for row in result if not _is_passthrough_source(row.get("source_text", ""))]
    total_chars = sum(len(row["source_text"]) for row in translatable_rows)
    max_chars = config.translation_batch_chars if harness_active else 10000
    doc_batches = list(_document_batches(translatable_rows, max_chars, 30 if harness_active else None))
    if enable_prepass is None:
        enable_prepass = (
            harness_active and config.translation_prepass_enabled
            and total_chars >= config.translation_prepass_min_chars
        )
    if enable_reflect is None:
        enable_reflect = harness_active and (
            config.translation_reflect_mode == "always" or (
                config.translation_reflect_mode == "long" and (
                    total_chars >= config.translation_reflect_min_chars
                    or len(doc_batches) > 1
                )
            )
        )
    targets = {row["index"]: row for row in result}
    article_brief = ""
    prepass_ok = False
    try:
        if enable_prepass:
            try:
                batch = [{
                    "_article_brief": True, "article_title": title, "feed_name": feed_name,
                    "source_text": extract_prepass_excerpt(result),
                }]
                article_brief = render_article_brief(title, feed_name, validate_article_brief(sender(batch, key)))
                prepass_ok = True
            except BudgetExceeded:
                raise
            except Exception as exc:
                status_code, detail = _format_error_for_log(exc)
                log.warning(
                    "translation_prepass_failed error_type=%s http_status=%s detail=%s",
                    type(exc).__name__, status_code, detail,
                )
        first_pending = next(
            (index for index, row in enumerate(result) if not row.get("translated_marked")), len(result),
        )
        completed = result[:first_pending]
        pending = (row for row in result[first_pending:] if not row.get("translated_marked"))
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
                previous_zh = _translate_document_batch(batch, key, sender, targets, previous_zh)
            previous_source = " ".join(row["source_text"] for row in rows)[-1500:]
    except BudgetExceeded:
        for row in result:
            row["budget_exhausted"] = True
        return TranslatedBlocks(result, prepass_ok=prepass_ok)
    if enable_reflect and translatable_rows and all(row.get("translated_marked") for row in result):
        _reflect_document(translatable_rows, key, sender, article_brief or _article_tags(title, feed_name))
    return TranslatedBlocks(result, prepass_ok=prepass_ok)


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
            "translation": {"lang": cached["lang"], "status": cached["status"],
                            "model": cached.get("model"), "blocks": legacy}}


def _resume_blocks(blocks, cached):
    # A partial translation from an older parser may still contain TeX in model slots.
    previous = cached.get("blocks") or []
    if [r["marked_source"] for r in blocks] == [r.get("marked_source") for r in previous]:
        return previous
    return blocks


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
                        blocks = _resume_blocks(blocks, cached)
                    run = db.get(TranslationRun, run_id)
                    if run is None:
                        run = TranslationRun(id=run_id, articles=0)
                        db.add(run)
                    if limit and run.articles >= limit:
                        if cached.get("fingerprint") != fingerprint:
                            article.translation = {
                                "fingerprint": fingerprint, "lang": "zh-CN",
                                "status": "pending", "model": active_translation_model(),
                                "blocks": blocks,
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
                    article.translation = {
                        "fingerprint": fingerprint, "lang": "zh-CN", "status": "pending",
                        "model": active_translation_model(), "blocks": blocks,
                    }
                    db.commit()  # Persist pending state; each provider request reserves spend separately.
                    feed = db.get(Feed, article.feed_id)
                    raw_translated = translate_document(
                        blocks, key, article.title, feed_name=(feed.title or "") if feed else "",
                    )
                    prepass_ok = bool(getattr(raw_translated, "prepass_ok", False))
                    translated = space_zh_translation({"blocks": raw_translated})["blocks"]
                    db.expire_all()
                    article = db.get(Article, ident)
                    if article and dom_fingerprint(article.content_html) == fingerprint:
                        state = settled_status(translated)
                        article.title_zh = space_zh_text(article.title_zh)
                        article.content_html_zh = (space_zh_html(render(article.content_html, translated))
                                                   if state == "done" else None)
                        article.translation = {
                            "fingerprint": fingerprint, "lang": "zh-CN", "status": state,
                            "model": active_translation_model(), "prepass_ok": prepass_ok,
                            "blocks": translated,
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
        raise ValueError(f"Translation credentials unavailable for {settings().translation_backend}")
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
            blocks = _resume_blocks(blocks, cached)
        article.translation = {"fingerprint": fingerprint, "lang": "zh-CN",
                               "status": "pending", "model": active_translation_model(),
                               "blocks": blocks}
        db.commit()
    raw_translated = translate_document(
        blocks, key, title, sender, feed_name=feed_name,
    )
    prepass_ok = bool(getattr(raw_translated, "prepass_ok", False))
    translated = space_zh_translation({"blocks": raw_translated})["blocks"]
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
                               "status": state, "model": active_translation_model(),
                               "prepass_ok": prepass_ok, "blocks": translated}
        db.commit()
        return state


def _restore_redo_backup(ident, backup_file):
    old = json.loads(backup_file.read_text())
    with Session(engine()) as db:
        article = db.get(Article, ident)
        article.content_html_zh = old["content_html_zh"]
        article.title_zh = old["title_zh"]
        article.summary_zh = old["summary_zh"]
        article.translation = old["translation"]
        db.commit()


def redo(idents, backup_dir, *, redo_title: bool = False, redo_summary: bool = False):
    """Back up the current translation, clear it, and translate again with the configured backend."""
    key = credentials()
    if not key:
        raise RuntimeError("translation credentials unavailable")
    folder = Path(backup_dir)
    folder.mkdir(parents=True, exist_ok=True)
    results = {}
    for ident in idents:
        backup_file = folder / f"{ident}.json"
        with Session(engine()) as db:
            article = db.get(Article, ident)
            if article.content_type == COLUMN_LESSON_CONTENT_TYPE:
                results[ident] = "skipped"
                continue
            backup_file.write_text(json.dumps(
                {"content_html_zh": article.content_html_zh, "title_zh": article.title_zh,
                 "summary_zh": article.summary_zh, "translation": article.translation},
                ensure_ascii=False))
            article.translation = None
            if redo_title:
                article.title_zh = None
            if redo_summary:
                article.summary_zh = None
            db.commit()
        try:
            state = translate_one(ident, key)
            if state == "done" and redo_summary:
                summary_state = ensure_summary(ident, key)
                if summary_state != "done":
                    state = summary_state
        except Exception:
            _restore_redo_backup(ident, backup_file)
            raise
        results[ident] = state
        if state != "done":  # never leave a published article without its old translation
            _restore_redo_backup(ident, backup_file)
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
