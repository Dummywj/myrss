from datetime import UTC, datetime

import pytest
from test_browser_worker import browser_sub, offline_browser_dns  # noqa: F401
from test_collection import refresh

from myrss.models import Feed, FeedTask
from myrss.precheck import Precheck, RiskControl, sign, source
from myrss.worker import claim_task


def checker(request):
    return Precheck(request=request, clock=lambda: 2000000000, sleep=lambda _: None)


def test_signed_bilibili_skip_and_new():
    calls = []

    def http(platform, endpoint, params):
        calls.append((endpoint, params))
        if endpoint.endswith('/nav'):
            return {'data': {'wbi_img': {'img_url': 'https://x/' + 'a'*32 + '.png',
                                       'sub_url': 'https://x/' + 'b'*32 + '.png'}}}
        assert len(params['w_rid']) == 32 and params['order'] == 'pubdate'
        return {'data': {'list': {'vlist': [{'created': 1900000000}]}}}

    gate = checker(http)
    assert gate.check('https://space.bilibili.com/123/video', datetime.fromtimestamp(1900000000, UTC))[0] == 'skip'
    assert gate.check('https://space.bilibili.com/123/video', None)[0] == 'updated'
    assert len(calls) == 3  # WBI key cached.
    assert sign({'mid': '1'}, 'key', 10) == sign({'mid': '1'}, 'key', 10)


def test_zhihu_activities_and_empty_and_invalid():
    gate = checker(lambda *a: {'data': [{'created_time': 1900000000, 'created': 1900000000}]})
    url = 'https://www.zhihu.com/people/example/activities'
    assert gate.check(url, datetime.fromtimestamp(1900000001, UTC))[0] == 'skip'
    assert gate.check(url, datetime.fromtimestamp(1800000000, UTC))[0] == 'updated'
    gate = checker(lambda *a: {'data': [], 'paging': {'is_end': True}})
    assert gate.check(url, datetime.fromtimestamp(1800000000, UTC))[0] == 'skip'
    gate = checker(lambda *a: {'data': [{'created_time': 'bad'}]})
    assert gate.check(url, None)[0] == 'fallback'
    assert gate.check(url, None)[0] == 'defer'


def test_circuit_stops_http_and_limits_fallback():
    calls = []

    def http(*args):
        calls.append(args)
        raise RiskControl()

    gate = checker(http)
    url = 'https://www.zhihu.com/people/example/activities'
    assert gate.check(url, None)[0] == 'fallback'
    assert gate.check(url, None)[0] == 'defer'
    assert len(calls) == 1
    assert source('https://evil.test/people/foo') is None
    assert gate.check('https://example.com', None)[0] == 'unsupported'


def test_http_risk_and_no_redirect(tmp_path, monkeypatch):
    from urllib.error import HTTPError

    import myrss.precheck as module

    (tmp_path / 'zhihu.json').write_text('{"cookies": {"a": "secret"}}')
    (tmp_path / 'zhihu.json').chmod(0o600)

    class Opener:
        def open(self, *args, **kwargs):
            raise HTTPError('https://www.zhihu.com', 412, 'blocked', {}, None)

    monkeypatch.setattr(module, 'build_opener', lambda *args: Opener())
    with pytest.raises(RiskControl):
        Precheck(credentials=tmp_path).http('zhihu', '/api/v4/members/u/activities', {})
    assert module.NoRedirect().redirect_request(None, None, None, None, None, None) is None


def test_skip_completes_without_browser(client, auth, db, monkeypatch):
    from myrss.browser_worker import execute_browser_task
    from myrss.config import settings

    monkeypatch.setattr(settings(), 'browser_worker_enabled', True)
    sub = browser_sub(client, auth, db)
    feed = db.get(Feed, sub['feed_id'])
    feed.collect_since = datetime(2026, 11, 1, tzinfo=UTC)
    db.commit()
    refresh(client, auth)
    claimed = claim_task('browser')
    boundaries = []
    monkeypatch.setattr('myrss.precheck.precheck.check', lambda url, boundary: (boundaries.append(boundary) or 'skip', 0))
    execute_browser_task(claimed, lambda *a, **k: pytest.fail('browser must be skipped'))
    db.expire_all()
    assert db.get(FeedTask, claimed[0]).status == 'succeeded'
    assert db.get(Feed, feed.id).last_success_at is not None
    assert boundaries == [feed.collect_since]


def test_defer_releases_lease(client, auth, db, monkeypatch):
    from myrss.browser_worker import execute_browser_task
    from myrss.config import settings

    monkeypatch.setattr(settings(), 'browser_worker_enabled', True)
    browser_sub(client, auth, db)
    refresh(client, auth)
    claimed = claim_task('browser')
    monkeypatch.setattr('myrss.precheck.precheck.check', lambda *a: ('defer', 60))
    execute_browser_task(claimed, lambda *a, **k: pytest.fail('deferred'))
    db.expire_all()
    task = db.get(FeedTask, claimed[0])
    assert task.status == 'queued' and task.lease_until is None and task.attempts == 0
    assert claim_task('browser') is None
