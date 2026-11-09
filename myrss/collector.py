"""Bounded HTTP collector with destination addresses pinned before connecting."""

import calendar
import hashlib
import http.client
import ipaddress
import json
import re
import socket
import ssl
import time
import zlib
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from email.utils import parsedate_to_datetime
from html import unescape
from html.parser import HTMLParser
from urllib.parse import urlencode, urljoin, urlsplit, urlunsplit
from urllib.request import ProxyHandler, Request, build_opener

import feedparser
from defusedxml.ElementTree import fromstring

from myrss.config import settings
from myrss.display import display_metadata, first_image, image_referer, sanitize_html
from myrss.errors import Problem
from myrss.service import normalize_url

DNS = ThreadPoolExecutor(max_workers=5, thread_name_prefix="dns")
MAX_BYTES = 10 * 1024 * 1024


class FetchError(Exception):
    def __init__(self, code, message, retryable=False, retry_after=0, http_status=None):
        super().__init__(message)
        self.http_status = http_status
        self.code, self.message = code, message
        self.retryable, self.retry_after = retryable, retry_after

    def json(self):
        return {"code": self.code, "message": self.message}


def resolved_addresses(host, port, timeout, *, trusted=False):
    try:
        addresses = DNS.submit(socket.getaddrinfo, host, port, type=socket.SOCK_STREAM).result(
            timeout=timeout
        )
    except (OSError, TimeoutError):
        raise FetchError("dns_error", "域名解析失败", True) from None
    for _, _, _, _, address in addresses:
        ip = ipaddress.ip_address(address[0])
        if address[1] != port:
            raise FetchError("blocked_address", "解析地址与请求端口不一致")
        mapped = getattr(ip, "ipv4_mapped", None)
        if not trusted and (
            not ip.is_global
            or ip.is_multicast
            or (mapped and not mapped.is_global)
            or (
                ip.version == 6
                and (
                    ip.sixtofour
                    or ip.teredo
                    or ip in ipaddress.ip_network("64:ff9b::/96")
                    or ip in ipaddress.ip_network("64:ff9b:1::/48")
                )
            )
        ):
            raise FetchError("blocked_address", "订阅地址指向不允许访问的网络")
    if not addresses:
        raise FetchError("dns_error", "域名没有可用地址", True)
    return addresses


def proxy_addresses(host, port, timeout, proxy):
    """Resolve through the trusted proxy, avoiding poisoned local destination DNS.

    The fixed HTTPS resolver is infrastructure, not an article-controlled URL.
    CONNECT still uses only validated public IPs, including after redirects.
    """
    try:
        literal = ipaddress.ip_address(host)
    except ValueError:
        literal = None
    try:
        if literal is not None:
            ips = [literal]
        else:
            query = urlencode({"name": host, "type": "A"})
            request = Request(
                "https://cloudflare-dns.com/dns-query?" + query,
                headers={"Accept": "application/dns-json", "User-Agent": "myrss/0.1 RSS reader"},
            )
            opener = build_opener(ProxyHandler({"https": proxy}))
            with opener.open(request, timeout=timeout) as response:
                payload = response.read(65537)
            if len(payload) > 65536:
                raise ValueError()
            answer = json.loads(payload)
            if answer.get("Status") != 0:
                raise ValueError()
            ips = [ipaddress.ip_address(a["data"]) for a in answer.get("Answer", [])
                   if a.get("type") == 1]
        if not ips:
            raise ValueError()
    except (OSError, ValueError, KeyError):
        raise FetchError("dns_error", "代理域名解析失败", True) from None
    for ip in ips:
        if not ip.is_global or ip.is_multicast or getattr(ip, "ipv4_mapped", None) or (
            ip.version == 6 and (ip.sixtofour or ip.teredo
                                or ip in ipaddress.ip_network("64:ff9b::/96")
                                or ip in ipaddress.ip_network("64:ff9b:1::/48"))
        ):
            raise FetchError("blocked_address", "订阅地址指向不允许访问的网络")
    return [(socket.AF_INET if ip.version == 4 else socket.AF_INET6,
             socket.SOCK_STREAM, socket.IPPROTO_TCP, "", (str(ip), port)) for ip in ips]


def public_addresses(host, port, timeout):
    return resolved_addresses(host, port, timeout)


def trusted_rsshub():
    """Read an operator-provided exact origin; invalid config fails closed."""
    config = settings()
    if not config.trusted_rsshub_url:
        return None
    try:
        origin = urlsplit(config.trusted_rsshub_url)
        alias = config.trusted_rsshub_alias_host.encode("idna").decode().lower()
        prefixes = tuple(config.trusted_rsshub_route_prefixes)
        if (
            not config.trusted_rsshub_id
            or origin.scheme not in {"http", "https"}
            or not origin.hostname
            or origin.port is None
            or origin.username
            or origin.password
            or origin.path not in {"", "/"}
            or origin.query
            or origin.fragment
            or not alias
            or any(c in alias for c in ":/@?#")
            or not prefixes
            or any(not re.fullmatch(r"/[a-z][a-z0-9_-]*", p) or p == "/rsshub" for p in prefixes)
        ):
            raise ValueError()
    except (ValueError, UnicodeError):
        raise FetchError("trusted_rsshub_config_error", "受信 RSSHub 配置无效") from None
    return origin, alias, prefixes


def allowed_rsshub_path(path, prefixes):
    # Encoded separators/dot segments can be reinterpreted by the upstream router.
    if (
        "%" in path
        or chr(92) in path
        or "//" in path
        or any(segment in {".", ".."} for segment in path.split("/"))
    ):
        return False
    return any(path == prefix or path.startswith(prefix + "/") for prefix in prefixes)


def trusted_alias(target, instance):
    if instance is None:
        return False
    _, alias, prefixes = instance
    default_port = 443 if target.scheme == "https" else 80
    return (
        target.hostname == alias
        and target.port in {None, default_port}
        and allowed_rsshub_path(target.path, prefixes)
    )


def retry_delay(value):
    try:
        return min(3600, max(0, int(value)))
    except (TypeError, ValueError):
        try:
            return min(
                3600, max(0, (parsedate_to_datetime(value) - datetime.now(UTC)).total_seconds())
            )
        except (TypeError, ValueError, OverflowError):
            return 0


def fetch(url, etag=None, last_modified=None, *, image=False, public_only=False, before_request=None, accept=None,
          referer=None):
    deadline = time.monotonic() + (60 if image else 30)
    limit = settings().image_max_bytes if image else MAX_BYTES
    page_referer = referer
    instance = None if image or public_only else trusted_rsshub()
    redirected_from_trusted = False
    trusted_addresses = None
    for _ in range(6):
        if time.monotonic() >= deadline:
            raise FetchError("fetch_timeout", "订阅源请求超时", True)
        connection = None
        try:
            url = normalize_url(url)
            target = urlsplit(url)
            if before_request:
                waiting_since = time.monotonic()
                before_request(url)
                # robots retrieval and its crawl delay have their own bounds;
                # neither should consume the article's network time budget.
                deadline += time.monotonic() - waiting_since
                if time.monotonic() >= deadline:
                    raise FetchError("fetch_timeout", "原文请求等待超时", True)
            # An explicit referer opts one image fetch into any public host, via the proxy.
            referer = (page_referer or image_referer(url)) if image else None
            trusted = trusted_alias(target, instance)
            if (
                redirected_from_trusted
                and instance
                and target.hostname == instance[1]
                and not trusted
            ):
                raise FetchError("blocked_address", "RSSHub 重定向超出允许的路由")
            destination = instance[0] if trusted else target
            port = destination.port or (443 if destination.scheme == "https" else 80)
            proxy = (
                settings().fetch_proxy if not trusted and (not image or page_referer) else None
            )
            proxy_parts = urlsplit(proxy) if proxy else None
            if proxy_parts and (
                proxy_parts.scheme != "http" or not proxy_parts.hostname
                or proxy_parts.username or proxy_parts.password
                or proxy_parts.path not in {"", "/"} or proxy_parts.query or proxy_parts.fragment
            ):
                raise FetchError("proxy_config_error", "HTTP 代理配置无效")
            if trusted and trusted_addresses is not None:
                addresses = trusted_addresses
            elif proxy:
                addresses = proxy_addresses(
                    destination.hostname, port,
                    min(10, max(0.01, deadline - time.monotonic())), proxy,
                )
            else:
                addresses = resolved_addresses(
                    destination.hostname, port,
                    min(10, max(0.01, deadline - time.monotonic())), trusted=trusted,
                )
                if trusted:
                    trusted_addresses = addresses
            sock = None
            for family, kind, proto, _, address in addresses:
                try:
                    timeout = min(10, max(0.01, deadline - time.monotonic()))
                    if proxy_parts:
                        # Tunnel to the validated IP, retaining destination TLS SNI below.
                        # The operator's proxy is trusted; redirect targets still get vetted.
                        tunnel = http.client.HTTPConnection(
                            proxy_parts.hostname, proxy_parts.port or 80, timeout=timeout
                        )
                        connection = tunnel
                        tunnel.set_tunnel(address[0], port)
                        tunnel.connect()
                        sock = tunnel.sock
                    else:
                        sock = socket.socket(family, kind, proto)
                        sock.settimeout(timeout)
                        sock.connect(address)
                    peer = sock.getpeername()
                    if not proxy_parts and (
                        ipaddress.ip_address(peer[0]) != ipaddress.ip_address(address[0])
                        or peer[1] != port
                    ):
                        sock.close()
                        raise FetchError("blocked_address", "连接地址与已校验的地址不一致")
                    if destination.scheme == "https":
                        sock = ssl.create_default_context().wrap_socket(
                            sock, server_hostname=destination.hostname
                        )
                    break
                except OSError:
                    if sock:
                        sock.close()
                    sock = None
            if sock is None:
                raise FetchError("connection_error", "无法连接订阅源", True)
            # The socket is connected to a vetted IP; HTTP Host and TLS SNI retain the domain.
            connection = http.client.HTTPConnection(destination.hostname, port)
            connection.sock = sock
            headers = {
                "User-Agent": "myrss/0.1 RSS reader",
                # HTTPConnection wraps an already TLS-connected socket and otherwise
                # adds :443 as though this were non-default plain HTTP.
                "Host": target.netloc,
                "Accept-Encoding": "gzip",
                "Accept": "application/atom+xml, application/rss+xml, application/xml, text/xml",
            }
            if accept:
                headers["Accept"] = accept
            if image:
                headers["Accept"] = "image/avif,image/webp,image/png,image/jpeg,image/gif"
                headers["Referer"] = referer
            if trusted:
                headers["Host"] = target.netloc
            if etag:
                headers["If-None-Match"] = etag
            if last_modified:
                headers["If-Modified-Since"] = last_modified
            connection.request(
                "GET", target.path + ("?" + target.query if target.query else ""), headers=headers
            )
            sock.settimeout(max(0.01, deadline - time.monotonic()))
            response = connection.getresponse()
            if response.status in {301, 302, 303, 307, 308}:
                location = response.getheader("Location")
                if not location:
                    raise FetchError("http_error", "重定向缺少目标地址")
                next_url = urljoin(url, location)
                if trusted and instance:
                    redirect = urlsplit(next_url)
                    origin, alias, prefixes = instance
                    if redirect.username or redirect.password:
                        raise FetchError("blocked_address", "重定向目标包含不允许的认证信息")
                    if (
                        redirect.scheme == origin.scheme
                        and redirect.hostname == origin.hostname
                        and redirect.port == origin.port
                    ):
                        if not allowed_rsshub_path(redirect.path, prefixes):
                            raise FetchError("blocked_address", "RSSHub 重定向超出允许的路由")
                        next_url = urlunsplit(
                            (target.scheme, target.netloc, redirect.path, redirect.query, "")
                        )
                    elif redirect.hostname == alias and not trusted_alias(redirect, instance):
                        raise FetchError("blocked_address", "RSSHub 重定向超出允许的路由")
                redirected_from_trusted = trusted
                url = next_url
                continue
            if response.status == 304:
                return {"unchanged": True}
            if response.status != 200:
                raise FetchError(
                    "rate_limited" if response.status == 429 else "http_error",
                    f"订阅源返回 HTTP {response.status}",
                    response.status == 429 or response.status in {500, 502, 503, 504},
                    retry_delay(response.getheader("Retry-After")),
                    http_status=response.status,
                )
            content_type = response.getheader("Content-Type", "").split(";")[0].lower()
            if image and content_type not in {
                "image/jpeg", "image/png", "image/gif", "image/webp", "image/avif", "image/svg+xml",
                "image/heic", "image/heif"
            }:
                raise FetchError("invalid_image", "图片响应类型不受支持")
            encoding = response.getheader("Content-Encoding", "identity").lower()
            if encoding not in {"identity", "gzip"}:
                raise FetchError("unsupported_encoding", "订阅源返回不支持的压缩编码")
            decoder = zlib.decompressobj(16 + zlib.MAX_WBITS) if encoding == "gzip" else None
            content, transferred = bytearray(), 0
            while True:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError()
                sock.settimeout(remaining)
                chunk = response.read1(65536)
                if not chunk:
                    break
                transferred += len(chunk)
                if transferred > limit:
                    raise FetchError("response_too_large", "订阅源响应过大")
                if decoder:
                    chunk = decoder.decompress(chunk, limit - len(content) + 1)
                content.extend(chunk)
                if len(content) > limit:
                    raise FetchError("response_too_large", "订阅源解压后内容过大")
            if decoder and (not decoder.eof or decoder.unused_data):
                raise FetchError("invalid_feed", "压缩内容不完整或包含额外数据")
            return {
                "unchanged": False,
                "content": bytes(content),
                "content_type": content_type,
                "url": url,
                "etag": response.getheader("ETag"),
                "last_modified": response.getheader("Last-Modified"),
            }
        except Problem:
            raise FetchError("blocked_address", "订阅地址或重定向目标不被允许") from None
        except TimeoutError:
            raise FetchError("fetch_timeout", "订阅源请求超时", True) from None
        except (OSError, http.client.HTTPException, zlib.error):
            raise FetchError("network_error", "订阅源网络或响应异常", True) from None
        finally:
            if connection:
                connection.close()
    raise FetchError("too_many_redirects", "订阅源重定向次数超过上限")


class TextExtractor(HTMLParser):
    def __init__(self):
        super().__init__()
        self.parts = []

    def handle_data(self, data):
        self.parts.append(data)


def plain(value):
    parser = TextExtractor()
    parser.feed(value or "")
    return unescape(" ".join(parser.parts)).strip()


def safe_url(value, base):
    if not value:
        return None
    value = urljoin(base, value)
    try:
        return normalize_url(value)
    except Problem:
        return None


def parse_feed(content, base):
    try:
        root = fromstring(content, forbid_dtd=True)
        if root.tag.split("}")[-1].lower() not in {"rss", "feed", "rdf"}:
            raise ValueError()
    except Exception:
        raise FetchError("invalid_feed", "响应不是有效的 RSS / Atom XML") from None
    parsed = feedparser.parse(content, sanitize_html=False, resolve_relative_uris=False)
    if not parsed.version:
        raise FetchError("invalid_feed", "无法识别订阅格式")
    entries = []
    for entry in parsed.entries:
        from myrss.aggregator import SHORT_FORM_PLATFORMS, footer, self_post_body, stub, teaser

        content_value = next(
            (x.get("value") for x in entry.get("content", []) if x.get("value")), None
        )
        content_value = content_value or entry.get("summary")
        url = safe_url(entry.get("link"), base)
        html = sanitize_html(content_value, url or base)
        thumbnails = entry.get("media_thumbnail", []) + entry.get("media_content", [])
        enclosures = [x for x in entry.get("links", []) if x.get("rel") == "enclosure"]
        candidates = [x.get("url") for x in entry.get("media_thumbnail", [])] + [
            x.get("url") for x in entry.get("media_content", [])
            if x.get("medium") == "image" or x.get("type", "").startswith("image/")
        ] + [
            x.get("href") for x in enclosures if x.get("type", "").startswith("image/")
        ]
        video = any(
            x.get("type", "").startswith("video/") or x.get("medium") == "video"
            for x in enclosures + thumbnails
        )
        metadata = display_metadata(
            url or base, base, video=video, activity_title=plain(entry.get("title", ""))
        )
        cover = first_image(html)
        if metadata["media_kind"] == "video":
            cover = next((safe_url(x, url or base) for x in candidates if x), None) or cover
        identity = (
            entry.get("id")
            or url
            or "|".join(str(entry.get(k, "")) for k in ("title", "author", "published", "updated"))
        )
        published = entry.get("published_parsed") or entry.get("updated_parsed")
        try:
            published = (
                datetime.fromtimestamp(calendar.timegm(published), UTC) if published else None
            )
        except (OverflowError, ValueError):
            published = None
        entries.append(
            {
                "dedupe_key": hashlib.sha256(identity.encode()).hexdigest(),
                "title": plain(entry.get("title", "无标题")),
                "url": url,
                "author": plain(entry["author"]) if entry.get("author") else None,
                "published_at": published,
                "summary": plain(entry.get("summary") or html or ""),
                "content_html": html,
                "content_text": plain(html) if html else None,
                "content_source": "feed" if html else "none",
                "cover_image_url": cover,
                "content_extent": ("full" if entry.get("content") and not stub(html) else "summary") if html else "none",
                **metadata,
            }
        )
        value = entries[-1]
        if (value["platform"] not in SHORT_FORM_PLATFORMS and value["media_kind"] != "video"
                and teaser(html)):
            value["content_extent"] = "summary"
        body = self_post_body(value)
        if body:
            value.update(content_html=body + footer(value), content_text=plain(body),
                         summary=plain(body)[:2000], content_extent="full")
    return {"title": plain(parsed.feed.get("title", "")), "entries": entries}
