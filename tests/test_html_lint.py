from myrss.html_lint import lint_html, parity_violations, repair_html


def test_watch_markdown_and_bare_url_repair_is_idempotent():
    source = (
        '<p>[[00:00]](https://www.bilibili.com/video/BV1E9UNzHE5i/?t=0) '
        '视频信息：https://www.bilibili.com/video/BV1E9UNzHE5i/?t=0。</p>'
    )
    repaired = repair_html(source)
    assert repaired == repair_html(repaired)
    assert lint_html(repaired) == []
    assert repaired.count('target="_blank"') == 2
    assert repaired.count('rel="noopener noreferrer"') == 2


def test_repair_keeps_code_and_pre_text_verbatim():
    source = '<p><code>https://example.test [x](https://example.test)</code></p><pre>```python\nhttps://x\n```</pre>'
    assert repair_html(source) == source
    assert lint_html(source) == []


def test_lint_reports_final_html_failures():
    value = '<p>[link](https://example.test) https://example.test</p><p></p><img src="/tmp/x.jpg"><p>&amp;lt;div&gt;</p>'
    assert {item["code"] for item in lint_html(value)} == {
        "raw_markdown_leak", "bare_url_in_text", "empty_paragraph",
        "local_media_leak", "double_escaped_entity",
    }


def test_parity_blocks_changed_links_images_and_code():
    source = '<p><a href="https://example.test/a">A</a><img src="https://example.test/x.png"></p><pre>keep me</pre>'
    translated = '<p><a href="https://example.test/b">A</a></p><pre>改掉了</pre>'
    assert {item["code"] for item in parity_violations(source, translated)} == {
        "link_href_parity", "image_src_parity", "code_immutability",
    }

