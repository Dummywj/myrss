from myrss.zh_spacing import space_zh_html, space_zh_marked, space_zh_text, space_zh_translation


def test_text_spacing_is_exact_and_idempotent():
    source = '使用AI工具，3000美元。中文   Python  3\t版本与2026年。'
    expected = '使用 AI 工具，3000 美元。中文 Python  3 版本与 2026 年。'
    assert space_zh_text(source) == expected
    assert space_zh_text(expected) == expected
    assert space_zh_text('打开 https://example.com/中文AI?q=1 和`中文AI`即可') == (
        '打开 https://example.com/中文AI?q=1 和`中文AI`即可')


def test_html_preserves_markup_code_urls_and_inline_boundaries():
    source = ('<p class=original>使用<a href="https://example.com/中文AI">AI</a>工具，'
              '<b>3000</b>  美元<img src="中文AI.png"></p>'
              '<pre>中文AI<code>3000美元</code></pre><p><code>中文AI</code>使用AI</p>'
              '<!-- 中文AI --><p>https://example.com/中文AI</p>')
    expected = source.replace('使用<a', '使用 <a').replace('AI</a>工具', 'AI </a>工具').replace(
        '3000</b>  美元', '3000 </b>美元').replace('</code>使用AI', '</code>使用 AI')
    assert space_zh_html(source) == expected
    assert space_zh_html(expected) == expected


def test_markers_and_translation_sources_are_preserved():
    marked = '[[N0]]使用[[/N0]][[N1]]AI[[/N1]][[N2]]工具[[/N2]]'
    spaced = '[[N0]]使用 [[/N0]][[N1]]AI [[/N1]][[N2]]工具[[/N2]]'
    assert space_zh_marked(marked) == spaced
    source = {'fingerprint': 'same', 'blocks': [{'index': 0, 'source_text': '中文AI',
              'translated_text': '使用AI工具', 'translated_marked': marked}]}
    result = space_zh_translation(source)
    assert result['fingerprint'] == 'same'
    assert result['blocks'][0]['source_text'] == '中文AI'
    assert result['blocks'][0]['translated_text'] == '使用 AI 工具'
    assert result['blocks'][0]['translated_marked'] == spaced
    assert source['blocks'][0]['translated_text'] == '使用AI工具'


def test_translation_persists_spaced_html_title_and_blocks(db, monkeypatch):
    from myrss.models import Article, Feed
    from myrss.translation import run_translation, validate

    feed = Feed(feed_url='https://example.com/spacing')
    db.add(feed)
    db.flush()
    article = Article(feed_id=feed.id, dedupe_key='1', title='Title', title_zh='使用AI工具',
                      content_html='<p>Use <b>AI</b> tools</p>', summary='')
    db.add(article)
    db.commit()
    monkeypatch.setattr('myrss.translation.english', lambda blocks: True)

    def translated(blocks, *args):
        return [dict(block, translated_text='使用AI工具', translated_marked=(
            '[[N0]]使用[[/N0]][[N1]]AI[[/N1]][[N2]]工具[[/N2]]')) for block in blocks]

    monkeypatch.setattr('myrss.translation.translate_document', translated)
    assert run_translation('spacing-test', 0, key='fake')['done'] == 1
    db.refresh(article)
    assert article.title_zh == '使用 AI 工具'
    assert article.content_html_zh == '<p>使用 <b>AI </b>工具</p>'
    assert article.translation['blocks'][0]['translated_text'] == '使用 AI 工具'
    assert validate({'blocks': [{'index': 0, 'translated_text': '使用AI工具'}]},
                    [{'index': 0, 'source_text': 'Use AI tools'}]) == {0: '使用 AI 工具'}
