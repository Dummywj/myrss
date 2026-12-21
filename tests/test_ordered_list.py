import pytest
from lxml import html
from readability import Document

from myrss.collector import parse_feed
from myrss.display import sanitize_html
from myrss.fulltext import complete_body, recall_body
from myrss.markdown_export import to_markdown
from myrss.pipeline import rewrite_images
from myrss.translation import split_blocks
from myrss.translation_dom import prepare, render
from myrss.typography import normalize, normalize_structure
from myrss.zh_spacing import space_zh_html

URL = "https://example.org/post"
LISTS = (
    "<ol><li>Grid access</li></ol>"
    '<ol start="2"><li><p>Energy supply</p></li></ol>'
    '<ol start="3"><li value="3">Distance to market</li><li>Land costs</li></ol>'
    '<ol start="5"><li>Policy changes</li></ol>'
    '<ol start="6"><li>Beyond these factors</li></ol>'
)


def check_lists(body):
    root = html.fragment_fromstring(body, create_parent="div")
    assert [node.get("start") for node in root.iter("ol")] == [None, "2", "3", "5", "6"]
    assert [node.get("value") for node in root.iter("li")] == [None, None, "3", None, None, None]


@pytest.mark.parametrize("field", ["content:encoded", "description", "atom"])
def test_numbering_through_article_pipeline(field):
    body = LISTS + '<img src="/map.png"><p>Related: <a href="/more">More news</a></p>'
    if field == "atom":
        xml = f"""<feed xmlns="http://www.w3.org/2005/Atom"><entry><title>Energy</title>
        <link href="{URL}"/><content type="html"><![CDATA[{body}]]></content></entry></feed>"""
    else:
        xml = f"""<rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/">
        <channel><item><title>Energy</title><link>{URL}</link>
        <{field}><![CDATA[{body}]]></{field}></item></channel></rss>"""
    entry = parse_feed(xml.encode(), URL)["entries"][0]
    cleaned = entry["content_html"]
    assert "More news" not in cleaned
    check_lists(cleaned)
    local = "/api/v1/images/map.png"
    localized = rewrite_images(cleaned, URL, {"https://example.org/map.png": local})
    assert local in localized
    check_lists(normalize(localized))
    content_html = normalize_structure(localized)
    check_lists(content_html)
    check_lists(split_blocks(content_html)[0])
    _, blocks, _ = prepare(content_html)
    for block in blocks:
        block["translated_marked"] = block["marked_source"].replace("Grid access", "电网")
    content_html_zh = space_zh_html(render(content_html, blocks))
    assert "电网" in content_html_zh
    check_lists(content_html_zh)


@pytest.mark.parametrize("path", ["article", "readability", "recall"])
def test_fulltext_numbering(path):
    prose = "<p>Building new infrastructure takes time, investment and careful planning.</p>"
    tag = "article" if path == "article" else "div"
    page = f"<html><body><{tag}>{prose * 5}{LISTS}{prose}</{tag}></body></html>".encode()
    body = recall_body(page, URL) if path == "recall" else complete_body(page, Document(page))
    check_lists(sanitize_html(body, URL))


@pytest.mark.parametrize("clean", [normalize_structure, lambda s: sanitize_html(s, URL)])
def test_only_integer_list_attributes_survive(clean):
    body = (
        '<ol start="-2" value="4"><li value="0" start="2">A</li></ol>'
        '<ol start="3px"><li value="1.5">B</li></ol>'
        "<ol><li>C</li></ol><ol><li>D</li></ol>"
    )
    assert clean(body) == (
        '<ol start="-2"><li value="0">A</li></ol>'
        "<ol><li>B</li></ol><ol><li>C</li></ol><ol><li>D</li></ol>"
    )


def test_markdown_counter_resets_only_on_explicit_overrides_or_new_lists():
    body = (
        '<ol start="2"><li>A</li><li value="7">B</li><li>C</li></ol>'
        '<ol><li>D</li></ol><ol start="0"><li>E</li></ol><ol><li>F</li></ol>'
    )
    assert to_markdown(body).splitlines() == [
        "2. A",
        "7. B",
        "8. C",
        "",
        "1. D",
        "",
        "0. E",
        "",
        "1. F",
    ]


def test_recall_keeps_identical_items_in_independent_lists():
    prose = "<p>Electricity and land prices determine how much the new facilities will cost.</p>"
    text = "Energy markets and 电网 infrastructure"
    page = (
        f"<html><body><div>{prose * 4}"
        f'<ol start="5"><li>{text}</li></ol><ol><li>{text}</li></ol>'
        f"<ul><li>{text}</li></ul></div></body></html>"
    )
    root = html.fromstring(recall_body(page.encode(), URL))
    assert [
        (item.getparent().tag, item.getparent().get("start"), item.text_content())
        for item in root.iter("li")
    ] == [("ol", "5", text), ("ol", None, text), ("ul", None, text)]


def test_recall_removes_markers_even_when_an_item_is_flattened(monkeypatch):
    def flatten(content, **kwargs):
        return f"<p>{html.fromstring(content).find('.//li').text}</p>"

    monkeypatch.setattr("myrss.fulltext.extract", flatten)
    page = '<html><body><ol start="2"><li>Grid</li></ol></body></html>'
    assert recall_body(page, URL) == "<p>Grid</p>"
