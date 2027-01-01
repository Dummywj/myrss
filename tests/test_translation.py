import json
import re

import pytest
from sqlalchemy import select

from myrss.config import Settings
from myrss.models import Article, Feed, Subscription, TranslationRun
from myrss.service import refresh_job
from myrss.translation import (
    active_translation_model,
    detail_translation,
    english,
    run_translation,
    split_blocks,
    translate_blocks,
    translate_document,
    validate,
)
from myrss.worker import claim_task, execute_task

BODY = 'The researchers explain how the new system works and why the results matter. '
HTML = f'<h2>Research results</h2><p>{BODY}<a href="/more">Read more</a></p>'


@pytest.mark.parametrize(("backend", "anthropic_model", "expected"), [
    ("openai", None, "configured-openai"),
    ("deepseek", None, "configured-deepseek"),
    ("haiku", None, "claude-haiku-5-5"),
    ("haiku", "configured-anthropic", "configured-anthropic"),
])
def test_active_translation_model(monkeypatch, backend, anthropic_model, expected):
    config = Settings(
        _env_file=None, translation_backend=backend, openai_model="configured-openai",
        deepseek_model="configured-deepseek", claude_model="haiku", anthropic_model=anthropic_model,
    )
    monkeypatch.setattr("myrss.translation.settings", lambda: config)
    assert active_translation_model() == expected


@pytest.mark.parametrize("name", ["TITLE_PROMPT", "SUMMARY_PROMPT", "SYSTEM_PROMPT"])
def test_translation_prompts_share_proper_nouns_rule(name):
    from myrss import translation

    rule = translation.PROPER_NOUNS_PROMPT
    assert getattr(translation, name).endswith("\n\n" + rule)
    assert rule.startswith("Proper nouns: keep the original English form")
    assert "Keep people's names in their original spelling, unless the person is widely known in Chinese media by a Chinese name (for example 黄仁勋, 苏姿丰, 张一鸣); then use that Chinese name." in rule
    assert "Keep each name in the same form throughout the article." in rule


def make_article(db, body=HTML):
    feed = Feed(feed_url="https://example.com/feed")
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key="1", title="Title", summary="summary",
                      content_html=body, content_text=BODY, content_source="feed")
    db.add(article)
    db.commit()
    return article


def fake_sender(batch, key):
    if batch and batch[0].get("_summary_batch"):
        return {"summaries": [{"index": b["index"], "summary_zh": "摘要"} for b in batch]}
    if batch and batch[0].get("_title_batch"):
        return {"titles": [{"index": b["index"], "title_zh": "中文标题"} for b in batch]}
    return {"blocks": [{"index": b["index"], "translated_text": (
        re.sub(r"(\[\[N\d+\]\]).*?(\[\[/N\d+\]\])", r"\1研究结果及其意义。\2",
               b["source_text"], flags=re.S) if "[[N" in b["source_text"] else "研究结果及其意义。"
    )} for b in batch]}


def translated_rows(blocks, *args, **kwargs):
    return translate_document(blocks, 'fake', 'Title', sender=fake_sender)


def test_blocks_nested_code_links_and_stable_indices():
    content = ('<blockquote>Quote<p>Hello <em>world</em> <a href="/a">link</a>'
               '<code>secret</code></p></blockquote><pre><p>code</p></pre>'
               '<ul><li>First<ul><li>Nested</li></ul></li></ul><figcaption>Photo</figcaption>')
    annotated, blocks, fingerprint = split_blocks(content)
    assert [b['source_text'] for b in blocks] == ['Quote Hello world link', 'First Nested', 'Photo']
    assert annotated.count('data-block-index=') == 3
    assert '<code>secret</code>' in annotated and 'href="/a"' in annotated
    assert split_blocks(annotated)[2] == fingerprint
    assert split_blocks(annotated)[0] == annotated


@pytest.mark.parametrize('content,expected', [
    (BODY * 4, True),
    ('这是中文文章，包含系统设计和实验结果。' * 20 + BODY, False),
    ('Les chercheurs expliquent les résultats et les nouvelles méthodes de recherche. ' * 5, False),
    ('12345', False),
])
def test_language_detection(content, expected):
    assert english(split_blocks('<p>' + content + '</p>')[1]) is expected


def test_batch_retry_validation_and_partial(monkeypatch):
    monkeypatch.setattr('myrss.translation.time.sleep', lambda _: None)
    blocks = split_blocks('<p>' + BODY + '</p><p>' + 'x' * 24001 + '</p>')[1]
    calls = []

    def sender(batch, key):
        calls.append(batch)
        if len(calls) == 1:
            return {"blocks": [{"index": 999, "translated_text": "错误"}]}
        return fake_sender(batch, key)

    result = translate_blocks(blocks, 'fake', sender)
    assert len(calls) == 2
    assert result[0]['translated_text'] and result[1]['translated_text'] is None
    with pytest.raises(ValueError):
        validate({'blocks': [{'index': 0, 'translated_text': '<script>中文</script>'}]}, calls[0])


def test_cache_budget_content_invalidation_and_retry(db, monkeypatch):
    article = make_article(db)
    calls = []

    def translate(blocks, key, title, *, feed_name):
        calls.append(blocks)
        return translated_rows(blocks)

    monkeypatch.setattr('myrss.translation.translate_document', translate)
    assert run_translation('slot', 1, key='fake')['done'] == 1
    assert run_translation('slot', 1, key='fake')['done'] == 0
    db.refresh(article)
    detail = detail_translation(article)
    assert detail['translation']['status'] == 'done'
    assert 'fingerprint' not in detail['translation']
    assert 'data-block-index="0"' in detail['content_html']
    article.content_html = '<p>' + BODY * 2 + '</p>'
    db.commit()
    assert detail_translation(article) == {'translation': None, 'content_html_zh': None, 'title_zh': None}
    run_translation('slot', 1, key='fake')
    db.refresh(article)
    assert article.translation['status'] == 'pending'
    assert article.translation['model'] == active_translation_model()
    assert len(calls) == 1
    assert run_translation('next-slot', 1, key='fake')['done'] == 1
    assert len(calls) == 2
    assert db.get(TranslationRun, 'slot').articles == 1


def test_failures_and_partial_retry_only_missing_blocks(db, monkeypatch):
    article = make_article(db)
    monkeypatch.setattr('myrss.translation.time.sleep', lambda _: None)
    monkeypatch.setattr('myrss.translation.request_batch', fake_sender)
    import myrss.translation as module
    original = module.translate_document
    monkeypatch.setattr(module, 'translate_document', lambda b, k, t, **kw: original(b, k, t, fake_sender, **kw))
    run_translation('first', 1, key='fake')
    db.refresh(article)
    cached = article.translation
    cached['blocks'][1]['translated_text'] = None
    cached['blocks'][1].pop('translated_marked', None)
    article.translation = {**cached, 'status': 'partial'}
    db.commit()
    requested = []

    def sender(batch, key):
        requested.extend(b['index'] for b in batch)
        return fake_sender(batch, key)

    monkeypatch.setattr(module, 'translate_document', lambda b, k, t, **kw: original(b, k, t, sender, **kw))
    assert run_translation('second', 1, key='fake')['done'] == 1
    assert requested == [1]


def test_collection_never_translates_inline_pipeline_does(client, auth, db, monkeypatch):
    from myrss.translation import translate_one

    subscription = client.post('/api/v1/subscriptions', headers=auth,
                               json={'feed_url': 'https://example.com/feed'}).json()
    sub = db.get(Subscription, subscription['id'])
    # This historical undated fixture explicitly opts into legacy backfill.
    db.get(Feed, sub.feed_id).collect_since = None
    rss = ('<rss version="2.0"><channel><title>Blog</title><item><guid>1</guid>'
           '<title>Title</title><description>' + BODY + '</description>'
           '</item></channel></rss>').encode()
    response = {'unchanged': False, 'content': rss, 'url': 'https://example.com/feed',
                'etag': None, 'last_modified': None}
    refresh_job(db, sub.owner_id, [sub], 'scheduled')
    db.commit()
    execute_task(claim_task(), lambda *args: response)
    article = db.scalar(select(Article))
    assert article.translation is None
    assert translate_one(article.id, 'fake', fake_sender) == 'done'
    db.refresh(article)
    assert article.translation['status'] == 'done' and article.content_html_zh
    payload = client.get('/api/v1/articles/' + article.id, headers=auth).json()
    assert payload['translation']['lang'] == 'zh-CN'
    assert 'data-block-index="0"' in payload['content_html']
    assert translate_one(article.id, 'fake', fake_sender) == 'done'


def test_strict_provider_response_retry_exhaustion(monkeypatch):
    monkeypatch.setattr('myrss.translation.time.sleep', lambda _: None)
    blocks = split_blocks('<p>' + BODY + '</p>')[1]
    calls = []

    def bad(batch, key):
        calls.append(1)
        return json.loads('{"blocks":[]}')

    result = translate_blocks(blocks, 'fake', bad)
    assert len(calls) == 3 and result[0]['translated_text'] is None


def test_long_paragraph_chunks_reassemble_and_escape_orphan_text():
    content = '<p>' + BODY * 80 + '</p>'
    blocks = split_blocks(content)[1]
    calls = []

    def sender(batch, key):
        calls.append(batch)
        assert sum(len(b['source_text']) for b in batch) <= 4000
        return fake_sender(batch, key)

    result = translate_blocks(blocks, 'fake', sender)
    assert len(calls) == 2
    assert result[0]['index'] == 0 and result[0]['translated_text'].count('研究') == 2
    annotated, _, _ = split_blocks('&lt;script&gt;<p>' + BODY + '</p>')
    assert '<script>' not in annotated and '&lt;script&gt;' in annotated
    assert len(split_blocks('<a href="/a">' + BODY + '</a>')[1]) == 1


def test_global_budget_across_feeds_and_stale_response(db, monkeypatch):
    from sqlalchemy.orm import Session

    from myrss.db import engine

    first = make_article(db)
    second_feed = Feed(feed_url='https://other.example/feed')
    db.add(second_feed)
    db.flush()
    second = Article(feed_id=second_feed.id, dedupe_key='2', title='Other', summary='',
                     content_html=HTML, content_source='feed')
    db.add(second)
    db.commit()
    monkeypatch.setattr('myrss.translation.translate_document', translated_rows)
    assert run_translation('shared', 1, first.feed_id, key='fake')['done'] == 1
    assert run_translation('shared', 1, second.feed_id, key='fake')['done'] == 0
    db.refresh(second)
    assert second.translation['status'] == 'pending'

    def changing(blocks, key, title, *, feed_name):
        with Session(engine()) as other:
            article = other.get(Article, second.id)
            article.content_html = '<p>' + BODY * 3 + '</p>'
            other.commit()
        return [{**v, 'translated_text': '旧译文'} for v in blocks]

    monkeypatch.setattr('myrss.translation.translate_document', changing)
    monkeypatch.setattr('myrss.translation.limited_request', fake_sender)
    assert run_translation('new', 1, second.feed_id, key='fake')['done'] == 0
    db.refresh(second)
    assert detail_translation(second) == {'translation': None, 'content_html_zh': None, 'title_zh': '中文标题'}


def test_provider_preserves_numeric_and_name_labels():
    batch = [{'index': 0, 'source_text': '2026'}, {'index': 1, 'source_text': 'DeepSeek'}]
    response = {'blocks': [{'index': 0, 'translated_text': '2026'},
                           {'index': 1, 'translated_text': 'DeepSeek'}]}
    assert validate(response, batch) == {0: '2026', 1: 'DeepSeek'}
    with pytest.raises(ValueError):
        validate({'blocks': [{'index': 0, 'translated_text': BODY}]},
                 [{'index': 0, 'source_text': BODY}])


def test_full_dom_images_inline_table_bare_text_and_code():
    from lxml import html

    from myrss.translation_dom import prepare, render

    content = ('Opening words <a href="/start">link label</a>'
               '<h2>A heading</h2><p>Hello <em>beautiful world</em>!'
               '<picture><source srcset="a.webp"><img src="a.png" width="42"></picture>'
               'After image <code>print("English code")</code> final words.</p>'
               '<figure><img src="b.png"><figcaption>Photo caption</figcaption></figure>'
               '<table><tr><th>Column</th><td>A cell</td></tr></table>'
               '<ul><li>First item<ul><li>Nested item</li></ul></li></ul>'
               '<pre>Untouched English code</pre><!-- retained -->')
    _, blocks, _ = prepare(content)
    translated = translate_document(blocks, 'fake', 'Article title', sender=fake_sender)
    output = render(content, translated)
    original = html.fragment_fromstring(content, create_parent='div')
    chinese = html.fragment_fromstring(output, create_parent='div')
    assert [(e.tag, dict(e.attrib)) for e in original.iter() if isinstance(e.tag, str)] == [
        (e.tag, dict(e.attrib)) for e in chinese.iter() if isinstance(e.tag, str)]
    assert chinese.xpath('//pre/text()') == original.xpath('//pre/text()')
    assert chinese.xpath('//code/text()') == original.xpath('//code/text()')
    assert 'After image' not in output and 'Opening words' not in output
    assert '[[N' not in output
    assert chinese.xpath('//p/picture/following-sibling::code')


def test_placeholder_validation_and_leftover_english():
    from myrss.translation_dom import validate_markers

    source = '[[N0]]Hello [[/N0]][[N1]]world[[/N1]]'
    assert validate_markers(source, '[[N0]]你好[[/N0]][[N1]]世界[[/N1]]') == {0: '你好', 1: '世界'}
    for bad in ('[[N0]]你好[[/N0]]', '[[N1]]世界[[/N1]][[N0]]你好[[/N0]]',
                '[[N0]][[/N0]][[N1]]世界[[/N1]]',
                'Extra [[N0]]你好[[/N0]][[N1]]世界[[/N1]]'):
        with pytest.raises(ValueError):
            validate_markers(source, bad)
    with pytest.raises(ValueError, match='English prose'):
        validate({'blocks': [{'index': 0, 'translated_text': '中文。 ' + BODY}]},
                 [{'index': 0, 'source_text': BODY}])


def test_full_document_no_length_cap_context_and_retry(monkeypatch):
    from myrss.translation_dom import prepare, render

    monkeypatch.setattr('myrss.translation.time.sleep', lambda _: None)
    content = '<h2>Heading</h2><p>' + BODY * 500 + '</p>'
    _, blocks, _ = prepare(content)
    calls = []

    def sender(batch, key):
        calls.append(batch)
        assert all(b['article_title'] == 'English title' for b in batch)
        if len(calls) == 1:
            return {'blocks': []}
        return fake_sender(batch, key)

    translated = translate_document(blocks, 'fake', 'English title', sender=sender)
    assert all(b['translated_text'] for b in translated)
    assert len(calls) > 4 and calls[-1][0]['previous_context']
    assert BODY not in render(content, translated)
    assert sum(len(b['source_text']) for b in blocks) == len('Heading' + BODY * 500)


def test_daily_ceiling_is_shared_durable_and_counts_failed_requests(db, monkeypatch):
    from myrss.config import settings
    from myrss.models import TranslationBudget
    from myrss.translation import BudgetExceeded, budgeted_request, request_cost

    batch = [{'index': 0, 'source_text': BODY}]
    cost = request_cost(batch)
    monkeypatch.setattr(settings(), 'translation_daily_usd', cost * 1.5)
    calls = []

    def failed(*args, **kwargs):
        calls.append(1)
        raise RuntimeError('offline provider')

    monkeypatch.setattr('myrss.translation.request_batch', failed)
    with pytest.raises(RuntimeError):
        budgeted_request(batch, 'fake')
    with pytest.raises(BudgetExceeded):
        budgeted_request(batch, 'fake')
    assert len(calls) == 1
    assert db.scalar(select(TranslationBudget)).reserved_usd == pytest.approx(cost)


def test_detail_full_body_status_and_stale_geometry(client, auth, db, monkeypatch):
    subscription = client.post('/api/v1/subscriptions', headers=auth,
                               json={'feed_url': 'https://example.com/feed'}).json()
    feed_id = db.get(Subscription, subscription['id']).feed_id
    article = Article(feed_id=feed_id, dedupe_key='full', title='English title', summary='',
                      content_html=f'<p>{BODY}</p><img src="first.png">', content_source='feed')
    db.add(article)
    db.commit()
    monkeypatch.setattr('myrss.translation.translate_document', translated_rows)
    monkeypatch.setattr('myrss.translation.limited_request', fake_sender)
    assert run_translation('unlimited', 0, key='fake')['done'] == 1
    payload = client.get('/api/v1/articles/' + article.id, headers=auth).json()
    assert payload['content_html_zh'] and 'first.png' in payload['content_html_zh']
    assert payload['title'] == 'English title' and payload['title_zh'] == '中文标题'
    assert payload['translation']['status'] == 'done'
    db.refresh(article)
    article.content_html = article.content_html.replace('first.png', 'second.png')
    db.commit()
    stale = client.get('/api/v1/articles/' + article.id, headers=auth).json()
    assert stale['content_html_zh'] is None and stale['translation'] is None


@pytest.mark.parametrize("cached_model", ["previous-translation-model", None])
def test_article_detail_returns_cached_translation_model(
    client, auth, db, translated_article, cached_model,
):
    if cached_model is not None:
        translated_article.translation = {**translated_article.translation, "model": cached_model}
        db.commit()
    assert detail_translation(translated_article)["translation"]["model"] == cached_model

    response = client.get(f"/api/v1/articles/{translated_article.id}", headers=auth)
    assert response.status_code == 200
    assert response.json()["translation"]["model"] == cached_model


def test_provider_usage_releases_unused_reservation(db, monkeypatch):
    from myrss.config import settings
    from myrss.models import TranslationBudget
    from myrss.translation import budgeted_request

    def sender(batch, key, usage_callback):
        usage_callback({'prompt_tokens': 100, 'completion_tokens': 200})
        return fake_sender(batch, key)

    monkeypatch.setattr('myrss.translation.request_batch', sender)
    budgeted_request([{'index': 0, 'source_text': BODY}], 'fake')
    config = settings()
    actual = (100 * config.translation_input_usd_per_million
              + 200 * config.translation_output_usd_per_million) / 1_000_000
    assert db.scalar(select(TranslationBudget)).reserved_usd == pytest.approx(actual)


def test_default_slot_has_no_twenty_article_cap(db, monkeypatch):
    first = make_article(db)
    for number in range(21):
        db.add(Article(feed_id=first.feed_id, dedupe_key=str(number + 2), title='Title',
                       summary='', content_html=HTML, content_source='feed'))
    db.commit()
    monkeypatch.setattr('myrss.translation.translate_document', translated_rows)
    from myrss.config import settings
    assert settings().translation_max_articles == 0
    assert run_translation('all', 0, key='fake')['done'] == 22


def test_budget_exhaustion_never_exposes_incomplete_chinese_body(db, monkeypatch):
    from myrss.translation import BudgetExceeded

    article = make_article(db)

    def exhausted(*args, **kwargs):
        raise BudgetExceeded()

    monkeypatch.setattr('myrss.translation.budgeted_request', exhausted)
    assert run_translation('budget', 0, key='fake')['pending'] == 1
    db.refresh(article)
    assert article.content_html_zh is None
    assert detail_translation(article)['translation']['status'] == 'pending'
    monkeypatch.setattr('myrss.translation.translate_document', translated_rows)
    assert run_translation('resume', 0, key='fake')['done'] == 1


def test_dom_chunks_follow_reading_order_and_include_comment_tails():
    from myrss.translation_dom import prepare, render

    content = ('Opening<p>First <em>emphasized</em> tail.</p>Between'
               '<ul><li>Outer<ul><li>Inner</li></ul>After nested</li></ul>'
               '<!-- comment -->Closing')
    _, blocks, _ = prepare(content)
    assert ''.join(b['source_text'] for b in blocks) == (
        'OpeningFirst emphasized tail.BetweenOuterInnerAfter nestedClosing')
    translated = translate_document(blocks, 'fake', 'Title', sender=fake_sender)
    assert 'Closing' not in render(content, translated)


def test_english_detection_is_safe_on_concurrent_first_use():
    from concurrent.futures import ThreadPoolExecutor

    import langdetect.detector_factory as factory

    factory._factory = None
    blocks = split_blocks('<p>' + BODY * 3 + '</p>')[1]
    with ThreadPoolExecutor(8) as pool:
        assert set(pool.map(lambda _: english(blocks), range(32))) == {True}


def test_short_unchanged_identifiers_pass_validation_but_prose_does_not():
    batch = [{"index": 0, "source_text": "[[N0]]pybase64[[/N0]]"},
             {"index": 1, "source_text": "[[N1]]the quick brown fox jumps over[[/N1]]"}]
    ok = {"blocks": [{"index": 0, "translated_text": "[[N0]]pybase64[[/N0]]"},
                     {"index": 1, "translated_text": "[[N1]]敏捷的棕色狐狸跳过[[/N1]]"}]}
    assert validate(ok, batch)[0] == "[[N0]]pybase64[[/N0]]"
    bad = {"blocks": [ok["blocks"][0], {"index": 1, "translated_text": batch[1]["source_text"]}]}
    with pytest.raises(ValueError):
        validate(bad, batch)


def test_short_leading_article_may_be_absorbed_but_whole_blocks_may_not_be_empty():
    from myrss.translation_dom import validate_markers

    source = "[[N0]]The [[/N0]][[N1]]benchmark numbers and the plotting script[[/N1]]"
    assert validate_markers(source, "[[N0]][[/N0]][[N1]]基准测试数据和绘图脚本[[/N1]]")[1]
    with pytest.raises(ValueError):
        validate_markers(source, "[[N0]][[/N0]][[N1]][[/N1]]")
    long = "[[N0]]a long sentence with many words[[/N0]][[N1]]tail text here[[/N1]]"
    with pytest.raises(ValueError):
        validate_markers(long, "[[N0]][[/N0]][[N1]]尾部文字[[/N1]]")


def test_title_like_labels_may_stay_unchanged_but_sentences_may_not():
    labels = ["[[N0]]How Ethernet Sends Data[[/N0]]", "[[N0]]What is Bootstrapping Anyway?[[/N0]]"]
    for source in labels:
        batch = [{"index": 0, "source_text": source}]
        assert validate({"blocks": [{"index": 0, "translated_text": source}]}, batch)[0] == source
    sentence = "[[N0]]This is one sentence. And here is a second one.[[/N0]]"
    with pytest.raises(ValueError):
        validate({"blocks": [{"index": 0, "translated_text": sentence}]},
                 [{"index": 0, "source_text": sentence}])


def test_stale_budget_flag_is_cleared_when_translation_resumes():
    blocks = [{"index": 0, "source_text": "Hi", "marked_source": "[[N0]]Hello there[[/N0]]",
               "translated_text": None, "budget_exhausted": True}]
    out = translate_document(blocks, "fake", "Title", sender=fake_sender)
    assert out[0]["translated_marked"] and "budget_exhausted" not in out[0]


@pytest.mark.parametrize("text,ok", [
    ("[[N0]]GCC：x / d[[/N0]]", True), ("[[N0]]2.0 (10.0)[[/N0]]", True),
    ("[[N0]]RSI（[[/N0]][[N1]]Extrapolate[[/N1]]", True), ("[[N0]]Emerald Rapids[[/N0]]", True),
    ("[[N0]]GCC：div32[[/N0]]", True), ("[[N0]]Intel，clang 21[[/N0]]", True),
    ("[[N0]]I have 3 apples today[[/N0]]", False),
    ("[[N0]]This works fine[[/N0]]", False), ("[[N0]]This is fine[[/N0]]", False),
    ("[[N0]]the quick brown fox jumps over[[/N0]]", False),
])
def test_non_prose_blocks_pass_but_short_untranslated_sentences_fail(text, ok):
    batch = [{"index": 0, "source_text": text}]
    def call():
        return validate({"blocks": [{"index": 0, "translated_text": text}]}, batch)

    if ok:
        assert call()
    else:
        with pytest.raises(ValueError):
            call()


def test_bare_url_blocks_may_stay_unchanged():
    text = "[[N0]]https://www.flickr.com/photos/130561288@N04/33028871972/in/photostream/[[/N0]]"
    assert validate({"blocks": [{"index": 0, "translated_text": text}]},
                    [{"index": 0, "source_text": text}])


def test_validate_allows_tag_literals_only_from_the_same_source_block():
    batch = [
        {"index": 0, "source_text": "[[N0]]The text includes <example-tag>.[[/N0]]"},
        {"index": 1, "source_text": "[[N1]]The next message follows.[[/N1]]"},
    ]
    rows = [
        {"index": 0, "translated_text": "[[N0]]文本包含 <example-tag>。[[/N0]]"},
        {"index": 1, "translated_text": "[[N1]]接下来是下一条消息。[[/N1]]"},
    ]
    assert "<example-tag>" in validate({"blocks": rows}, batch)[0]
    for added_tag in ("<example-tag>", "<b>下一条</b>"):
        rows[1]["translated_text"] = f"[[N1]]接下来是 {added_tag}。[[/N1]]"
        with pytest.raises(ValueError, match="invalid translation"):
            validate({"blocks": rows}, batch)


@pytest.mark.parametrize("opening,closing", [
    ("“", "”"), ('"', '"'), ("「", "」"), ("『", "』"), ("`", "`"), ("/compact ", ""),
])
def test_validate_preserves_english_literals(opening, closing):
    literal = f"{opening}keep the failing test names and the schema change{closing}"
    source = f"[[N0]]For example, enter {literal} to continue.[[/N0]]"
    translated = f"[[N0]]例如，输入 {literal} 即可继续。[[/N0]]"
    batch = [{"index": 0, "source_text": source}]
    assert literal in validate({"blocks": [{"index": 0, "translated_text": translated}]}, batch)[0]
    translated = f"[[N0]]例如，输入 {literal}。{BODY}[[/N0]]"
    with pytest.raises(ValueError, match="untranslated English prose"):
        validate({"blocks": [{"index": 0, "translated_text": translated}]}, batch)


@pytest.mark.parametrize("separator", [", ", "; ", "/", " | ", " · ", " & ", " and "])
def test_validate_preserves_latin_name_lists(separator):
    names = separator.join(("Charles I. Jones", "Johannes Hermle", "Benjamin F. Jones"))
    text = f"[[N0]]{names}[[/N0]]"
    batch = [{"index": 0, "source_text": text}]
    assert validate({"blocks": [{"index": 0, "translated_text": text}]}, batch)[0] == text


def test_validate_rejects_long_title_case_prose_with_list_separators():
    text = "[[N0]]Researchers Found That Long Contexts Help, Models Improve, Costs Fall Quickly Overall[[/N0]]"
    batch = [{"index": 0, "source_text": text}]
    with pytest.raises(ValueError, match="translation is not Chinese"):
        validate({"blocks": [{"index": 0, "translated_text": text}]}, batch)


def test_validate_tolerates_extra_row_keys_and_absorbs_stray_text_without_loss():
    batch = [{"index": 0, "source_text": "[[N0]]Cover photo by [[/N0]][[N1]]Fritz[[/N1]]"},
             {"index": 1, "source_text": "[[N2]]Part of our [[/N2]][[N3]]model[[/N3]]"}]
    value = {"blocks": [
        {"index": 0, "translated_text": "[[N0]]封面照片：[[/N0]][[N1]]Fritz[[/N1]]提供", "source_text": "x"},
        {"index": 1, "translated_text": "前置[[N2]]属于我们[[/N2]][[N3]]模型[[/N3]]的一部分。"},
    ]}
    result = validate(value, batch)
    assert result[0] == "[[N0]]封面照片：[[/N0]][[N1]]Fritz 提供[[/N1]]"
    assert result[1] == "[[N2]]前置属于我们[[/N2]][[N3]]模型的一部分。[[/N3]]"
    from myrss.translation_dom import validate_markers
    for row in batch:
        validate_markers(row["source_text"], result[row["index"]])
    with pytest.raises(ValueError):
        validate({"blocks": [{"index": 0}]}, batch[:1])


def test_rejected_batch_is_split_so_one_bad_block_does_not_sink_the_article(monkeypatch):
    monkeypatch.setattr('myrss.translation.time.sleep', lambda _: None)
    content = ''.join(f'<p>{BODY}{i}</p>' for i in range(6))
    from myrss.translation_dom import prepare

    _, blocks, _ = prepare(content)
    calls = []

    def sender(batch, key):
        calls.append(len(batch))
        if len(batch) > 1 and any(b['index'] == 3 for b in batch):
            return {'blocks': []}
        if len(batch) == 1 and batch[0]['index'] == 3:
            return {'blocks': []}
        return fake_sender(batch, key)

    out = translate_document(blocks, 'fake', 'Title', sender=sender)
    done = [b['index'] for b in out if b.get('translated_marked')]
    assert done == [0, 1, 2, 4, 5] and out[3].get('translated_marked') is None
    assert 1 in calls and max(calls) == 6


def test_split_recovers_when_only_the_multi_block_request_is_rejected(monkeypatch):
    monkeypatch.setattr('myrss.translation.time.sleep', lambda _: None)
    from myrss.translation_dom import prepare

    _, blocks, _ = prepare(''.join(f'<p>{BODY}{i}</p>' for i in range(4)))

    def sender(batch, key):
        return {'blocks': []} if len(batch) > 2 else fake_sender(batch, key)

    out = translate_document(blocks, 'fake', 'Title', sender=sender)
    assert all(b.get('translated_marked') for b in out)


@pytest.mark.parametrize('counters,expected_input', [
    ({'prompt_cache_hit_tokens': 80, 'prompt_cache_miss_tokens': 20}, 20 * .30 + 80 * .006),
    ({'prompt_cache_hit_tokens': 80}, 20 * .30 + 80 * .006),
    ({'prompt_cache_hit_tokens': 101}, 100 * .30),
    ({'prompt_cache_hit_tokens': True}, 100 * .30),
    ({'prompt_cache_hit_tokens': 80, 'prompt_cache_miss_tokens': 30}, 100 * .30),
])
def test_cache_usage_settlement(db, monkeypatch, counters, expected_input):
    from myrss.models import TranslationBudget
    from myrss.translation import budgeted_request

    def sender(batch, key, usage_callback):
        usage_callback({'prompt_tokens': 100, 'completion_tokens': 200, **counters})
        return fake_sender(batch, key)

    monkeypatch.setattr('myrss.translation.request_batch', sender)
    budgeted_request([{'index': 0, 'source_text': BODY}], 'fake')
    assert db.scalar(select(TranslationBudget)).reserved_usd == pytest.approx(
        (expected_input + 200 * 1.20) / 1_000_000)


def test_haiku_backend_parses_fenced_json_and_reports_cost(monkeypatch):
    import subprocess

    from myrss import translation

    monkeypatch.setenv("MYRSS_TRANSLATION_BACKEND", "haiku")
    monkeypatch.setenv("MYRSS_HAIKU_TRANSPORT", "cli")
    translation.settings.cache_clear()
    calls = []

    def fake_run(argv, **kwargs):
        calls.append((argv, kwargs["input"]))
        payload = {"result": '```json\n{"blocks":[{"index":0,"translated_text":"你好"}]}\n```',
                   "is_error": False, "stop_reason": "end_turn", "total_cost_usd": 0.002}
        return subprocess.CompletedProcess(argv, 0, json.dumps(payload), "")

    monkeypatch.setattr(translation.subprocess, "run", fake_run)
    usage = []
    batch = [{"index": 0, "source_text": "Hello"}]
    assert translation.request_batch_haiku(batch, "k", usage.append) == {
        "blocks": [{"index": 0, "translated_text": "你好"}]}
    assert usage == [{"cost_usd": 0.002}]
    assert "--tools" in calls[0][0] and "haiku" in calls[0][0]
    translation.settings.cache_clear()


def test_haiku_refusal_is_an_error_not_a_translation(monkeypatch):
    import subprocess

    from myrss import translation

    monkeypatch.setenv("MYRSS_HAIKU_TRANSPORT", "cli")
    translation.settings.cache_clear()
    payload = {"result": "抱歉，我无法输出全文译文。", "is_error": False, "stop_reason": "end_turn"}
    monkeypatch.setattr(translation.subprocess, "run", lambda argv, **kw: subprocess.CompletedProcess(
        argv, 0, json.dumps(payload), ""))
    with pytest.raises(ValueError):
        translation.request_batch_haiku([{"index": 0, "source_text": "Hello"}], "k")


@pytest.mark.parametrize("entry_point", ["run", "one"])
def test_document_entry_points_store_model_and_supply_feed_title(db, monkeypatch, entry_point):
    from myrss import translation

    article = make_article(db)
    db.get(Feed, article.feed_id).title = "SemiAnalysis"
    db.commit()
    calls = []

    def document(blocks, key, title, sender=None, *, feed_name=""):
        db.refresh(article)
        assert article.translation["status"] == "pending"
        assert article.translation["model"] == "configured-openai"
        calls.append(feed_name)
        return translated_rows(blocks)

    config = Settings(_env_file=None, translation_backend="openai", openai_model="configured-openai")
    monkeypatch.setattr(translation, "settings", lambda: config)
    monkeypatch.setattr(translation, "ensure_title", lambda *args: "done")
    monkeypatch.setattr(translation, "translate_document", document)
    if entry_point == "run":
        assert run_translation("feed-context", 0, key="fake")["done"] == 1
    else:
        assert translation.translate_one(article.id, "fake", sender=fake_sender) == "done"
    assert calls == ["SemiAnalysis"]
    db.refresh(article)
    assert article.translation["status"] == "done"
    assert article.translation["model"] == "configured-openai"


def _two_batch_blocks():
    from myrss.translation_dom import prepare

    long = "Sentence number one is here. " * 300
    return prepare(f"<p>{long}</p><p>{long} Second.</p>")[1]


def test_budget_trip_after_first_batch_leaves_document_pending_and_resumes():
    from myrss.translation import BudgetExceeded, settled_status, status

    blocks = _two_batch_blocks()
    calls = []

    def sender(batch, key):
        calls.append(len(batch))
        if len(calls) == 2:
            raise BudgetExceeded()
        return fake_sender(batch, key)

    out = translate_document(blocks, "fake", "Title", sender=sender)
    assert out[1]["translated_marked"] and out[2]["translated_text"] is None
    assert status(out) == "partial"
    assert settled_status(out) == "pending"

    resumed = []

    def resume_sender(batch, key):
        resumed.extend(row["index"] for row in batch)
        return fake_sender(batch, key)

    kept = out[0]["translated_marked"]
    final = translate_document(out, "fake", "Title", sender=resume_sender)
    assert resumed == [2, 3] and final[0]["translated_marked"] == kept
    assert settled_status(final) == "done" and not any(b.get("budget_exhausted") for b in final)


def test_resume_old_partial_translation_rebuilds_math_slots(db):
    from myrss.translation import translate_one
    from myrss.translation_dom import fingerprint

    formula = r"\(x_i + \text{中文AI,测试}\)"
    text = BODY + formula + " explains the results."
    article = make_article(db, f"<p>{text}</p>")
    article.title_zh = "中文标题"
    article.translation = {
        "status": "partial", "fingerprint": fingerprint(article.content_html),
        "blocks": [{"index": 0, "source_text": text, "marked_source": f"[[N0]]{text}[[/N0]]"}],
    }
    db.commit()
    calls = []

    def sender(batch, key):
        calls.extend(batch)
        assert all(formula not in row["source_text"] for row in batch)
        return fake_sender(batch, key)

    assert translate_one(article.id, "fake", sender) == "done"
    db.refresh(article)
    assert calls and article.content_html_zh == f"<p>研究结果及其意义。{formula} 研究结果及其意义。</p>"
