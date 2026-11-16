import json
import re
from copy import deepcopy
from html import escape
from types import SimpleNamespace

import pytest
from lxml import html

from myrss.cli import main
from myrss.collector import parse_feed, plain
from myrss.display import sanitize_html
from myrss.models import Article, Feed
from myrss.related_links import strip_related_links
from myrss.related_links_backfill import backfill, plan_article
from myrss.translation import detail_translation
from myrss.translation_dom import fingerprint, prepare, render, serialize

ATLANTIC = (
    '<p><i>[<a href="https://www.theatlantic.com/ideas/archive/2025/04/example">'
    'Peter Sagal: The Last of Us and the power of video games</a>]</i></p>',
    '<p><i>[<a href="https://www.theatlantic.com/culture/2026/09/example">'
    'Read: Literature is becoming more like a video game</a>]</i></p>',
)
PROSE = '<p>The article discusses how stories and games change over time, with examples and detailed analysis.</p>'


@pytest.mark.parametrize("block", ATLANTIC)
def test_rss_cleaning_removes_atlantic_related_links(block):
    body = PROSE + block + PROSE
    rss = f'<rss version="2.0"><channel><title>Feed</title><item><title>Title</title><link>https://example.com/story</link><description>{escape(body)}</description></item></channel></rss>'
    entry = parse_feed(rss.encode(), "https://example.com/feed")["entries"][0]
    assert "Peter Sagal" not in entry["content_html"]
    assert "Read: Literature" not in entry["content_text"]
    assert entry["content_html"].count("The article discusses") == 2


@pytest.mark.parametrize("block", ATLANTIC)
def test_fulltext_cleaning_removes_atlantic_related_links(monkeypatch, block):
    from myrss.fulltext import ArticleExtractor

    body = PROSE + block + PROSE
    monkeypatch.setattr("myrss.fulltext.complete_body", lambda *args: body)
    monkeypatch.setattr("myrss.fulltext.recall_body", lambda *args: body)

    def fetcher(url, **kwargs):
        return {"content": ("<html><body><article>" + body + "</article></body></html>").encode(),
                "url": url, "content_type": "text/html"}

    worker = ArticleExtractor(fetcher)
    monkeypatch.setattr(worker, "allowed_request", lambda *args: None)
    value = worker.enrich({"title": "Story", "url": "https://example.com/story", "content_html": "<p>Preview</p>",
                           "content_text": "Preview", "summary": "Preview", "content_extent": "summary"})
    assert value["content_source"] == "web"
    assert value["fulltext_error"] is None
    assert "Peter Sagal" not in value["content_html"]
    assert "Read: Literature" not in value["content_text"]


@pytest.mark.parametrize("value", [
    '<p>A normal paragraph with a <a href="/story">link</a> in its prose.</p>',
    '<p>He said [sic] that the article was complete.</p>',
    '<p>[1]</p>',
    '<p>[<a href="/citation">1</a>]</p>',
    '<p>[Some prose <a href="/one">first</a> and <a href="/two">second</a>]</p>',
    '<p><a href="/story">The entire linked article title</a></p>',
    '<p>[A lengthy editorial insertion referring to <a href="/one">a link</a>]</p>',
    '<p>A sentence with [<a href="/story">a linked insertion</a>] inside it.</p>',
    '<figure><figcaption>[<a href="/photo">A photo caption</a>]</figcaption></figure>',
    '<figcaption><p>[<a href="/photo">A photo caption</a>]</p></figcaption>',
    '<pre>[<a href="/code">Code sample</a>]</pre>',
    '<p>Read more: <a href="/story">Article title</a>, with further discussion.</p>',
    '<p><a href="/story">Read: Article title</a></p>',
    '<p>[<a>Not a hyperlink</a>]</p>',
])
def test_conservative_negative_cases_are_kept(value):
    assert strip_related_links(value).content_html == value
    assert not strip_related_links(value).removed


@pytest.mark.parametrize("tag", ["p", "div", "h2", "h3", "h4", "h5", "h6", "li", "blockquote"])
@pytest.mark.parametrize("brackets", [("[", "]"), ("【", "】")])
def test_bracketed_single_link_blocks_are_removed(tag, brackets):
    value = f'<{tag}>{brackets[0]}<a href="/story">The related story</a>{brackets[1]}</{tag}>'
    assert not strip_related_links(value).content_html


@pytest.mark.parametrize("label", ["Read:", "Read more:", "RELATED:", "See also:", "More:", "Listen:", "Watch:"])
def test_known_standalone_promo_labels(label):
    assert strip_related_links(f'<p>{label} <a href="/story">The related story</a></p>').content_html == ""


def test_lists_and_surrounding_tail_prose_are_preserved():
    value = '<div>Opening<ul><li>[<a href="/one">Related one</a>]</li><li>[<a href="/two">Related two</a>]</li></ul>Closing</div>'
    cleaned = strip_related_links(value).content_html
    assert cleaned == "<div>OpeningClosing</div>"
    assert sanitize_html('<p>Read: <a href="/one">An article</a></p>', 'https://example.com') == ""


def make_translation(content):
    root, blocks, _ = prepare(content)
    # Store annotated HTML as well to verify index retargeting, including inline slots.
    source = serialize(root)
    for block in blocks:
        block["translated_marked"] = re.sub(r'(\[\[N\d+\]\]).*?(\[\[/N\d+\]\])', r'\1中文内容\2', block["marked_source"])
        block["translated_text"] = re.sub(r'\[\[/?N\d+\]\]', '', block["translated_marked"])
    return source, render(source, blocks), {"fingerprint": fingerprint(source), "status": "done", "lang": "zh-CN", "blocks": blocks}


def create_article(db, suffix="one"):
    feed = Feed(feed_url="https://example.com/" + suffix)
    db.add(feed)
    db.flush()
    source, zh, translation = make_translation(PROSE + ATLANTIC[0] + '<p>Kept <a href="/kept">inline link</a> text.</p>' + ATLANTIC[1] + PROSE)
    article = Article(feed_id=feed.id, title="Zelda's Midlife Crisis", summary="Preview", dedupe_key=suffix,
                      content_html=source, content_html_zh=zh, content_text=plain(source), translation=translation)
    db.add(article)
    db.commit()
    return article


def test_targeted_backfill_dry_run_backup_indices_cache_and_idempotence(db, tmp_path, monkeypatch, capsys):
    article = create_article(db)
    untouched = create_article(db, "two")
    before = {column.name: deepcopy(getattr(article, column.name)) for column in Article.__table__.columns}
    backup = tmp_path / 'related-links.json'
    monkeypatch.setattr('sys.argv', ['myrss', 'related-links-cleanup', '--article-id', article.id, '--dry-run'])
    main()
    preview = json.loads(capsys.readouterr().out)
    assert (preview['scanned'], preview['changed'], preview['updated']) == (1, 1, 0)
    assert preview['matches'][0]['article_id'] == article.id
    assert [r['block_indices'] for r in preview['matches'][0]['removed']] == [[1], [3]]
    db.refresh(article)
    assert article.content_html == before['content_html']
    assert not backup.exists()
    monkeypatch.setattr('sys.argv', ['myrss', 'related-links-cleanup', '--article-id', article.id,
                                   '--apply', '--backup-path', str(backup)])
    main()
    assert json.loads(capsys.readouterr().out)['updated'] == 1
    saved = json.loads(backup.read_text())['articles'][0]
    assert saved['translation'] == before['translation']
    assert saved['content_html'] == before['content_html']
    assert backup.stat().st_mode & 0o777 == 0o600
    db.refresh(article)
    assert 'Peter Sagal' not in article.content_html
    assert 'Read: Literature' not in article.content_text
    for value in (article.content_html, article.content_html_zh):
        root = html.fragment_fromstring(value, create_parent='div')
        assert root.xpath('.//*[@data-block-index]/@data-block-index') == ['0', '1', '2']
    rows = article.translation['blocks']
    assert [r['index'] for r in rows] == [0, 1, 2]
    assert [r['translated_text'] for r in rows] == [before['translation']['blocks'][i]['translated_text'] for i in (0, 2, 4)]
    assert article.translation['fingerprint'] == fingerprint(article.content_html)
    assert render(article.content_html, rows) == article.content_html_zh
    assert detail_translation(article)['translation']['status'] == 'done'
    assert backfill([article.id], dry_run=False, backup_path=tmp_path / 'not-needed.json')['changed'] == 0
    assert not (tmp_path / 'not-needed.json').exists()
    db.refresh(untouched)
    assert 'Peter Sagal' in untouched.content_html
    for field, value in before.items():
        if field not in {'content_html', 'content_html_zh', 'content_text', 'translation'}:
            assert getattr(article, field) == value


def test_backfill_requires_explicit_ids_and_new_backup_before_writing(db, tmp_path, monkeypatch):
    article = create_article(db)
    original = article.content_html
    for ids in ([], ['all']):
        with pytest.raises(ValueError, match='explicit'):
            backfill(ids)
    with pytest.raises(ValueError, match='backup-path'):
        backfill([article.id], dry_run=False)
    with pytest.raises(ValueError, match='not found'):
        backfill(['0' * 32])
    backup = tmp_path / 'existing.json'
    backup.write_text('keep')
    with pytest.raises(FileExistsError):
        backfill([article.id], dry_run=False, backup_path=backup)
    assert backup.read_text() == 'keep'
    db.refresh(article)
    assert article.content_html == original
    monkeypatch.setattr('sys.argv', ['myrss', 'related-links-cleanup', '--dry-run'])
    with pytest.raises(SystemExit, match='2'):
        main()


def test_backfill_refuses_ambiguous_translation_alignment():
    source, zh, translation = make_translation(PROSE + ATLANTIC[0])
    article = SimpleNamespace(content_html=source, content_html_zh='<p>Different structure</p>', translation=translation)
    with pytest.raises(ValueError, match='structures differ'):
        plan_article(article)
    article.content_html_zh = zh
    article.translation = {**translation, 'fingerprint': 'stale'}
    with pytest.raises(ValueError, match='cache is stale'):
        plan_article(article)
