import json

import pytest
from sqlalchemy import select

from myrss.models import Article, Feed, Subscription, TranslationRun
from myrss.service import refresh_job
from myrss.translation import (
    detail_translation,
    english,
    run_translation,
    split_blocks,
    translate_blocks,
    validate,
)
from myrss.worker import claim_task, execute_task

BODY = 'The researchers explain how the new system works and why the results matter. '
HTML = f'<h2>Research results</h2><p>{BODY}<a href="/more">Read more</a></p>'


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
    return {"blocks": [{"index": b["index"], "translated_text": "研究结果及其意义。"} for b in batch]}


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

    def translate(blocks, key):
        calls.append(blocks)
        return [{**b, 'translated_text': '中文译文'} for b in blocks]

    monkeypatch.setattr('myrss.translation.translate_blocks', translate)
    assert run_translation('slot', 1, key='fake')['done'] == 1
    assert run_translation('slot', 1, key='fake')['done'] == 0
    db.refresh(article)
    detail = detail_translation(article)
    assert detail['translation']['status'] == 'done'
    assert 'fingerprint' not in detail['translation']
    assert 'data-block-index="0"' in detail['content_html']
    article.content_html = '<p>' + BODY * 2 + '</p>'
    db.commit()
    assert detail_translation(article) == {'translation': None}
    run_translation('slot', 1, key='fake')
    db.refresh(article)
    assert article.translation['status'] == 'pending'
    assert len(calls) == 1
    assert run_translation('next-slot', 1, key='fake')['done'] == 1
    assert len(calls) == 2
    assert db.get(TranslationRun, 'slot').articles == 1


def test_failures_and_partial_retry_only_missing_blocks(db, monkeypatch):
    article = make_article(db)
    monkeypatch.setattr('myrss.translation.time.sleep', lambda _: None)
    monkeypatch.setattr('myrss.translation.request_batch', fake_sender)
    import myrss.translation as module
    original = module.translate_blocks
    monkeypatch.setattr(module, 'translate_blocks', lambda b, k: original(b, k, fake_sender))
    run_translation('first', 1, key='fake')
    db.refresh(article)
    cached = article.translation
    cached['blocks'][1]['translated_text'] = None
    article.translation = {**cached, 'status': 'partial'}
    db.commit()
    requested = []

    def sender(batch, key):
        requested.extend(b['index'] for b in batch)
        return fake_sender(batch, key)

    monkeypatch.setattr(module, 'translate_blocks', lambda b, k: original(b, k, sender))
    assert run_translation('second', 1, key='fake')['done'] == 1
    assert requested == [1]


def test_scheduled_after_extraction_manual_and_read_are_free(client, auth, db, monkeypatch):
    subscription = client.post('/api/v1/subscriptions', headers=auth,
                               json={'feed_url': 'https://example.com/feed'}).json()
    sub = db.get(Subscription, subscription['id'])
    monkeypatch.setattr('myrss.translation.credentials', lambda: 'fake')
    monkeypatch.setattr('myrss.translation.translate_blocks',
                        lambda blocks, key: [{**b, 'translated_text': '中文'} for b in blocks])
    rss = ('<rss version="2.0"><channel><title>Blog</title><item><guid>1</guid>'
           '<title>Title</title><description>' + BODY + '</description>'
           '</item></channel></rss>').encode()
    response = {'unchanged': False, 'content': rss, 'url': 'https://example.com/feed',
                'etag': None, 'last_modified': None}
    refresh_job(db, sub.owner_id, [sub], 'manual')
    db.commit()
    execute_task(claim_task(), lambda *args: response)
    article = db.scalar(select(Article))
    assert article.translation is None
    refresh_job(db, sub.owner_id, [sub], 'scheduled')
    db.commit()
    execute_task(claim_task(), lambda *args: {'unchanged': True})
    db.refresh(article)
    assert article.translation['status'] == 'done'
    payload = client.get('/api/v1/articles/' + article.id, headers=auth).json()
    assert payload['translation']['lang'] == 'zh-CN'
    assert payload['translation']['blocks'][0]['index'] == 0
    assert 'data-block-index="0"' in payload['content_html']
    assert 'translation' not in client.get('/api/v1/articles', headers=auth).json()['items'][0]
    run = db.scalar(select(TranslationRun))
    assert run.articles == 1
    # A 304 on the same scheduled slot must reuse the cache without more budget.
    refresh_job(db, sub.owner_id, [sub], 'scheduled')
    db.commit()
    execute_task(claim_task(), lambda *args: {'unchanged': True})
    db.refresh(run)
    assert run.articles == 1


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
    monkeypatch.setattr('myrss.translation.translate_blocks',
                        lambda b, k: [{**v, 'translated_text': '中文'} for v in b])
    assert run_translation('shared', 1, first.feed_id, key='fake')['done'] == 1
    assert run_translation('shared', 1, second.feed_id, key='fake')['done'] == 0
    db.refresh(second)
    assert second.translation['status'] == 'pending'

    def changing(blocks, key):
        with Session(engine()) as other:
            article = other.get(Article, second.id)
            article.content_html = '<p>' + BODY * 3 + '</p>'
            other.commit()
        return [{**v, 'translated_text': '旧译文'} for v in blocks]

    monkeypatch.setattr('myrss.translation.translate_blocks', changing)
    assert run_translation('new', 1, second.feed_id, key='fake')['done'] == 0
    db.refresh(second)
    assert detail_translation(second) == {'translation': None}


def test_provider_preserves_numeric_and_name_labels():
    batch = [{'index': 0, 'source_text': '2026'}, {'index': 1, 'source_text': 'DeepSeek'}]
    response = {'blocks': [{'index': 0, 'translated_text': '2026'},
                           {'index': 1, 'translated_text': 'DeepSeek'}]}
    assert validate(response, batch) == {0: '2026', 1: 'DeepSeek'}
    with pytest.raises(ValueError):
        validate({'blocks': [{'index': 0, 'translated_text': BODY}]},
                 [{'index': 0, 'source_text': BODY}])
