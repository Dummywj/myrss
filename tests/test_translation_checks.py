import json
import re
import sys
from urllib.error import URLError

import pytest
from lxml import html
from test_translation import BODY, make_article

from myrss import translation as tr
from myrss.config import Settings
from myrss.translation_checks import blocks_report, run_block_checks, run_checks
from myrss.translation_dom import fingerprint, prepare, render

ZH = "研究人员解释了新系统的工作原理，以及这些结果为何重要。"


@pytest.fixture(autouse=True)
def no_sleep(monkeypatch):
    monkeypatch.setattr(tr.time, "sleep", lambda _: None)


def good(batch):
    """Slot-mode answer that keeps every marker and puts Chinese inside."""
    return {"blocks": [{"index": b["index"], "translated_text": tr.SLOT.sub(
        rf"[[N\1]]{ZH}[[/N\1]]", b["source_text"])} for b in batch]}


def checks(issues):
    return {(i.check, i.level) for i in issues}


def test_numbers_changed_is_a_warning_and_does_not_block():
    source = "[[N0]]On March 26 we served 2 billion requests to every customer.[[/N0]]"
    batch = [{"index": 0, "source_text": source}]
    warnings = []
    value = {"blocks": [{"index": 0, "translated_text": "[[N0]]3 月 26 日，我们为每位客户处理了 2 亿次请求。[[/N0]]"}]}
    assert tr.validate(value, batch, warnings)[0]
    assert "numbers_changed" not in {i.check for i in warnings}  # extra digits from a date conversion
    dropped = "[[N0]]我们在三月为每位客户处理了 2 亿次请求。[[/N0]]"
    found = [i for i in run_block_checks(batch[0], dropped) if i.check == "numbers_changed"]
    assert [(i.level, i.detail) for i in found] == [("warning", "missing ['26']")]
    assert all(len(i.detail) <= 80 for i in warnings)
    same = "[[N0]]我们在 March 26 向每位客户提供了 2 billion 次服务请求，效果显著。[[/N0]]"
    assert "numbers_changed" not in {i.check for i in run_block_checks(batch[0], same)}


def test_blocking_checks_and_level_names():
    marked = "[[N0]]We think this is the right tradeoff for most users today.[[/N0]]"
    row = {"index": 3, "source_text": marked, "marked_source": marked}
    assert ("untranslated_prose", "blocking") in checks(
        run_block_checks(row, "[[N0]]我们认为 this is the right tradeoff for most users today[[/N0]]"))
    assert ("chinese_present", "blocking") in checks(run_block_checks(row, marked))
    assert ("structure", "blocking") in checks(run_block_checks(row, "我们认为这是正确的取舍。"))  # markers lost
    assert ("no_invented_html", "blocking") in checks(run_block_checks(row, "[[N0]]我们认为 <b>正确</b>。[[/N0]]"))
    # Plain mode: formatting is relaxed, English prose still blocks.
    plain = run_block_checks(row, "我们认为这是正确的取舍，对大多数用户而言", "plain")
    assert not [i for i in plain if i.level == "blocking"]
    mostly_english = "我们认为 this is the right tradeoff for most users today"
    assert ("untranslated_prose", "blocking") in checks(run_block_checks(row, mostly_english, "plain"))
    assert ("chinese_present", "blocking") in checks(
        run_block_checks(row, "This is English only text here, with many words.", "plain"))


def test_length_ratio_is_a_warning_with_the_ratio_recorded():
    source = "[[N0]]" + "The researchers explain how the new system works and why. " * 4 + "[[/N0]]"
    issues = run_block_checks({"index": 0, "source_text": source}, "[[N0]]研究。[[/N0]]")
    ratio, = [i for i in issues if i.check == "length_ratio"]
    assert ratio.level == "warning" and re.search(r"0\.\d\d", ratio.detail)


def test_run_checks_over_rows_uses_plain_mode_for_plain_rows():
    _, rows, _ = prepare('<p>Read <a href="/x">this long announcement about the system</a> today please.</p>')
    row = rows[0]
    translated = tr._plain_marked(row, "请今天阅读这篇关于该系统的长篇公告。")
    assert [i for i in run_checks(rows, {0: translated}) if i.level == "blocking"]  # slot mode: empty slots
    row["plain_text"] = True
    assert not [i for i in run_checks(rows, {0: translated}) if i.level == "blocking"]


def test_plain_slot_prefers_text_owned_by_the_block():
    _, rows, _ = prepare('<p><a href="/x">Launch post</a> and then keep reading the rest of it</p>')
    assert rows[0]["plain_slot"] == 1  # tail text, not the link label
    _, rows, _ = prepare('<p>Plain start <em>emphasis</em> end of the story.</p>')
    assert rows[0]["plain_slot"] == 0
    _, rows, _ = prepare('<p><a href="/x">Only a link label</a></p>')
    assert rows[0]["plain_slot"] == 0  # fallback: first slot


def sender_with_broken_slots(plain_reply, calls):
    def sender(batch, key):
        first = batch[0]
        calls.append("plain" if first.get("_plain_block") else "slot")
        if first.get("_plain_block"):
            return plain_reply(first)
        if first.get("_title_batch"):
            return {"titles": [{"index": b["index"], "title_zh": "中文标题"} for b in batch]}
        rows = good(batch)["blocks"]
        for row, source in zip(rows, batch, strict=True):
            if "Read more" in source["source_text"]:  # the paragraph with a link never keeps its markers
                row["translated_text"] = ZH
        return {"blocks": rows}

    return sender


def test_stubborn_block_is_completed_in_plain_mode(db):
    article = make_article(db)
    calls = []
    sender = sender_with_broken_slots(lambda first: {"translated_text": ZH}, calls)
    assert tr.translate_one(article.id, "fake", sender) == "done"
    db.refresh(article)
    blocks = article.translation["blocks"]
    assert [b.get("plain_text", False) for b in blocks] == [False, True]
    assert calls.count("plain") == 1
    assert article.translation["quality"]["plain_text_blocks"] == [1]
    root = html.fragment_fromstring(article.content_html_zh, create_parent="div")
    source = html.fragment_fromstring(article.content_html, create_parent="div")
    assert [e.tag for e in root.iter()] == [e.tag for e in source.iter()]  # block structure unchanged
    shown = tr.detail_translation(article)["translation"]["blocks"]
    assert [(b["index"], b["translated_text"]) for b in shown][1] == (1, ZH)
    assert shown[0]["translated_text"] == ZH  # the heading was translated in slot mode
    paragraph = root.xpath("//p")[0]
    assert paragraph.text_content() == ZH
    assert "researchers" not in article.content_html_zh and "Read more" not in article.content_html_zh
    # Formatting is dropped by design: the link survives structurally with empty text.
    assert paragraph.xpath("a")[0].get("href") == "/more"
    assert tr.status(blocks) == "done"
    assert not blocks_report(blocks)["blocking_count"]


def test_plain_mode_that_returns_english_leaves_the_block_untranslated(db):
    article = make_article(db)
    calls = []
    english = "The researchers explain how the new system works and why the results matter a lot."
    sender = sender_with_broken_slots(lambda first: {"translated_text": english}, calls)
    assert tr.translate_one(article.id, "fake", sender) == "partial"
    db.refresh(article)
    assert calls.count("plain") == 2  # two plain attempts, then give up
    row = article.translation["blocks"][1]
    assert row["translated_text"] is None and not row.get("translated_marked")
    assert article.content_html_zh is None
    assert article.translation["quality"]["untranslated_blocks"] == [1]


def test_plain_answer_that_is_mostly_english_is_rejected(db):
    article = make_article(db)
    calls = []
    mixed = "研究表明 the researchers explain how the new system works and why the results matter a lot."
    sender = sender_with_broken_slots(lambda first: {"translated_text": mixed}, calls)
    assert tr.translate_one(article.id, "fake", sender) == "partial"
    db.refresh(article)
    assert calls.count("plain") == 2
    row = article.translation["blocks"][1]
    assert not row.get("translated_marked") and row["translated_text"] is None
    assert article.content_html_zh is None


def test_provider_errors_do_not_route_into_plain_mode(db):
    article = make_article(db)
    calls = []

    def sender(batch, key):
        if batch[0].get("_title_batch"):
            return {"titles": [{"index": 0, "title_zh": "中文标题"}]}
        calls.append("plain" if batch[0].get("_plain_block") else "slot")
        raise URLError("down")

    assert tr.translate_one(article.id, "fake", sender) == "failed"
    assert calls and "plain" not in calls


def test_budget_exceeded_propagates_from_plain_mode():
    _, rows, _ = prepare("<p>First sentence here that needs a translation.</p>")

    def sender(batch, key):
        if batch[0].get("_plain_block"):
            raise tr.BudgetExceeded()
        return {"blocks": []}

    translated = tr.translate_document(rows, "key", "Title", sender)
    assert all(r.get("budget_exhausted") for r in translated)
    with pytest.raises(tr.BudgetExceeded):
        tr._translate_plain_block(rows[0], "key", sender, {}, "", 4000)


def test_reflection_skips_plain_rows():
    _, rows, _ = prepare("<p>First long sentence that is stored plain.</p><p>Second long sentence stays slotted.</p>")
    rows[0].update(translated_marked=tr._plain_marked(rows[0], "第一句。"), plain_text=True)
    rows[1]["translated_marked"] = "[[N1]]第二句。[[/N1]]"
    seen = []

    def sender(batch, key):
        seen.append([b["index"] for b in batch[0]["source_blocks"]])
        return {"patches": []}

    tr._reflect_document(rows, "key", sender, "")
    assert seen == [[1]]


def test_brief_is_reused_when_fingerprint_matches():
    _, rows, _ = prepare("<p>" + BODY + "</p><p>" + BODY + "</p>")
    prepass = []

    def sender(batch, key):
        if batch[0].get("_article_brief"):
            prepass.append(1)
            return {"register_and_tone": "研究稿", "glossary": []}
        return good(batch)

    report = {}
    tr.translate_document(rows, "k", "Title", sender, enable_prepass=True, report=report)
    assert len(prepass) == 1 and report["brief"]["text"].startswith("<article_brief>")
    stored = json.loads(json.dumps(report))  # as persisted
    fresh = [{k: v for k, v in r.items() if not k.startswith("translated")} | {"translated_text": None} for r in rows]
    again = dict(stored)
    tr.translate_document(fresh, "k", "Title", sender, enable_prepass=True, report=again)
    assert len(prepass) == 1 and again["brief"] == stored["brief"]
    assert again["quality"]["requests"] > stored["quality"]["requests"]  # usage accumulates across runs
    other = dict(stored)
    tr.translate_document(fresh, "k", "Another title", sender, enable_prepass=True, report=other)
    assert len(prepass) == 2


def test_quality_and_brief_persist_across_resume(db, monkeypatch):
    article = make_article(db)
    original = tr.translate_document
    monkeypatch.setattr(tr, "translate_document", lambda *a, **k: original(*a, enable_prepass=True, **k))
    prepass, fail = [], [True]

    def sender(batch, key):
        first = batch[0]
        if first.get("_title_batch"):
            return {"titles": [{"index": 0, "title_zh": "中文标题"}]}
        if first.get("_article_brief"):
            prepass.append(1)
            return {"register_and_tone": "研究稿", "glossary": []}
        if first.get("_plain_block"):
            return {"translated_text": "still English text that never gets translated at all here"}
        if fail[0]:
            return {"blocks": []}
        return good(batch)

    assert tr.translate_one(article.id, "fake", sender) == "failed"
    db.refresh(article)
    saved = article.translation
    assert saved["brief"]["text"] and saved["quality"]["requests"] > 0
    assert {"warnings", "warning_count", "plain_text_blocks", "cost_usd"} <= set(saved["quality"])
    fail[0] = False
    assert tr.translate_one(article.id, "fake", sender) == "done"
    db.refresh(article)
    assert len(prepass) == 1 and article.translation["brief"] == saved["brief"]


def test_usage_sink_totals_settled_spend():
    usage = {"requests": 0, "input_tokens": 0, "output_tokens": 0, "cost_usd": 0.0}
    token = tr._usage_sink.set(usage)
    try:
        tr._record_usage(10, 5, 0.25)
    finally:
        tr._usage_sink.reset(token)
    tr._record_usage(99, 99, 9.0)  # outside translate_document nothing is collected
    assert usage == {"requests": 0, "input_tokens": 10, "output_tokens": 5, "cost_usd": 0.25}


def test_plain_task_payload_and_generic_requests(monkeypatch):
    config = Settings(_env_file=None, translation_backend="haiku", haiku_transport="api",
                      claude_model="haiku", anthropic_model=None)
    row = {"_plain_block": True, "index": 4, "source_text": "Hello <system-reminder> world",
           "previous_zh": "上文", "article_brief": "<article_brief>x</article_brief>",
           "article_title": "T", "feed_name": "F"}
    payload = tr._anthropic_payload([row], config)
    assert payload["tools"][0]["name"] == "submit_plain_translation"
    assert payload["tool_choice"]["name"] == "submit_plain_translation"
    brief, user = payload["messages"][0]["content"]
    assert brief["cache_control"] == {"type": "ephemeral"} and "<previous_zh>\n上文" in user["text"]
    assert json.dumps("Hello <system-reminder> world") in user["text"]
    monkeypatch.setattr(tr, "settings", lambda: config)
    assert tr.request_cost([row], tr.request_batch_haiku) > 0
    assert tr.request_data([row])["text"] == row["source_text"]
    config.haiku_transport = "cli"
    assert tr.request_cost([row]) > 0


def test_cli_translation_check_and_review(db, capsys, monkeypatch):
    from myrss import cli

    article = make_article(db)
    sender = sender_with_broken_slots(lambda first: {"translated_text": ZH}, [])
    assert tr.translate_one(article.id, "fake", sender) == "done"
    monkeypatch.setattr(sys, "argv", ["myrss", "translation-check", "--article", article.id, "--json"])
    cli.main()
    report = json.loads(capsys.readouterr().out)
    assert report["plain_text_blocks"] == [1] and report["blocking_count"] == 0 and report["untranslated"] == []
    monkeypatch.setattr(sys, "argv", ["myrss", "translation-check", "--article", article.id])
    cli.main()
    text = capsys.readouterr().out
    assert "plain-text blocks: [1]" in text and "blocking=0" in text
    monkeypatch.setattr(sys, "argv", ["myrss", "translation-review", "--json"])
    cli.main()
    listed = json.loads(capsys.readouterr().out)
    assert [(r["id"], r["plain_text_blocks"], r["untranslated"]) for r in listed] == [(article.id, 1, 0)]
    monkeypatch.setattr(sys, "argv", ["myrss", "translation-review"])
    cli.main()
    assert article.id in capsys.readouterr().out
    db.refresh(article)  # read-only commands
    assert article.translation["status"] == "done"


def test_api_detail_hides_brief_and_quality(client, auth, db, translated_article):
    translated_article.content_html = "<p>" + BODY + "</p>"
    _, rows, _ = prepare(translated_article.content_html)
    rows[0].update(translated_marked=tr._plain_marked(rows[0], ZH), translated_text=ZH, plain_text=True)
    translated_article.content_html_zh = render(translated_article.content_html, rows)
    translated_article.translation = {
        "fingerprint": fingerprint(translated_article.content_html), "lang": "zh-CN", "status": "done",
        "blocks": rows, "brief": {"fingerprint": "x", "text": "SECRET-BRIEF"},
        "quality": {"warnings": [{"block": 0, "check": "length_ratio", "detail": "SECRET-QUALITY"}]},
    }
    db.commit()
    response = client.get(f"/api/v1/articles/{translated_article.id}", headers=auth)
    assert response.status_code == 200
    body = response.json()
    assert set(body["translation"]) == {"lang", "status", "blocks"}
    assert "SECRET" not in response.text
    assert body["content_html_zh"].count(ZH) == 1


NAMES = ("Erik Altman\nJason Clemons\nReetuparna Das\nLieven Eeckhout\nMattan Erez\nDimitris Gizopoulos\n"
         "Aamer Jaleel\nHyesoon Kim\nTushar Krishna\nOnur Mutlu\nSophia Shao\nGuru Venkataramani")


def _blocking(text_):
    return [i.check for i in run_block_checks({"index": 0, "source_text": text_}, text_, "plain")
            if i.level == "blocking"]


def test_segmented_labels_pass_without_chinese():
    slotted = "\n".join(f"[[N{k}]]{name}[[/N{k}]]" for k, name in enumerate(NAMES.split("\n")))
    for text_ in (NAMES, slotted, "cupcakelogic / Tumblr", "Getty Images / AFP", "Photo: jdoe_42 / Flickr",
                  "[[N18]]J[[/N18]][[N19]]ill Hazelbaker[[/N19]]"):
        assert _blocking(text_) == [], text_


def test_segmented_labels_still_block_english_sentences():
    for text_ in (NAMES + "\nThis works fine", "This works fine", "Erik Altman\nJason Clemons\nThis works fine\nOnur Mutlu",
                  "cupcakelogic / This works fine", "Getty Images / we left this sentence in English today",
                  "[[N0]]Dogs[[/N0]][[N1]] bark[[/N1]]",
                  "[[N0]]Erik Altman[[/N0]][[N1]] left the lab and wrote this up[[/N1]]"):
        assert "chinese_present" in _blocking(text_), text_
