import io
import socket
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime, timedelta
from email.utils import format_datetime

import pytest
from sqlalchemy import func, select

from myrss.auth import digest
from myrss.collector import FetchError, fetch, parse_feed
from myrss.models import ApiToken, Article, Feed, FeedTask, User, now
from myrss.worker import claim_task, execute_task, summarize


def rss(count=3, text="Body", published_at=None):
    stamp = format_datetime(published_at or datetime.now(UTC) + timedelta(seconds=1))
    items = "".join(
        f'<item><pubDate>{stamp}</pubDate><guid>{i}</guid><title>Article {i}</title><link>https://example.com/{i}</link><description><![CDATA[<p>{text}</p><script>alert(1)</script><a href="javascript:alert(1)">bad</a>]]></description></item>'
        for i in range(count)
    )
    return ('<rss version="2.0"><channel><title>Test</title>' + items + "</channel></rss>").encode()


def result(content=None):
    return {
        "unchanged": False,
        "content": content or rss(),
        "url": "https://example.com/rss",
        "etag": '"v1"',
        "last_modified": None,
    }


def subscribe(client, auth, url="https://example.com/rss"):
    response = client.post("/api/v1/subscriptions", headers=auth, json={"feed_url": url})
    assert response.status_code == 201, response.text
    sub = response.json()
    assert sub["initial_refresh_job_id"] is None
    # Collection tests explicitly enqueue through the administrator endpoint.
    sub["initial_refresh_job_id"] = refresh(client, auth)
    return sub


def refresh(client, auth):
    response = client.post("/api/v1/refresh-jobs", headers=auth, json={})
    assert response.status_code == 202, response.text
    return response.json()["id"]


@pytest.mark.unlocked
def test_full_collection_update_and_state(client, auth, db):
    sub = subscribe(client, auth)
    execute_task(claim_task(), lambda *args: result())
    summarize()
    assert (
        client.get("/api/v1/jobs/" + sub["initial_refresh_job_id"], headers=auth).json()["status"]
        == "succeeded"
    )
    articles = client.get("/api/v1/articles", headers=auth).json()["items"]
    assert len(articles) == 3
    article = articles[0]
    detail = client.get("/api/v1/articles/" + article["id"], headers=auth).json()
    assert "<script" not in detail["content_html"] and "javascript:" not in detail["content_html"]
    assert (
        client.patch(
            "/api/v1/articles/" + article["id"] + "/state",
            headers=auth,
            json={"is_read": True, "is_starred": True},
        ).status_code
        == 200
    )
    job = refresh(client, auth)
    execute_task(claim_task(), lambda *args: result(rss(4, "Updated")))
    summarize()
    assert db.scalar(select(func.count()).select_from(Article)) == 4
    assert client.get("/api/v1/jobs/" + job, headers=auth).json()["result"]["new_articles"] == 1
    detail = client.get("/api/v1/articles/" + article["id"], headers=auth).json()
    assert detail["is_read"] and detail["is_starred"] and "Updated" in detail["content_text"]
    job = refresh(client, auth)
    seen = []

    def unchanged(*args):
        seen.append(args)
        return {"unchanged": True}

    execute_task(claim_task(), unchanged)
    summarize()
    assert seen[0][1] == '"v1"'
    assert client.get("/api/v1/jobs/" + job, headers=auth).json()["result"]["new_articles"] == 0
    assert client.delete("/api/v1/subscriptions/" + sub["id"], headers=auth).status_code == 204
    assert client.get("/api/v1/articles", headers=auth).json()["items"] == []
    assert len(client.get("/api/v1/articles?is_starred=true", headers=auth).json()["items"]) == 1
    assert client.get("/api/v1/articles/" + article["id"], headers=auth).status_code == 200
    other = next(a for a in articles if a["id"] != article["id"])
    assert client.get("/api/v1/articles/" + other["id"], headers=auth).status_code == 404


def test_retry_and_partial_failure(client, auth, db):
    subscribe(client, auth)
    subscribe(client, auth, "https://other.example/rss")
    job = refresh(client, auth)
    task = claim_task()

    def timeout(*args):
        raise FetchError("fetch_timeout", "timeout", True, 120)

    execute_task(task, timeout)
    pending = db.get(FeedTask, task[0])
    assert pending.status == "queued" and pending.available_at > now() + timedelta(seconds=100)
    second = claim_task()
    assert second and second[0] != task[0]
    execute_task(second, lambda *args: result())
    for _ in range(2):
        pending.available_at = now() - timedelta(seconds=1)
        db.commit()
        execute_task(claim_task(), timeout)
        db.refresh(pending)
    summarize()
    response = client.get("/api/v1/jobs/" + job, headers=auth).json()
    assert response["status"] == "partial_failed"
    assert response["progress"] == {"total": 2, "completed": 2, "succeeded": 1, "failed": 1}


def test_recovery_fences_stale_result(client, auth, db):
    subscribe(client, auth)
    old = claim_task()
    task = db.get(FeedTask, old[0])
    task.lease_until = now() - timedelta(seconds=1)
    db.commit()
    current = claim_task()
    assert current[0] == old[0] and current[1] > old[1]
    execute_task(old, lambda *args: result(rss(5)))
    assert db.scalar(select(func.count()).select_from(Article)) == 0
    execute_task(current, lambda *args: result(rss(2)))
    assert db.scalar(select(func.count()).select_from(Article)) == 2


def test_pagination_and_ownership(client, auth, db):
    subscribe(client, auth)
    # Refreshing the fixture must not move existing articles across the cursor's date.
    published_at = now() + timedelta(seconds=1)
    execute_task(claim_task(), lambda *args: result(rss(published_at=published_at)))
    original_ids = sorted(db.scalars(select(Article.id)))
    first = client.get("/api/v1/articles?limit=2", headers=auth).json()
    # A later insert must not enter the existing pagination window.
    task_job = refresh(client, auth)
    execute_task(claim_task(), lambda *args: result(rss(4, published_at=published_at)))
    second = client.get(
        "/api/v1/articles", headers=auth, params={"limit": 2, "cursor": first["next_cursor"]}
    ).json()
    assert len(second["items"]) == 1 and second["next_cursor"] is None
    assert [a["id"] for a in first["items"] + second["items"]] == original_ids
    assert (
        client.get(
            "/api/v1/articles",
            headers=auth,
            params={"cursor": first["next_cursor"], "is_read": True},
        ).status_code
        == 400
    )
    user = User(name="other")
    db.add(user)
    db.flush()
    db.add(ApiToken(owner_id=user.id, digest=digest("other"), name="other"))
    db.commit()
    other = {"Authorization": "Bearer other"}
    assert client.get("/api/v1/articles", headers=other).json()["items"] == []
    assert (
        client.get("/api/v1/articles/" + first["items"][0]["id"], headers=other).status_code == 404
    )
    assert client.get("/api/v1/jobs/" + task_job, headers=other).status_code == 404


def test_concurrent_claims_respect_domain(client, auth):
    subscribe(client, auth)
    subscribe(client, auth, "https://example.com/another")
    with ThreadPoolExecutor(max_workers=2) as pool:
        claimed = list(pool.map(lambda _: claim_task(), range(2)))
    assert sum(t is not None for t in claimed) == 1


def test_invalid_feed_does_not_advance_validators(client, auth, db):
    sub = subscribe(client, auth)
    execute_task(claim_task(), lambda *args: result(b"<html>blocked</html>"))
    feed = db.get(Feed, sub["feed_id"])
    assert feed.etag is None and feed.refresh_status == "error"
    assert feed.last_error["code"] == "invalid_feed"


def test_atom_and_missing_dates():
    atom = b'<feed xmlns="http://www.w3.org/2005/Atom"><title>A</title><entry><id>1</id><title>Hello</title><link href="https://example.com/1"/><content type="html">&lt;p&gt;body&lt;/p&gt;</content></entry></feed>'
    parsed = parse_feed(atom, "https://example.com/feed")
    assert len(parsed["entries"]) == 1
    assert parsed["entries"][0]["published_at"] is None
    with pytest.raises(FetchError):
        parse_feed(b'<!DOCTYPE rss [<!ENTITY x "bad">]><rss/>', "https://example.com")


def test_network_pinning_and_redirect_guard(monkeypatch):
    connected, sent, resolved = [], [], []

    class FakeSocket:
        def settimeout(self, value):
            pass

        def connect(self, address):
            connected.append(address)

        def getpeername(self):
            return connected[-1]

        def sendall(self, data):
            sent.append(data)

        def makefile(self, *args):
            return io.BytesIO(
                b"HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1/private\r\nContent-Length: 0\r\n\r\n"
            )

        def close(self):
            pass

    def resolve(host, port, **kwargs):
        resolved.append(host)
        return [
            (
                socket.AF_INET,
                socket.SOCK_STREAM,
                6,
                "",
                ("93.184.216.34" if host == "example.com" else "127.0.0.1", port),
            )
        ]

    monkeypatch.setattr(socket, "getaddrinfo", resolve)
    monkeypatch.setattr(socket, "socket", lambda *args: FakeSocket())
    with pytest.raises(FetchError, match="不允许"):
        fetch("http://example.com/feed")
    assert connected == [("93.184.216.34", 80)]
    assert resolved == ["example.com", "127.0.0.1"]
    assert b"Host: example.com" in sent[0]


def test_live_loopback_is_blocked():
    with pytest.raises(FetchError, match="不允许"):
        fetch("http://127.0.0.1/")


@pytest.mark.parametrize("policy_wait", [0, 30])
def test_proxy_tunnels_to_vetted_ip_and_rechecks_redirect(monkeypatch, policy_wait):
    from myrss.config import settings

    tunnels, requests = [], []
    clock = [100.0]
    monkeypatch.setattr("myrss.collector.time.monotonic", lambda: clock[0])

    def policy(url):
        clock[0] += policy_wait

    from types import SimpleNamespace
    monkeypatch.setattr("myrss.collector.ssl.create_default_context", lambda:
                        SimpleNamespace(wrap_socket=lambda sock, server_hostname: sock))

    class Socket:
        def getpeername(self):
            return ("127.0.0.1", 7890)

        def settimeout(self, timeout):
            pass

        def close(self):
            pass

    class Connection:
        def __init__(self, host, port, **kwargs):
            self.host, self.port = host, port

        def set_tunnel(self, host, port):
            tunnels.append((self.host, self.port, host, port))

        def connect(self):
            self.sock = Socket()

        def request(self, method, path, headers):
            requests.append((self.host, path))
            assert headers["Host"] == "example.com"

        def getresponse(self):
            class Response:
                status = 302

                def getheader(self, key):
                    return "http://127.0.0.1/private" if key == "Location" else None
            return Response()

        def close(self):
            pass

    monkeypatch.setattr(settings(), "fetch_proxy", "http://127.0.0.1:7890")
    monkeypatch.setattr("myrss.collector.proxy_addresses", lambda host, port, timeout, proxy:
                        [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))]
                        if host == "example.com" else
                        (_ for _ in ()).throw(FetchError("blocked_address", "不允许")))
    monkeypatch.setattr("myrss.collector.http.client.HTTPConnection", Connection)
    monkeypatch.setattr(socket, "getaddrinfo", lambda host, port, **kwargs: [
        (socket.AF_INET, socket.SOCK_STREAM, 6, "",
         ("93.184.216.34" if host == "example.com" else "127.0.0.1", port))
    ])
    with pytest.raises(FetchError, match="不允许"):
        fetch("https://example.com/feed", public_only=True, before_request=policy)
    assert tunnels == [("127.0.0.1", 7890, "93.184.216.34", 443)]
    assert requests == [("example.com", "/feed")]


def test_proxy_dns_ignores_poisoned_local_dns_and_rejects_private_answers(monkeypatch):
    import io
    import json

    from myrss.collector import proxy_addresses

    answers = ["209.216.230.207"]
    calls = []

    class Opener:
        def open(self, request, timeout):
            calls.append((request.full_url, timeout))
            return io.BytesIO(json.dumps({"Status": 0, "Answer": [
                {"type": 1, "data": value} for value in answers
            ]}).encode())

    monkeypatch.setattr("myrss.collector.build_opener", lambda *a: Opener())
    monkeypatch.setattr(socket, "getaddrinfo", lambda *a, **k: pytest.fail("local DNS used"))
    assert proxy_addresses("news.ycombinator.com", 443, 3, "http://proxy:7890")[0][4] == (
        "209.216.230.207", 443
    )
    assert calls == [("https://cloudflare-dns.com/dns-query?name=news.ycombinator.com&type=A", 3)]
    answers.append("127.0.0.1")
    with pytest.raises(FetchError, match="不允许"):
        proxy_addresses("example.com", 443, 3, "http://proxy:7890")
    with pytest.raises(FetchError, match="不允许"):
        proxy_addresses("169.254.169.254", 80, 3, "http://proxy:7890")
