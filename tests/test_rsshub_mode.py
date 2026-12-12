import io
import socket
import ssl

import pytest
from alembic import command
from alembic.config import Config
from sqlalchemy import inspect
from sqlalchemy.orm import Session

from myrss.collector import FetchError, fetch
from myrss.config import settings
from myrss.db import engine
from myrss.github_digest import fetch_candidates
from myrss.models import Feed

RSS = b'<rss version="2.0"><channel><title>Test</title></channel></rss>'


@pytest.fixture
def network(monkeypatch):
    old_url = settings().trusted_rsshub_url
    settings().trusted_rsshub_url = "http://rsshub:1200"
    connected, resolved, requests, sni = [], [], [], []
    responses = []

    class FakeSocket:
        def settimeout(self, value):
            pass

        def connect(self, address):
            connected.append(address)

        def getpeername(self):
            return connected[-1]

        def sendall(self, data):
            requests.append(data)

        def makefile(self, *args):
            return io.BytesIO(responses.pop(0))

        def close(self):
            pass

    class FakeTLS:
        def wrap_socket(self, sock, server_hostname):
            sni.append(server_hostname)
            return sock

    addresses = {
        "rsshub": "172.20.0.5",
        "rsshub.app": "93.184.216.34",
        "rsshub.app.evil.com": "93.184.216.35",
        "evilrsshub.app": "93.184.216.36",
        "example.com": "93.184.216.37",
        "private.local": "10.0.0.5",
        "127.0.0.1": "127.0.0.1",
        "10.0.0.5": "10.0.0.5",
    }

    def resolve(host, port, **kwargs):
        resolved.append((host, port))
        return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", (addresses[host], port))]

    monkeypatch.setattr(socket, "getaddrinfo", resolve)
    monkeypatch.setattr(socket, "socket", lambda *args: FakeSocket())
    monkeypatch.setattr(ssl, "create_default_context", FakeTLS)
    try:
        yield connected, resolved, requests, responses, sni
    finally:
        settings().trusted_rsshub_url = old_url


def ok_response():
    return b"HTTP/1.1 200 OK\r\nContent-Length: " + str(len(RSS)).encode() + b"\r\n\r\n" + RSS


def redirect(location):
    return (
        b"HTTP/1.1 302 Found\r\nLocation: " + location.encode() + b"\r\nContent-Length: 0\r\n\r\n"
    )


@pytest.mark.parametrize(
    "path",
    ["/zhihu/hot", "/bilibili/popular/all", "/github/trending", "/anthropic-sources/research"],
)
def test_whitelisted_alias_connects_pinned_private_instance(network, path):
    connected, resolved, requests, responses, sni = network
    responses.append(ok_response())
    fetched = fetch("https://rsshub.app" + path)
    assert fetched["content"] == RSS
    assert fetched["url"] == "https://rsshub.app" + path
    assert resolved == [("rsshub", 1200)]
    assert connected == [("172.20.0.5", 1200)]
    assert b"Host: rsshub.app" in requests[0]
    assert sni == []


def test_github_digest_candidate_fetch_uses_trusted_alias_origin(network):
    connected, resolved, requests, responses, _ = network
    responses.append(ok_response())
    assert fetch_candidates() == []
    assert resolved == [("rsshub", 1200)]
    assert connected == [("172.20.0.5", 1200)]
    assert b"Host: rsshub.app" in requests[0]


@pytest.mark.parametrize(
    ("url", "host", "port"),
    [
        ("https://rsshub.app/other/path", "rsshub.app", 443),
        ("https://rsshub.app/rsshub/transform?url=http://127.0.0.1", "rsshub.app", 443),
        ("https://rsshub.app:80/zhihu/hot", "rsshub.app", 80),
        ("https://rsshub.app.evil.com/zhihu/hot", "rsshub.app.evil.com", 443),
        ("https://evilrsshub.app/zhihu/hot", "evilrsshub.app", 443),
        ("https://rsshub.app/zhihu/%2e%2e/rsshub/transform", "rsshub.app", 443),
    ],
)
def test_untrusted_alias_variants_use_public_checks(network, url, host, port):
    connected, resolved, _, responses, sni = network
    responses.append(ok_response())
    assert fetch(url)["content"] == RSS
    assert resolved == [(host, port)]
    expected_ip = {
        "rsshub.app": "93.184.216.34",
        "rsshub.app.evil.com": "93.184.216.35",
        "evilrsshub.app": "93.184.216.36",
    }[host]
    assert connected == [(expected_ip, port)]
    assert sni == [host]


@pytest.mark.parametrize(
    "url", ["http://rsshub:1200/zhihu/hot", "http://rsshub/zhihu/hot", "http://10.0.0.5/zhihu/hot"]
)
def test_direct_private_targets_stay_blocked(network, url):
    connected, _, _, _, _ = network
    with pytest.raises(FetchError) as exc:
        fetch(url)
    assert exc.value.code == "blocked_address"
    assert connected == []


@pytest.mark.parametrize(
    "location", ["/bilibili/popular/all", "http://rsshub:1200/bilibili/popular/all"]
)
def test_trusted_redirect_keeps_alias_and_pinned_address(network, location):
    connected, resolved, _, responses, _ = network
    responses.extend([redirect(location), ok_response()])
    assert fetch("https://rsshub.app/zhihu/hot")["url"] == "https://rsshub.app/bilibili/popular/all"
    assert resolved == [("rsshub", 1200)]
    assert connected == [("172.20.0.5", 1200)] * 2


@pytest.mark.parametrize(
    "location",
    [
        "/rsshub/transform",
        "http://rsshub:1200/rsshub/transform",
        "http://private.local/private",
        "http://10.0.0.5/private",
    ],
)
def test_trusted_redirect_rejects_nonwhitelisted_or_private(network, location):
    connected, _, _, responses, _ = network
    responses.append(redirect(location))
    with pytest.raises(FetchError) as exc:
        fetch("https://rsshub.app/zhihu/hot")
    assert exc.value.code == "blocked_address"
    assert connected == [("172.20.0.5", 1200)]


def test_trusted_redirect_to_external_rechecks_public_dns(network):
    connected, resolved, _, responses, sni = network
    responses.extend([redirect("https://example.com/feed"), ok_response()])
    assert fetch("https://rsshub.app/zhihu/hot")["url"] == "https://example.com/feed"
    assert resolved == [("rsshub", 1200), ("example.com", 443)]
    assert connected == [("172.20.0.5", 1200), ("93.184.216.37", 443)]
    assert sni == ["example.com"]


def test_trusted_redirect_external_rebinding_is_blocked(network):
    connected, resolved, _, responses, _ = network
    responses.append(redirect("https://private.local/feed"))
    with pytest.raises(FetchError) as exc:
        fetch("https://rsshub.app/zhihu/hot")
    assert exc.value.code == "blocked_address"
    assert resolved == [("rsshub", 1200), ("private.local", 443)]
    assert connected == [("172.20.0.5", 1200)]


def test_mixed_public_private_dns_is_rejected(network, monkeypatch):
    connected, _, _, _, _ = network
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda host, port, **kwargs: [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", (ip, port))
            for ip in ["93.184.216.37", "127.0.0.1"]
        ],
    )
    with pytest.raises(FetchError) as exc:
        fetch("http://example.com/feed")
    assert exc.value.code == "blocked_address"
    assert connected == []


def test_connected_peer_must_match_pinned_dns(network, monkeypatch):
    connected, _, _, _, _ = network

    class MismatchedSocket:
        def settimeout(self, value):
            pass

        def connect(self, address):
            connected.append(address)

        def getpeername(self):
            return ("127.0.0.1", 1200)

        def close(self):
            pass

    monkeypatch.setattr(socket, "socket", lambda *args: MismatchedSocket())
    with pytest.raises(FetchError) as exc:
        fetch("http://rsshub.app/zhihu/hot")
    assert exc.value.code == "blocked_address"
    assert connected == [("172.20.0.5", 1200)]


def test_resolved_port_must_match_configured_port(network, monkeypatch):
    connected, _, _, _, _ = network
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda *args, **kwargs: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("172.20.0.5", 80))],
    )
    with pytest.raises(FetchError) as exc:
        fetch("http://rsshub.app/zhihu/hot")
    assert exc.value.code == "blocked_address"
    assert connected == []


def test_custom_alias_and_route_whitelist(network):
    old_alias = settings().trusted_rsshub_alias_host
    old_prefixes = settings().trusted_rsshub_route_prefixes
    connected, resolved, _, responses, _ = network
    settings().trusted_rsshub_alias_host = "rss.example.org"
    settings().trusted_rsshub_route_prefixes = ["/github"]
    try:
        responses.append(ok_response())
        assert fetch("http://rss.example.org/github/trending")["content"] == RSS
        assert resolved == [("rsshub", 1200)]
        assert connected == [("172.20.0.5", 1200)]
    finally:
        settings().trusted_rsshub_alias_host = old_alias
        settings().trusted_rsshub_route_prefixes = old_prefixes


@pytest.mark.parametrize("prefixes", [["/"], ["/rsshub"], ["/rsshub/transform"], ["/zhihu/.."]])
def test_proxy_or_ambiguous_prefix_config_fails_closed(network, prefixes):
    old = settings().trusted_rsshub_route_prefixes
    settings().trusted_rsshub_route_prefixes = prefixes
    try:
        with pytest.raises(FetchError) as exc:
            fetch("http://rsshub.app/zhihu/hot")
        assert exc.value.code == "trusted_rsshub_config_error"
    finally:
        settings().trusted_rsshub_route_prefixes = old


def test_collection_mode_migration_upgrade_downgrade(database):
    with Session(engine()) as db:
        db.add(Feed(feed_url="https://example.com/pre-migration"))
        db.commit()
    config = Config("alembic.ini")
    try:
        command.downgrade(config, "4fb0826bd568")
        assert "collection_mode" not in {c["name"] for c in inspect(engine()).get_columns("feeds")}
        command.upgrade(config, "head")
        with engine().connect() as connection:
            assert (
                connection.exec_driver_sql(
                    "SELECT collection_mode FROM feeds WHERE feed_url = 'https://example.com/pre-migration'"
                ).scalar_one()
                == "rss"
            )
        command.downgrade(config, "4fb0826bd568")
        assert "browser_target_url" not in {
            c["name"] for c in inspect(engine()).get_columns("feeds")
        }
    finally:
        command.upgrade(config, "head")
