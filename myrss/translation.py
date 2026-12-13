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
from http.client import IncompleteRead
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
from myrss.translation_dom import (
    MARKER,
    StructureValidationError,
    prepare,
    render,
    validate_markers,
)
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
    INLINE_RECOVERY_PROMPT,
    INLINE_RECOVERY_TOOL_SCHEMA,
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
        except (BudgetExceeded, ProviderRefusal):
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
        except (BudgetExceeded, ProviderRefusal):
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
    if batch and batch[0].get("_inline_recovery"):
        return batch[0]["recovery_context"]
    if batch and batch[0].get("_summary_batch"):
        return {"summaries": [{"index": b["index"], "summary": b["source_text"]} for b in batch]}
    if batch and batch[0].get("_title_batch"):
        return {"titles": [{"index": b["index"], "title": b["source_text"]} for b in batch]}
    data = {"blocks": [
        {"index": b["index"], "source_text": b["source_text"],
         **({"linked_slots": b["linked_slots"]} if b.get("linked_slots") else {})}
        for b in batch
    ]}
    if batch and "article_title" in batch[0]:
        data.update(article_title=batch[0]["article_title"],
                    previous_context=batch[0].get("previous_context", ""),
                    previous_zh=batch[0].get("previous_zh", ""))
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


_ANTHROPIC_TASKS = {
    "_article_brief": (PREPASS_SYSTEM_PROMPT, PREPASS_TOOL_SCHEMA, 4096, "translation_thinking_effort"),
    "_review_patch": (REFLECT_SYSTEM_PROMPT, REFLECT_TOOL_SCHEMA, 8192, "translation_thinking_effort"),
    "_inline_recovery": (
        INLINE_RECOVERY_PROMPT, INLINE_RECOVERY_TOOL_SCHEMA, 8192, "translation_thinking_effort",
    ),
    "_title_batch": (TITLE_PROMPT, TITLE_TOOL_SCHEMA, 4096, None),
    "_summary_batch": (SUMMARY_PROMPT, SUMMARY_TOOL_SCHEMA, 4096, None),
    "_ai_summary": (AI_SUMMARY_PROMPT, AI_SUMMARY_TOOL_SCHEMA, 4096, "translation_thinking_effort"),
    "_github_digest": (
        HAIKU_PREAMBLE + GITHUB_DIGEST_PROMPT, GITHUB_DIGEST_TOOL_SCHEMA, 8192, "translation_thinking_effort",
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
    elif task == "_inline_recovery":
        user_text = json.dumps(first["recovery_context"], ensure_ascii=False)
        if brief := first.get("article_brief"):
            return [
                {"type": "text", "text": brief, "cache_control": {"type": "ephemeral"}},
                {"type": "text", "text": user_text},
            ]
    elif task == "_body":
        previous = first.get("previous_zh", "")
        previous_source = first.get("previous_context", "")
        previous_context_block = (
            f"<previous_source>\n{escape(previous_source, quote=False)}\n</previous_source>\n"
            if previous_source else ""
        )
        if previous:
            previous_context_block += f"<previous_zh>\n{escape(previous, quote=False)}\n</previous_zh>\n"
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
        raise ProviderResponseError("Anthropic credentials are unavailable")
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
        try:
            value = json.loads(response.read(2_000_000))
        except (IncompleteRead, json.JSONDecodeError, UnicodeDecodeError) as exc:
            raise MalformedProviderResponse("invalid provider response") from exc
    if not isinstance(value, dict):
        raise MalformedProviderResponse("invalid provider envelope")
    if usage_callback and isinstance(value.get("usage"), dict):
        usage_callback({**value["usage"], "provider": "anthropic"})
    stop_reason = value.get("stop_reason")
    if stop_reason == "refusal":
        raise ProviderRefusal("provider refusal")
    if stop_reason == "max_tokens":
        raise TruncatedProviderResponse("provider output token limit reached")
    content = value.get("content")
    if isinstance(content, list):
        for block in content:
            if not isinstance(block, dict) or block.get("type") != "tool_use":
                continue
            if block.get("name") != payload["tool_choice"]["name"]:
                continue
            if isinstance(block.get("input"), dict):
                return block["input"]
            raise MalformedProviderResponse("invalid provider tool input")
    raise MalformedProviderResponse("invalid provider tool envelope")


def _request_batch_haiku_cli(batch, key, usage_callback=None):
    config = settings()
    try:
        process = subprocess.run(
            [config.claude_executable, "-p", "--model", config.claude_model, "--tools", "",
             "--no-session-persistence", "--output-format", "json",
             "--system-prompt", (
                 AI_SUMMARY_PROMPT if batch and batch[0].get("_ai_summary") else
                 HAIKU_PREAMBLE + GITHUB_DIGEST_PROMPT if batch and batch[0].get("_github_digest") else
                 INLINE_RECOVERY_PROMPT if batch and batch[0].get("_inline_recovery") else
                 SUMMARY_PROMPT if batch and batch[0].get("_summary_batch") else
                 TITLE_PROMPT if batch and batch[0].get("_title_batch") else HAIKU_PREAMBLE + SYSTEM_PROMPT)],
            input=json.dumps(request_data(batch), ensure_ascii=False),
            capture_output=True, text=True, timeout=300, check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise ProviderTimeout("CLI timeout") from exc
    if process.returncode:
        raise ProviderResponseError("claude failed")
    try:
        value = json.loads(process.stdout)
    except json.JSONDecodeError as exc:
        raise MalformedProviderResponse("invalid CLI response") from exc
    if not isinstance(value, dict):
        raise MalformedProviderResponse("invalid CLI envelope")
    if usage_callback:
        usage_callback({"cost_usd": value.get("total_cost_usd")})
    stop_reason = value.get("stop_reason")
    if stop_reason == "refusal":
        raise ProviderRefusal("CLI refusal")
    if stop_reason == "max_tokens":
        raise TruncatedProviderResponse("CLI output token limit reached")
    if value.get("is_error"):
        raise ProviderResponseError("CLI failed")
    result = value.get("result")
    if stop_reason not in ("end_turn", None) or not isinstance(result, str):
        raise MalformedProviderResponse("invalid CLI result envelope")
    text_ = re.sub(r"^```(?:json)?\s*|\s*```$", "", result.strip())
    try:
        return json.loads(text_)
    except json.JSONDecodeError as exc:
        raise MalformedProviderResponse("invalid CLI response") from exc


SLOT = re.compile(r"\[\[N(\d+)\]\](.*?)\[\[/N\1\]\]", re.S)
NUMBER = re.compile(r"\d+(?:[.,]\d+)*")


def _normalized_numbers(value):
    # Separate marker boundaries so removing them never splices adjacent numbers together.
    return sorted(
        (number.lstrip("0") or "0") if number.isdigit() else number
        for number in NUMBER.findall(MARKER.sub(" ", value))
    )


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


def validate(value, batch):
    if not isinstance(value, dict) or set(value) != {"blocks"}:
        raise ValueError("invalid envelope")
    rows = value["blocks"]
    if not isinstance(rows, list) or len(rows) != len(batch):
        raise ValueError("missing blocks")
    result = {}
    for row in rows:
        # Extra keys (the model sometimes echoes source_text) are harmless; missing ones are not.
        if not isinstance(row, dict) or not {"index", "translated_text"} <= set(row):
            raise ValueError("invalid block")
        index, translated = row["index"], row["translated_text"]
        source_row = next((b for b in batch if b["index"] == index), {})
        linked_slots = source_row.get("linked_slots", ())
        if isinstance(translated, str) and not linked_slots:
            translated = absorb_outside(translated)
        if (type(index) is not int or index in result or not isinstance(translated, str)
                or not translated.strip() or len(translated) > 16000
                or re.search(r"<[^>]+>", translated)):
            raise ValueError("invalid translation")
        source = source_row.get("marked_source", source_row.get("source_text", ""))
        if _normalized_numbers(source) != _normalized_numbers(translated):
            raise ValueError("block numbers changed")
        if linked_slots:
            source_slots = {int(slot): value for slot, value in SLOT.findall(source)}
            translated_slots = validate_markers(source, translated, linked_slots)
            for slot in linked_slots:
                if slot not in source_slots:
                    raise ValueError("link label slot missing")
                if _normalized_numbers(source_slots[slot]) != _normalized_numbers(translated_slots[slot]):
                    raise ValueError("link label numbers changed")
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
        unchanged_label = (len(bare.split()) <= 10 and title_case
                           and not re.search(r"[.!?]\s+\S", label))
        if not CJK.search(translated) and not unchanged_label:
            raise ValueError("translation is not Chinese")
        prose = MARKER.sub("", translated)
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


class BudgetExceeded(Exception):
    """The durable UTC daily reservation has reached its configured ceiling."""


class ProviderResponseError(ValueError):
    """The provider rejected the request or otherwise cannot continue."""


class ProviderRefusal(ProviderResponseError):
    """The provider explicitly declined the request."""


class MalformedProviderResponse(ProviderResponseError):
    """The provider returned an unusable envelope that can be retried."""


class TruncatedProviderResponse(ProviderResponseError):
    """The provider reached its output limit. Try a smaller batch."""


class ProviderTimeout(ProviderResponseError):
    """The CLI provider did not return within the dispatch timeout."""


def request_cost(batch, sender=None):
    config = settings()
    if config.haiku_transport == "api" and (
        sender is request_batch_haiku or (sender is None and config.translation_backend == "haiku")
    ):
        payload = _anthropic_payload(batch, config)
        input_tokens = len(json.dumps(payload, ensure_ascii=False).encode())
        return (input_tokens * config.anthropic_input_usd_per_million
                + payload["max_tokens"] * config.anthropic_output_usd_per_million) / 1_000_000
    # UTF-8 bytes upper-bound input tokens, plus room for system prompt/envelope.
    input_tokens = len(json.dumps(request_data(batch), ensure_ascii=False).encode()) + 3000
    return (input_tokens * config.translation_input_usd_per_million
            + 8192 * config.translation_output_usd_per_million) / 1_000_000


def budgeted_request(batch, key, sender=None):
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
            actual = (input_count * config.anthropic_input_usd_per_million
                      + cache_write * config.anthropic_cache_write_usd_per_million
                      + cache_read * config.anthropic_cache_read_usd_per_million
                      + output_count * config.anthropic_output_usd_per_million) / 1_000_000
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
    return [
        {"index": row["index"], "source_text": row["marked_source"],
         **({"linked_slots": row["linked_slots"]} if row.get("linked_slots") else {})}
        for row in blocks
    ]


def _resume_blocks(source, saved):
    # Older checkpoints predate link metadata. Reuse the current source DOM's slot IDs.
    links = {row["index"]: row["linked_slots"] for row in source}
    return [{**row, "linked_slots": links[row["index"]]} for row in saved]


def _store_translation(row, translated):
    row["translated_marked"] = translated
    row["translated_text"] = space_zh_text(MARKER.sub("", translated))


def _body_response_rows(value, batch):
    """Validate the provider envelope and basic row types without content guards."""
    if not isinstance(value, dict) or set(value) != {"blocks"}:
        raise MalformedProviderResponse("invalid body envelope")
    rows = value["blocks"]
    if not isinstance(rows, list) or len(rows) != len(batch):
        raise MalformedProviderResponse("missing body blocks")
    expected = {row["index"] for row in batch}
    result = {}
    for row in rows:
        if not isinstance(row, dict) or not {"index", "translated_text"} <= set(row):
            raise MalformedProviderResponse("invalid body block")
        index, translated = row["index"], row["translated_text"]
        if (type(index) is not int or index not in expected or index in result
                or not isinstance(translated, str) or not translated.strip()
                or len(translated) > 16000 or re.search(r"<[^>]+>", translated)):
            raise MalformedProviderResponse("invalid body translation")
        result[index] = translated
    if set(result) != expected:
        raise MalformedProviderResponse("body indices mismatch")
    return result


def _recovery_slots(row):
    linked_slots = set(row.get("linked_slots", ()))
    return [
        {"slot_id": int(match[1]), "source_text": match[2],
         "linked": int(match[1]) in linked_slots}
        for match in SLOT.finditer(row["source_text"])
    ]


def _recover_inline_batch(batch, drafts, key, sender, previous_zh, recovery_budget):
    """Translate complete paragraphs into plain slot rows, then rebuild markers locally."""
    targets = {}
    paragraphs = []
    for row in batch:
        source_slots = _recovery_slots(row)
        if not source_slots:
            continue
        index = row["index"]
        targets[index] = (row, source_slots)
        paragraphs.append({
            "index": index,
            "article_title": row.get("article_title", ""),
            "feed_name": row.get("feed_name", ""),
            "previous_source": row.get("_recovery_previous_source", "")[-500:],
            "previous_zh": previous_zh[-500:],
            "next_source": row.get("_recovery_next_source", "")[:500],
            "paragraph": MARKER.sub("", row["source_text"]),
            "source_slots": source_slots,
            "damaged_draft": re.sub(r"\[\[/?N\d+\]\]", "", drafts[index])[:3000],
        })
    if not paragraphs:
        return {}
    first = batch[0]
    request = [{
        "_inline_recovery": True,
        "article_brief": first.get("article_brief", ""),
        "recovery_context": {"article_brief": first.get("article_brief", ""),
                             "paragraphs": paragraphs},
        "_translation_attempt_state": recovery_budget,
    }]
    response = sender(request, key)
    if not isinstance(response, dict) or set(response) != {"translations"}:
        return {}
    translations = response["translations"]
    if not isinstance(translations, list):
        return {}
    expected_indices = set(targets)
    actual_indices = [row.get("index") if isinstance(row, dict) else None for row in translations]
    if (any(type(index) is not int or index not in expected_indices for index in actual_indices)
            or actual_indices != sorted(set(actual_indices))):
        return {}
    recovered = {}
    for actual in translations:
        index = actual.get("index")
        row, source_slots = targets[index]
        slots = actual.get("slots")
        if (set(actual) != {"index", "slots"} or not isinstance(slots, list)
                or len(slots) != len(source_slots)):
            continue
        marked_parts = []
        for expected, slot in zip(source_slots, slots, strict=True):
            if (not isinstance(slot, dict) or set(slot) != {"slot_id", "translated_text"}
                    or type(slot["slot_id"]) is not int
                    or slot["slot_id"] != expected["slot_id"]
                    or not isinstance(slot["translated_text"], str)):
                marked_parts = []
                break
            translated = slot["translated_text"].strip()
            if (not translated or len(translated) > 8000
                    or re.search(r"<[^>]+>|\[\[", translated)):
                marked_parts = []
                break
            slot_id = expected["slot_id"]
            marked_parts.append(f"[[N{slot_id}]]{translated}[[/N{slot_id}]]")
        if not marked_parts:
            continue
        marked = "".join(marked_parts)
        try:
            validated = validate(
                {"blocks": [{"index": index, "translated_text": marked}]}, [row],
            )[index]
            validate_markers(row["source_text"], validated)
        except ValueError:
            continue
        recovered[index] = validated
    return recovered


def _review_marker_slots(batch, key, sender, drafts):
    """Preserve the existing non-Haiku marker review path."""
    review = [{
        "_review_patch": True,
        "article_brief": batch[0].get("article_brief", "") or _article_tags(
            batch[0].get("article_title", ""), batch[0].get("feed_name", ""),
        ),
        "source_blocks": [
            {"index": row["index"], "source_text": row["source_text"],
             **({"linked_slots": row["linked_slots"]} if row.get("linked_slots") else {})}
            for row in batch
        ],
        "draft_blocks": [
            {"index": row["index"], "translated_text": drafts[row["index"]]}
            for row in batch
        ],
    }]
    response = sender(review, key)
    if not isinstance(response, dict) or not isinstance(response.get("patches"), list):
        raise ValueError("invalid marker repair response")
    targets = {row["index"]: row for row in batch}
    repaired = {}
    for patch in response["patches"]:
        if not isinstance(patch, dict):
            continue
        index, revised = patch.get("index"), patch.get("revised_text")
        if type(index) is not int or index not in targets or not isinstance(revised, str):
            continue
        try:
            value = validate({"blocks": [{"index": index, "translated_text": revised}]},
                             [targets[index]])[index]
            validate_markers(targets[index]["source_text"], value)
        except ValueError:
            continue
        repaired[index] = value
    return repaired


def _translate_document_batch_legacy(batch, key, sender, targets, previous_zh):
    """Retain the existing non-Haiku batch validation and retry behavior."""
    request = [
        {**row, "previous_zh": previous_zh}
        for row in batch
    ]
    repair_attempted = False
    for attempt in range(3):
        try:
            values = validate(sender(request, key), batch)
            invalid_markers = []
            for row in batch:
                try:
                    validate_markers(row["source_text"], values[row["index"]])
                except ValueError:
                    invalid_markers.append(row["index"])
            repaired = {}
            if invalid_markers and not repair_attempted:
                repair_attempted = True
                repaired = _review_marker_slots(batch, key, sender, values)
                for index in invalid_markers:
                    if index in repaired:
                        values[index] = repaired[index]
            if any(index not in repaired for index in invalid_markers):
                raise ValueError("marker repair incomplete")
        except BudgetExceeded:
            raise
        except HTTPError as exc:
            if 400 <= exc.code < 500 and exc.code not in {408, 409, 425, 429}:
                raise
            if attempt < 2:
                time.sleep(attempt + 1)
                continue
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
    previous_zh = _translate_document_batch_legacy(batch[:middle], key, sender, targets, previous_zh)
    return _translate_document_batch_legacy(batch[middle:], key, sender, targets, previous_zh)


TRANSIENT_HTTP_STATUSES = {408, 409, 425, 429, 500, 502, 503, 504, 529}
SPLITTABLE_HTTP_STATUSES = {408, 500, 504}


def _translate_document_batch_haiku(batch, key, sender, targets, previous_zh, recovery_budget,
                                    retry_provider_failures):
    quality_batch = batch
    recovery_attempted = False
    for attempt in range(3):
        request = [{**row, "previous_zh": previous_zh,
                    "_translation_attempt_state": recovery_budget} for row in quality_batch]
        try:
            raw = sender(request, key)
            drafts = _body_response_rows(raw, quality_batch)
        except TruncatedProviderResponse:
            break
        except (URLError, TimeoutError, ConnectionResetError, ProviderTimeout) as exc:
            recovery_budget["provider_failure_seen"] = True
            if isinstance(exc, HTTPError) and exc.code not in TRANSIENT_HTTP_STATUSES:
                raise
            if retry_provider_failures and attempt < 2:
                time.sleep(attempt + 1)
                continue
            # One bisection per document for failures that can depend on request size.
            # An outage or rate limit must not multiply transport retries across a batch tree.
            splittable = (
                isinstance(exc, (TimeoutError, ProviderTimeout))
                or (isinstance(exc, HTTPError) and exc.code in SPLITTABLE_HTTP_STATUSES)
                or (isinstance(exc, URLError) and isinstance(exc.reason, TimeoutError))
            )
            if splittable and len(quality_batch) > 1 and not recovery_budget["transport_split_used"]:
                recovery_budget["transport_split_used"] = True
                break
            raise
        except MalformedProviderResponse:
            if attempt < 2:
                time.sleep(attempt + 1)
                continue
            break

        structural_rows, quality_rows = [], []
        valid_values = {}
        for row in quality_batch:
            index = row["index"]
            draft = drafts[index]
            try:
                validate_markers(row["source_text"], draft, row.get("linked_slots", ()))
            except StructureValidationError:
                structural_rows.append(row)
                continue
            try:
                valid_values[index] = validate(
                    {"blocks": [{"index": index, "translated_text": draft}]}, [row],
                )[index]
            except ValueError:
                quality_rows.append(row)
        for index, translated in valid_values.items():
            _store_translation(targets[index], translated)

        recovered = {}
        if (structural_rows and not recovery_attempted and recovery_budget["remaining"] > 0
                and not recovery_budget["provider_failure_seen"]):
            recovery_attempted = True
            recovery_budget["remaining"] -= 1
            try:
                recovered = _recover_inline_batch(
                    structural_rows, drafts, key, sender, previous_zh, recovery_budget,
                )
            except (MalformedProviderResponse, TruncatedProviderResponse):
                recovered = {}
            for index, translated in recovered.items():
                _store_translation(targets[index], translated)

        unresolved = {row["index"] for row in quality_rows}
        unresolved.update(row["index"] for row in structural_rows if row["index"] not in recovered)
        quality_batch = [row for row in quality_batch if row["index"] in unresolved]
        if not quality_batch:
            return _translated_context(batch, targets, previous_zh)
        if attempt == 2:
            break

    if len(quality_batch) > 1:
        middle = len(quality_batch) // 2
        earlier_zh = _translate_document_batch_haiku(
            quality_batch[:middle], key, sender, targets, previous_zh,
            recovery_budget, retry_provider_failures,
        )
        _translate_document_batch_haiku(
            quality_batch[middle:], key, sender, targets, earlier_zh,
            recovery_budget, retry_provider_failures,
        )
    return _translated_context(batch, targets, previous_zh)


def _translated_context(batch, targets, previous_zh):
    translated = [targets[row["index"]]["translated_text"] for row in batch
                  if targets[row["index"]].get("translated_text")]
    return " ".join(translated)[-800:] if translated else previous_zh


def _translate_document_batch(batch, key, sender, targets, previous_zh, recovery_budget,
                              retry_provider_failures):
    if recovery_budget["enabled"]:
        return _translate_document_batch_haiku(
            batch, key, sender, targets, previous_zh, recovery_budget,
            retry_provider_failures,
        )
    return _translate_document_batch_legacy(batch, key, sender, targets, previous_zh)


def _split_marked_block(marked, max_chars, linked_slots=()):
    """Keep original slot IDs while splitting source text into request-sized fragments."""
    fragments = []
    linked_slots = set(linked_slots)
    for ident, text_ in SLOT.findall(marked):
        opening, closing = f"[[N{ident}]]", f"[[/N{ident}]]"
        capacity = max_chars - len(opening) - len(closing)
        while len(text_) > capacity:
            spaces = list(re.finditer(r"\s+", text_[:capacity]))
            end = spaces[-1].end() if spaces and spaces[-1].end() >= capacity // 2 else capacity
            fragment = {"index": len(fragments), "marked_source": opening + text_[:end] + closing}
            if int(ident) in linked_slots:
                fragment["linked_slots"] = [int(ident)]
            fragments.append(fragment)
            text_ = text_[end:]
        if text_:
            fragment = {"index": len(fragments), "marked_source": opening + text_ + closing}
            if int(ident) in linked_slots:
                fragment["linked_slots"] = [int(ident)]
            fragments.append(fragment)
    return fragments


def _translate_oversized_block(row, key, sender, max_chars, context, previous_zh,
                              recovery_budget, retry_provider_failures):
    fragments = _split_marked_block(
        row["marked_source"], max_chars, row.get("linked_slots", ()),
    )
    targets = {fragment["index"]: fragment for fragment in fragments}
    original_previous = previous_zh
    for rows in _document_batches(fragments, max_chars, 30):
        batch = [{**source, **context} for source in _marked_source_rows(rows)]
        previous_zh = _translate_document_batch(
            batch, key, sender, targets, previous_zh, recovery_budget,
            retry_provider_failures,
        )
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


def translate_document(
    blocks, key, title, sender=None, *, feed_name: str = "",
    enable_prepass: bool | None = None, enable_reflect: bool | None = None,
):
    config = settings()
    harness_active = (
        sender in (None, budgeted_request, limited_request)
        and config.translation_backend == "haiku" and config.haiku_transport == "api"
    )
    sender = sender or budgeted_request
    retry_provider_failures = sender is not limited_request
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
    recovery_budget = {
        "remaining": min(8, max(1, math.ceil(len(result) * 0.05))),
        "provider_failure_seen": False,
        "transport_split_used": False,
        "enabled": config.translation_backend == "haiku",
    }
    article_brief = ""
    try:
        if enable_prepass:
            try:
                batch = [{
                    "_article_brief": True, "article_title": title, "feed_name": feed_name,
                    "source_text": extract_prepass_excerpt(result),
                    "_translation_attempt_state": recovery_budget,
                }]
                article_brief = render_article_brief(title, feed_name, validate_article_brief(sender(batch, key)))
            except (BudgetExceeded, ProviderRefusal):
                raise
            except HTTPError as exc:
                if exc.code not in TRANSIENT_HTTP_STATUSES:
                    raise
                recovery_budget["provider_failure_seen"] = True
                log.warning("translation_prepass_failed status=%s", exc.code)
            except (URLError, TimeoutError, ConnectionResetError, ProviderTimeout) as exc:
                recovery_budget["provider_failure_seen"] = True
                log.warning("translation_prepass_failed error_type=%s", type(exc).__name__)
            except Exception as exc:
                log.warning("translation_prepass_failed error_type=%s", type(exc).__name__)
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
        positions = {row["index"]: index for index, row in enumerate(result)}
        for rows in _document_batches(pending, max_chars, 30 if harness_active else None):
            context = {"article_title": title, "feed_name": feed_name, "article_brief": article_brief,
                       "previous_context": previous_source}
            recovery_neighbors = {}
            for row in rows:
                position = positions[row["index"]]
                recovery_neighbors[row["index"]] = {
                    "_recovery_previous_source": (
                        result[position - 1]["source_text"][-500:] if position > 0 else ""
                    ),
                    "_recovery_next_source": (
                        result[position + 1]["source_text"][:500]
                        if position + 1 < len(result) else ""
                    ),
                }
            if harness_active and len(rows[0]["marked_source"]) > max_chars:
                previous_zh = _translate_oversized_block(
                    rows[0], key, sender,
                    max_chars,
                    {**context, **recovery_neighbors[rows[0]["index"]]},
                    previous_zh, recovery_budget,
                    retry_provider_failures,
                )
            else:
                batch = [
                    {**source, **context, **recovery_neighbors[source["index"]]}
                    for source in _marked_source_rows(rows)
                ]
                previous_zh = _translate_document_batch(
                    batch, key, sender, targets, previous_zh, recovery_budget,
                    retry_provider_failures,
                )
            previous_source = " ".join(row["source_text"] for row in rows)[-1500:]
    except BudgetExceeded:
        for row in result:
            row["budget_exhausted"] = True
        return result
    except HTTPError as exc:
        if 400 <= exc.code < 500 and exc.code not in {408, 409, 425, 429}:
            log.warning("translation_request_rejected status=%s", exc.code)
        else:
            log.warning("translation_request_unavailable status=%s", exc.code)
        return result
    except ProviderRefusal:
        log.warning("translation_request_refused")
        return result
    except (URLError, TimeoutError, ConnectionResetError, ProviderResponseError) as exc:
        log.warning("translation_request_unavailable error_type=%s", type(exc).__name__)
        return result
    if enable_reflect and all(row.get("translated_marked") for row in result):
        _reflect_document(result, key, sender, article_brief or _article_tags(title, feed_name))
    return result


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
                        blocks = _resume_blocks(blocks, cached["blocks"])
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
                    article.translation = {
                        "fingerprint": fingerprint, "lang": "zh-CN", "status": "pending",
                        "blocks": blocks,
                    }
                    db.commit()  # Persist pending state; each provider request reserves spend separately.
                    feed = db.get(Feed, article.feed_id)
                    translated = space_zh_translation({"blocks": translate_document(
                        blocks, key, article.title, feed_name=(feed.title or "") if feed else "",
                    )})["blocks"]
                    db.expire_all()
                    article = db.get(Article, ident)
                    if article and dom_fingerprint(article.content_html) == fingerprint:
                        state = status(translated)
                        if state == "failed" and any(b.get("budget_exhausted") for b in translated):
                            state = "pending"
                        article.title_zh = space_zh_text(article.title_zh)
                        article.content_html_zh = (space_zh_html(render(article.content_html, translated))
                                                   if state == "done" else None)
                        article.translation = {
                            "fingerprint": fingerprint, "lang": "zh-CN", "status": state,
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
    first = batch[0] if batch else {}
    attempt_state = first.get("_translation_attempt_state")
    max_attempts = 1 if first.get("_inline_recovery") else 6
    for attempt in range(max_attempts):
        try:
            with gate():
                return budgeted_request(batch, key)
        except (URLError, TimeoutError, ConnectionResetError, ProviderTimeout) as exc:
            if isinstance(exc, ProviderTimeout) and not isinstance(attempt_state, dict):
                raise
            if isinstance(attempt_state, dict):
                attempt_state["provider_failure_seen"] = True
            retry = None
            if isinstance(exc, HTTPError):
                retryable = (TRANSIENT_HTTP_STATUSES if isinstance(attempt_state, dict)
                             else {429, 502, 503, 504, 529})
                if exc.code not in retryable:
                    raise
                retry = exc.headers.get("Retry-After") if exc.headers else None
            if attempt == max_attempts - 1:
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
            blocks = _resume_blocks(blocks, cached["blocks"])
        article.translation = {"fingerprint": fingerprint, "lang": "zh-CN",
                               "status": "pending", "blocks": blocks}
        db.commit()
    translated = space_zh_translation({"blocks": translate_document(
        blocks, key, title, sender, feed_name=feed_name,
    )})["blocks"]
    with Session(engine()) as db:
        article = db.get(Article, ident)
        if dom_fingerprint(article.content_html) != fingerprint:
            return "stale"
        state = status(translated)
        if state == "failed" and any(b.get("budget_exhausted") for b in translated):
            state = "pending"
        rendered = None
        if state == "done":
            try:
                rendered = space_zh_html(render(article.content_html, translated))
            except ValueError:
                state = "failed"
        article.content_html_zh = rendered
        article.translation = {"fingerprint": fingerprint, "lang": "zh-CN",
                               "status": state, "blocks": translated}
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
