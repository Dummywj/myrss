import pytest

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

    def translated(blocks, *args, **kwargs):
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


@pytest.mark.parametrize(('source', 'expected'), [
    ('缓存,因为等待会停顿', '缓存，因为等待会停顿'),
    ('存储操作不会直接写入缓存,因为等待写入完成会导致处理器停顿',
     '存储操作不会直接写入缓存，因为等待写入完成会导致处理器停顿'),
    ('中文、 测试《 文档 》', '中文、测试《文档》'),
    ('缓存 , 因为', '缓存，因为'),
    ('中文;测试:为什么?当然!', '中文；测试：为什么？当然！'),
    ('hello, 中文', 'hello，中文'),
    ('缓存. 因为', '缓存。因为'),
    ('缓存.因为', '缓存。因为'),
    ('结束.', '结束。'),
    ('等等... 再说', '等等……再说'),
    ('AWS GovCloud (美国东部)', 'AWS GovCloud（美国东部）'),
    ('中文 (API) 文档', '中文（API）文档'),
    ('中文 (嵌套 (测试))', '中文（嵌套（测试））'),
    ('"中文AI" 很好', '“中文 AI”很好'),
    ('缓存， 因为； 现在： 可以？ 是！ 好。 结束', '缓存，因为；现在：可以？是！好。结束'),
    ('GovCloud (US-East)', 'GovCloud (US-East)'),
    ('1,000 a,b a;b a:b a?b a!b Inc. U.S. e.g. ... 1.25 v1.2.3 example.com a.txt',
     '1,000 a,b a;b a:b a?b a!b Inc. U.S. e.g. ... 1.25 v1.2.3 example.com a.txt'),
    ('中文.txt 中文.com 中文1.25版本', '中文.txt 中文.com 中文 1.25 版本'),
    ('"English" (Latin) https://example.com/中文,测试?q=中文! `中文, 测试.`',
     '"English" (Latin) https://example.com/中文,测试?q=中文! `中文, 测试.`'),
])
def test_chinese_punctuation(source, expected):
    assert space_zh_text(source) == expected
    assert space_zh_text(expected) == expected


@pytest.mark.parametrize('tag', ['code', 'pre', 'kbd', 'samp'])
def test_punctuation_preserves_protected_html_and_attributes(tag):
    source = (f'<p title="中文, AI">缓存<b>, </b>因为AI停顿.</p>'
              f'<{tag}>中文, AI (中文). "中文"</{tag}>'
              '<p>https://example.com/中文,测试</p>')
    expected = source.replace('缓存<b>, </b>因为AI停顿.', '缓存<b>，</b>因为 AI 停顿。')
    assert space_zh_html(source) == expected
    assert space_zh_html(expected) == expected


def test_punctuation_across_markers_preserves_inline_content():
    source = '[[N0]]"中文[[/N0]][[N1]]AI[[/N1]][[N2]]", 测试[[/N2]]'
    expected = '[[N0]]“中文 [[/N0]][[N1]]AI[[/N1]][[N2]]”，测试[[/N2]]'
    result = space_zh_translation({'blocks': [{'translated_marked': source}]})
    assert result['blocks'][0]['translated_marked'] == expected
    assert space_zh_marked(expected) == expected


@pytest.mark.parametrize("value", [
    "OpenCL 的 fma() 内置函数",
    "Iron(wood) 王座：Google TPU",
    "已跻身最佳 LPDDR5(X) 实现之列",
])
def test_latin_attached_parentheses_stay_ascii(value):
    assert space_zh_text(value) == value
