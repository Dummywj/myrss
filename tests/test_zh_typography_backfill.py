import json
from datetime import UTC, datetime

from sqlalchemy import event

from myrss.cli import main
from myrss.db import engine
from myrss.models import Article, Feed
from myrss.zh_typography_backfill import backfill


def test_backfill_dry_run_updates_only_changed_fields_and_is_idempotent(db, monkeypatch, capsys):
    feed = Feed(feed_url='https://example.com/typography')
    db.add(feed)
    db.flush()
    stamp = datetime(2026, 1, 1, tzinfo=UTC)
    article = Article(feed_id=feed.id, summary='', dedupe_key='changed', title='Original, title',
                      title_zh='中文, 标题', summary_zh='缓存,因为AI',
                      content_html_zh='<p>中文.</p><code>中文,AI</code>',
                      translation={'fingerprint': 'unchanged', 'blocks': []},
                      stage='published', published_at=stamp, published_to_clients_at=stamp)
    unchanged = Article(feed_id=feed.id, summary='', dedupe_key='same', title='Original', title_zh='已有，标点')
    empty = Article(feed_id=feed.id, summary='', dedupe_key='empty', title='Empty')
    db.add_all([article, unchanged, empty])
    db.commit()
    before = {c.name: getattr(article, c.name) for c in Article.__table__.columns}
    monkeypatch.setattr('sys.argv', ['myrss', 'zh-typography-backfill', '--dry-run'])
    main()
    assert json.loads(capsys.readouterr().out) == {
        'dry_run': True, 'scanned': 2, 'changed': 1, 'updated': 0,
        'title_zh': 1, 'summary_zh': 1, 'content_html_zh': 1,
    }
    db.refresh(article)
    assert article.title_zh == before['title_zh']
    updates = []

    def record(conn, cursor, statement, params, context, executemany):
        if statement.startswith('UPDATE articles'):
            updates.append(statement)

    event.listen(engine(), 'before_cursor_execute', record)
    try:
        monkeypatch.setattr('sys.argv', ['myrss', 'zh-typography-backfill'])
        main()
        assert json.loads(capsys.readouterr().out)['updated'] == 1
        assert backfill()['changed'] == 0
    finally:
        event.remove(engine(), 'before_cursor_execute', record)
    assert len(updates) == 1
    db.refresh(article)
    assert article.title_zh == '中文，标题'
    assert article.summary_zh == '缓存，因为 AI'
    assert article.content_html_zh == '<p>中文。</p><code>中文,AI</code>'
    for field, old in before.items():
        if field not in {'title_zh', 'summary_zh', 'content_html_zh'}:
            assert getattr(article, field) == old
