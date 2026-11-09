"""Host-only authenticated update gate. Never logs remote bodies or credentials."""
import hashlib
import json
import logging
import random
import re
import threading
import time
from datetime import UTC, datetime
from pathlib import Path
from urllib.error import HTTPError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener

log = logging.getLogger("myrss.precheck")
# Same permutation and signing algorithm as the installed bilibili_api.utils.network.
MIXIN = [46,47,18,2,53,8,23,32,15,50,10,31,58,3,45,35,27,43,5,49,33,9,42,19,29,28,
         14,39,12,38,41,13,37,48,7,16,24,55,40,61,26,17,0,1,60,51,30,4,22,25,54,21,56,
         59,6,63,57,62,11,36,20,34,44,52]


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class RiskControl(Exception):
    pass


def source(target):
    url = urlsplit(target)
    if url.hostname == "space.bilibili.com":
        match = re.fullmatch(r"/(\d+)(?:/video)?/?", url.path)
        return ("bilibili", match[1]) if match else None
    if url.hostname in {"www.zhihu.com", "zhihu.com"}:
        match = re.fullmatch(r"/people/([\w-]+)(?:/(?:activities|answers|posts|pins))?/?", url.path)
        return ("zhihu", match[1]) if match else None
    return None


def sign(params, key, timestamp):
    params = {**params, "wts": int(timestamp), "web_location": 1550101}
    params["w_rid"] = hashlib.md5((urlencode(sorted(params.items())) + key).encode()).hexdigest()
    return params


class Precheck:
    def __init__(self, credentials=None, request=None, clock=time.time, sleep=time.sleep):
        self.credentials = credentials or Path.home() / ".config/myrss/cli"
        self.request = request or self.http
        self.clock, self.sleep = clock, sleep
        self.locks = {p: threading.Lock() for p in ("bilibili", "zhihu")}
        self.last_call, self.circuit, self.fallback = {}, {}, {}
        self.key = None

    def http(self, platform, endpoint, params):
        path = self.credentials / f"{platform}.json"
        if path.stat().st_mode & 0o077:
            raise ValueError("Credential file must be private")
        data = json.loads(path.read_text())
        cookies = (data["cookies"] if platform == "zhihu" else {
            "SESSDATA": data["sessdata"], "bili_jct": data["bili_jct"],
            "DedeUserID": data["dedeuserid"],
        })
        base = "https://api.bilibili.com" if platform == "bilibili" else "https://www.zhihu.com"
        req = Request(base + endpoint + "?" + urlencode(params), headers={
            "User-Agent": "Mozilla/5.0", "Referer": base + "/",
            "Cookie": "; ".join(f"{k}={v}" for k, v in cookies.items()),
        })
        try:
            with build_opener(NoRedirect()).open(req, timeout=15) as response:
                result = json.loads(response.read(2_000_000))
        except HTTPError as exc:
            if exc.code in {403, 412, 429}:
                raise RiskControl() from None
            raise ValueError("HTTP check failed") from None
        if result.get("code") in {-403, -412, -352, 403, 412, 429}:
            raise RiskControl()
        if result.get("error") or result.get("code", 0) != 0:
            raise ValueError("API check failed")
        return result

    def call(self, platform, endpoint, params):
        wait = self.last_call.get(platform, 0) + random.uniform(1, 2) - self.clock()
        if wait > 0:
            self.sleep(wait)
        self.last_call[platform] = self.clock()
        return self.request(platform, endpoint, params)

    def latest(self, platform, ident):
        if platform == "bilibili":
            if not self.key:
                nav = self.call(platform, "/x/web-interface/nav", {})["data"]["wbi_img"]
                raw = "".join(nav[k].rsplit("/", 1)[-1].split(".")[0]
                              for k in ("img_url", "sub_url"))
                self.key = "".join(raw[i] for i in MIXIN)[:32]
            data = self.call(platform, "/x/space/wbi/arc/search", sign(
                {"mid": ident, "pn": 1, "ps": 1, "order": "pubdate"}, self.key, self.clock()
            ))["data"]
            rows = data["list"]["vlist"]
            if not rows and data["page"]["count"] != 0:
                raise ValueError("Incomplete video response")
            values = [row["created"] for row in rows]
        else:
            values = []
            for kind, field in (("answers", "created_time"), ("articles", "created"),
                                ("pins", "created")):
                data = self.call(platform, f"/api/v4/members/{ident}/{kind}",
                                 {"limit": 1, "sort_by": "created"})
                rows = data["data"]
                values.extend(row[field] for row in rows)
                if not rows and not data["paging"]["is_end"]:
                    raise ValueError("Incomplete member response")
        if any(not isinstance(v, (float, int)) or v <= 0 or v > self.clock() + 300 for v in values):
            raise ValueError("Invalid publication time")
        return datetime.fromtimestamp(max(values, default=0), UTC)

    def check(self, target, watermark):
        item = source(target)
        if item is None:
            return "unsupported", 0
        platform, ident = item
        with self.locks[platform]:
            reason = "error"
            try:
                if self.circuit.get(platform, 0) > self.clock():
                    reason = "circuit_open"
                    raise RiskControl()
                latest = self.latest(platform, ident)
                decision = "skip" if watermark is not None and latest <= watermark else "updated"
                log.info("precheck platform=%s decision=%s", platform, decision)
                return decision, 0
            except RiskControl:
                if reason != "circuit_open":
                    self.circuit[platform] = self.clock() + 1800
                    reason = "risk_control"
            except Exception:
                pass
            retry = self.fallback.get(platform, 0) - self.clock()
            decision = "defer" if retry > 0 else "fallback"
            if decision == "fallback":
                self.fallback[platform] = self.clock() + 60
            log.warning("precheck platform=%s decision=%s reason=%s", platform, decision, reason)
            return decision, max(1, retry)


precheck = Precheck()
