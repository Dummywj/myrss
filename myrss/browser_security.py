"""Runtime browser policy; credentials and network response bodies are never inspected."""

import hashlib
import json
import re
import threading
import time
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

from myrss.agent_contract import http_url
from myrss.collector import FetchError, public_addresses

DEFAULT_HOSTS = (
    "www.zhihu.com",
    "zhihu.com",
    "zhuanlan.zhihu.com",
    "space.bilibili.com",
    "www.bilibili.com",
    "bbs.uestc.edu.cn",
)
SECRET_KEY = re.compile(
    r"cookie|authorization|password|passwd|secret|token|session|api.?key|signature|credential", re.I
)
SECRET_TEXT = re.compile(
    r"(?im)(?:[\"']?(?:set-cookie|cookie|authorization|proxy-authorization|access_token|refresh_token|api_key|password)[\"']?\s*[:=]\s*)[^\r\n]+"
)
URL_TEXT = re.compile(r"https?://[^\s<>\"']+")


class BrowserExecutionError(Exception):
    def __init__(self, code, message, *, reason=None):
        super().__init__(message)
        self.code = code
        self.reason = reason


class NavigationPolicy:
    def __init__(self, target_url, hosts=DEFAULT_HOSTS, resolver=public_addresses):
        self.hosts = frozenset(host.lower() for host in hosts)
        self.resolver = resolver
        self.target_url = target_url
        self._syntax(target_url)
        self.origin = self._origin(target_url)

    @staticmethod
    def _origin(url):
        parts = urlsplit(url)
        return parts.scheme, parts.hostname, parts.port or (443 if parts.scheme == "https" else 80)

    def _syntax(self, url):
        try:
            http_url(url)
            parts = urlsplit(url)
            if parts.hostname not in self.hosts or any(
                SECRET_KEY.search(key) for key, _ in parse_qsl(parts.query)
            ):
                raise ValueError()
        except (ValueError, TypeError):
            raise BrowserExecutionError(
                "navigation_blocked",
                "Target or navigation is outside the administrator policy",
                reason="disallowed_url",
            ) from None

    def check(self, url, timeout=10, *, resolve=True):
        self._syntax(url)
        if self._origin(url) != self.origin:
            raise BrowserExecutionError(
                "navigation_blocked",
                "Navigation left the assigned origin",
                reason="origin_mismatch",
            )
        if resolve:
            parts = urlsplit(url)
            try:
                self.resolver(parts.hostname, self.origin[2], timeout)
            except (FetchError, OSError, ValueError) as exc:
                raise BrowserExecutionError(
                    "navigation_blocked",
                    "Browser target did not resolve exclusively to public addresses",
                    reason=exc.code if isinstance(exc, FetchError) else "dns_lookup_failed",
                ) from None
        return url


def safe_url(value):
    try:
        parts = urlsplit(value)
        http_url(value)
        query = [(k, v) for k, v in parse_qsl(parts.query) if not SECRET_KEY.search(k)]
        return urlunsplit((parts.scheme, parts.netloc, parts.path, urlencode(query), ""))
    except (ValueError, TypeError):
        return None


def safe_text(value):
    text = SECRET_TEXT.sub("[redacted]", str(value))
    return URL_TEXT.sub(lambda match: safe_url(match.group()) or "[blocked-url]", text)


def sanitize(value):
    if isinstance(value, dict):
        return {str(k): sanitize(v) for k, v in value.items() if not SECRET_KEY.search(str(k))}
    if isinstance(value, list):
        return [sanitize(v) for v in value]
    if isinstance(value, str):
        return safe_text(value)
    return value


class Budget:
    """One monotonic deadline and atomic counters shared by RPC and gateway threads."""

    def __init__(self, policy, *, clock=time.monotonic):
        self.policy = policy
        self.clock = clock
        self.deadline = clock() + policy.max_duration_seconds
        self.actions = self.scrolls = self.validations = 0
        self.failure = None
        self.lock = threading.RLock()

    def fail(self, code="budget_exceeded", message="Browser task budget exhausted"):
        with self.lock:
            self.failure = self.failure or BrowserExecutionError(code, message)
            raise self.failure

    def remaining(self):
        with self.lock:
            if self.failure:
                raise self.failure
            remaining = self.deadline - self.clock()
            if remaining <= 0:
                self.fail()
            return remaining

    def charge(self, tool):
        with self.lock:
            self.remaining()
            if (
                self.actions >= self.policy.max_actions
                or (tool == "browser.scroll" and self.scrolls >= self.policy.max_scrolls)
                or (tool == "browser.validate_result" and self.validations >= 3)
            ):
                self.fail()
            self.actions += 1
            self.scrolls += tool == "browser.scroll"
            self.validations += tool == "browser.validate_result"

    def output(self, raw, maximum=None):
        if len(raw) > (self.policy.max_output_bytes if maximum is None else maximum):
            self.fail(message="Browser output byte budget exhausted")


def evidence_summary(value):
    normalized = json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    raw = normalized.encode()
    return {"sha256": hashlib.sha256(raw).hexdigest(), "bytes": len(raw)}
