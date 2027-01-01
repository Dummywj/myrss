from myrss.typography import normalize, normalize_structure


def test_strips_styles_widths_and_unwraps_font():
    out = normalize_structure(
        '<div style="width:600px"><p style="color:red" align="center" width="500">'
        '<font face="x">正文</font><span style="x">内容</span></p></div>')
    assert out == "<div><p>正文<span>内容</span></p></div>"


def test_keeps_links_and_images_attributes_only():
    out = normalize_structure('<p><a href="https://a" onclick="x" class="c">l</a>'
                              '<img src="/api/v1/images/a.png" width="9" style="y" alt="a"></p>')
    assert out == '<p><a href="https://a">l</a><img src="/api/v1/images/a.png" width="9" alt="a"></p>'


def test_collapses_empty_paragraphs_and_br_runs():
    out = normalize_structure("<p>一</p><p> </p><p>&nbsp;</p><p><br></p><p>二<br><br><br>三</p>")
    assert out == "<p>一</p><p>二<br>三</p>"


def test_removes_trailing_empty_nodes_but_keeps_media():
    assert normalize_structure("<p>一</p><p></p><br><div> </div>") == "<p>一</p>"
    assert normalize_structure('<p>一</p><p><img src="/api/v1/images/a.png"></p>').endswith("</p>")
    assert "<img" in normalize_structure('<p>一</p><p><img src="/api/v1/images/a.png"></p>')


def test_cjk_latin_spacing_and_idempotence():
    once = normalize("<p>使用AI工具花费3000美元</p>")
    assert once == "<p>使用 AI 工具花费 3000 美元</p>"
    assert normalize(once) == once


def test_code_blocks_are_untouched():
    assert normalize("<pre>中文abc</pre>") == "<pre>中文abc</pre>"
