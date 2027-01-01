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



def test_pair_fences_and_image_count():
    for markup in ("<p>:::pair 说明</p>", "<div>:::</div>", "<p><code>x</code>:::</p>"):
        assert lint_html(markup)[0]["code"] == "raw_markdown_leak"
    assert not lint_html("<pre>:::pair\n:::</pre><code>:::</code>")
    valid = '<img src="https://example.org/image">'
    for images in ("", valid, valid * 3, valid + "<img>", valid + '<img src="javascript:x">'):
        assert lint_html(f'<figure data-layout="image-pair">{images}</figure>')[0]["code"] == (
            "invalid_image_pair"
        )
    assert not lint_html(f'<figure data-layout="image-pair">{valid * 2}</figure>')


def test_raw_callout_repair_and_gate():
    for quote in ("[!NOTE] <strong>标题</strong>", "<p>[!INFO]\n<strong>标题</strong></p>",
                  "<p>[!NOTE]</p><p><strong>标题</strong></p>", "[!NOTE]<br><strong>标题</strong>"):
        source = f"<blockquote>\n{quote}\n</blockquote>"
        assert lint_html(source)[0]["code"] == "raw_callout"
        repaired = repair_html(source)
        assert '<blockquote data-callout="note">' in repaired and "<strong>标题</strong>" in repaired
        assert "[!" not in repaired and "<br>" not in repaired
        assert repair_html(repaired) == repaired and lint_html(repaired) == []
    source = "<blockquote><code>[!TIP]</code></blockquote>"
    assert not lint_html(source) and repair_html(source) == source
    assert lint_html("<blockquote>text <em>[!CAUTION]</em></blockquote>")


def test_lint_and_repair_use_parent_for_tail_after_protected_tag():
    body = '<p><code>example</code> https://example.org/</p>'
    assert lint_html(body)[0]["code"] == "bare_url_in_text"
    assert not lint_html(repair_html(body))
