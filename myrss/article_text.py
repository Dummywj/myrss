"""Plain text from served article HTML, without whitespace folding."""

from lxml import html

from myrss.articles import article_json


def text_content(content):
    root = html.fragment_fromstring(content or "", create_parent="div")
    return "".join(root.itertext())


def chinese_text(row):
    """Include the same Chinese body and summary served in article detail."""
    return text_content(article_json(row, detail=True).get("content_html_zh"))
