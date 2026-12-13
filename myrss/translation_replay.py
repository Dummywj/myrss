"""Offline replay/evaluation of the translation harness (no database, explicit spend cap).

``select`` picks representative articles from an exported candidates file, ``run`` translates them
through the production ``translate_document`` path charging an in-memory ledger, and ``compare``
puts two runs side by side. See docs/translation-harness-v2.md section 6.
"""
import hashlib
import json
import os
import re
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from datetime import UTC, datetime
from html import escape
from pathlib import Path
from urllib.parse import urlparse

from lxml import html as lxml_html

DEFAULT_ROOT = Path("~/.local/state/myrss-replay").expanduser()
SKIP_FEEDS = {"GitHub 热门"}
ANTHROPIC_FEEDS = {"Anthropic Engineering", "Anthropic News", "claude.dev Blog"}
OUTLETS = ("The Atlantic", "SemiAnalysis", "Quanta", "NOEMA", "MIT Technology Review", "OpenAI News")
PREFERRED_DAYS = ("2026-12-12", "2026-12-13")
LABEL = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]{0,63}")


# --------------------------------------------------------------------------- files

def _private_dir(path):
    path = Path(path)
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(path, 0o700)
    return path


def _write_private(path, text):
    tmp = Path(f"{path}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(text)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def _read_jsonl(path):
    rows = []
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            if line.strip():
                rows.append(json.loads(line))
    return rows


def run_dir(label, root=DEFAULT_ROOT):
    if not LABEL.fullmatch(label):
        raise ValueError("label must be 1-64 characters of letters, digits, '.', '_' or '-'")
    return Path(root).expanduser() / "runs" / label


# --------------------------------------------------------------------------- select

def _text_length(content):
    try:
        return len(lxml_html.fragment_fromstring(content or "", create_parent="div").text_content())
    except Exception:
        return 0


def _stable(ident):
    return hashlib.sha1(ident.encode()).hexdigest()


def select_fixtures(rows, size=30):
    """Deterministic pick of about ``size`` rows as [(row, reason)]; the input order is irrelevant."""
    from myrss.translation import english
    from myrss.translation_dom import prepare

    pool = []
    for row in sorted(rows, key=lambda r: r["id"]):
        if row.get("feed_title") in SKIP_FEEDS or not row.get("content_html"):
            continue
        _, blocks, _ = prepare(row["content_html"])
        if not blocks or not english(blocks):
            continue
        content = row["content_html"]
        pool.append({**row, "_len": _text_length(content), "_tables": content.count("<table"),
                     "_code": content.count("<pre") * 3 + content.count("<code")})
    chosen, reasons = {}, {}

    def take(reason, candidates, count):
        taken = 0
        for row in candidates:
            if taken >= count:
                break
            if row["id"] in chosen:
                continue
            chosen[row["id"]] = row
            reasons[row["id"]] = reason
            taken += 1

    take("stuck (failed_permanent/partial)",
         [r for r in pool if r.get("stage") == "failed_permanent" and r.get("translation_status") == "partial"],
         size)
    take("longest", sorted(pool, key=lambda r: (-r["_len"], r["id"])), 3)
    take("has table", sorted((r for r in pool if r["_tables"]), key=lambda r: (-r["_tables"], r["id"])), 3)
    take("code/pre", sorted((r for r in pool if r["_code"] >= 3),
                            key=lambda r: (-r["_code"], r["id"])), 3)
    for outlet in OUTLETS:
        take(f"outlet: {outlet}", sorted((r for r in pool if outlet in (r.get("feed_title") or "")),
                                         key=lambda r: _stable(r["id"])), 1)
    # Anthropic-family feeds: newest preferred days first, round-robin across the three feeds.
    quota = min(round(size * 0.4), max(0, size - len(chosen)))
    queues = []
    for feed in sorted(ANTHROPIC_FEEDS):
        items = sorted((r for r in pool if r.get("feed_title") == feed),
                       key=lambda r: (r["first_seen_at"][:10] not in PREFERRED_DAYS,
                                      _stable(r["id"])))
        queues.append(items)
    mixed = [q[i] for i in range(max((len(q) for q in queues), default=0)) for q in queues if i < len(q)]
    take("anthropic feeds", mixed, quota)
    # Fill any remaining room round-robin across feeds in hash order.
    if len(chosen) < size:
        by_feed = {}
        for row in sorted(pool, key=lambda r: _stable(r["id"])):
            by_feed.setdefault(row.get("feed_title"), []).append(row)
        feeds = sorted(by_feed, key=lambda f: (f or ""))
        rest = [by_feed[f][i] for i in range(max(map(len, by_feed.values()), default=0))
                for f in feeds if i < len(by_feed[f])]
        take("fill", rest, size - len(chosen))
    order = sorted(chosen.values(), key=lambda r: (r.get("feed_title") or "", r["id"]))
    return [(row, reasons[row["id"]]) for row in order]


def write_fixtures(picked, out):
    lines = []
    for row, reason in picked:
        lines.append(json.dumps({
            "id": row["id"], "title": row.get("title"), "feed_title": row.get("feed_title"),
            "first_seen_at": row.get("first_seen_at"), "translation_status": row.get("translation_status"),
            "stage": row.get("stage"), "reason": reason, "content_html": row["content_html"],
        }, ensure_ascii=False))
    _write_private(out, "\n".join(lines) + "\n")


def format_selection(picked):
    out = [f"{'id':<9}{'feed':<26}{'chars':>7}  reason"]
    for row, reason in picked:
        out.append(f"{row['id'][:8]:<9}{(row.get('feed_title') or '')[:25]:<26}{row['_len']:>7}  {reason}")
    out.append(f"{len(picked)} fixture(s)")
    return "\n".join(out)


# --------------------------------------------------------------------------- ledger

class ReplayLedger:
    """In-memory stand-in for the translation_budgets row: reserve upper bound, settle to actual."""

    def __init__(self, max_usd):
        self.max_usd = max_usd
        self.reserved = 0.0
        self.spent = 0.0
        self.exhausted = False
        self._lock = threading.Lock()

    def reserve(self, cost):
        from myrss.translation import BudgetExceeded

        with self._lock:
            if self.reserved + cost > self.max_usd:
                self.exhausted = True
                raise BudgetExceeded()
            self.reserved += cost

    def settle(self, cost, actual):
        with self._lock:
            self.reserved = max(0, self.reserved + actual - cost)
            self.spent += actual


# --------------------------------------------------------------------------- run

def effective_config():
    """Non-secret settings that decide how the harness behaves."""
    from myrss.translation import resolve_anthropic_model, settings

    c = settings()
    return {
        "translation_backend": c.translation_backend, "haiku_transport": c.haiku_transport,
        "model": resolve_anthropic_model(), "prepass_enabled": c.translation_prepass_enabled,
        "prepass_min_chars": c.translation_prepass_min_chars, "reflect_mode": c.translation_reflect_mode,
        "reflect_min_chars": c.translation_reflect_min_chars, "batch_chars": c.translation_batch_chars,
        "thinking_effort": c.translation_thinking_effort,
        "batch_thinking_effort": c.translation_batch_thinking_effort,
        "usd_per_million": {
            "input": c.anthropic_input_usd_per_million, "output": c.anthropic_output_usd_per_million,
            "cache_write": c.anthropic_cache_write_usd_per_million,
            "cache_read": c.anthropic_cache_read_usd_per_million},
    }


def check_credentials():
    """(ok, text) naming only the API hostname and model id; never the key."""
    from myrss.translation import anthropic_credentials, resolve_anthropic_model

    key, base_url = anthropic_credentials()
    host = urlparse(base_url).hostname or "?"
    cfg = effective_config()
    lines = [f"api_host={host}", f"model={resolve_anthropic_model()}",
             f"credential={'found' if key else 'MISSING'}",
             f"backend={cfg['translation_backend']} transport={cfg['haiku_transport']} "
             f"prepass={cfg['prepass_enabled']} reflect={cfg['reflect_mode']}"]
    return bool(key), "\n".join(lines)


def translate_fixture(fixture, key, sender=None):
    """One article through translate_one's path, minus the database. Returns the result dict."""
    from myrss.translation import english, status, translate_document
    from myrss.translation_dom import prepare, render
    from myrss.zh_spacing import space_zh_html, space_zh_translation

    content = fixture["content_html"]
    base = {"id": fixture["id"], "title": fixture.get("title"), "feed_title": fixture.get("feed_title"),
            "source_chars": _text_length(content)}
    _, blocks, _ = prepare(content)
    if not blocks or not english(blocks):
        return {**base, "status": "skipped", "publishable": False, "blocks": [], "quality": {},
                "content_html_zh": None, "render_error": None, "wall_s": 0.0, "spend_usd": 0.0}
    report = {}
    started = time.perf_counter()
    try:
        rows = translate_document(blocks, key, fixture.get("title") or "", sender,
                                  feed_name=fixture.get("feed_title") or "", report=report)
    except Exception as exc:
        return {**base, "status": "error", "publishable": False, "blocks": blocks, "quality": {},
                "content_html_zh": None, "render_error": f"{type(exc).__name__}: {str(exc)[:200]}",
                "wall_s": round(time.perf_counter() - started, 2), "spend_usd": 0.0}
    translated = space_zh_translation({"blocks": rows})["blocks"]
    state = status(translated)
    budget_stopped = any(b.get("budget_exhausted") for b in translated)
    rendered, render_error = None, None
    if state == "done":
        try:
            rendered = space_zh_html(render(content, translated))
        except ValueError as exc:
            state, render_error = "failed", str(exc)[:200]
    quality = report.get("quality") or {}
    return {**base, "status": "pending" if budget_stopped and state == "failed" else state,
            "budget_stopped": budget_stopped, "publishable": state == "done" and render_error is None,
            "render_error": render_error, "content_html_zh": rendered, "blocks": translated,
            "quality": quality, "wall_s": round(time.perf_counter() - started, 2),
            "spend_usd": quality.get("cost_usd", 0.0)}


def run_replay(fixtures, label, max_usd, *, only=None, jobs=1, force=False, root=DEFAULT_ROOT,
               key=None, sender=None, log=print):
    from myrss.translation import _replay_ledger

    out = _private_dir(run_dir(label, root))
    if only:
        wanted = set(only)
        fixtures = [f for f in fixtures if f["id"] in wanted or f["id"][:8] in wanted]
    ledger = ReplayLedger(max_usd)
    todo, skipped = [], []
    for fixture in fixtures:
        (skipped if (out / f"{fixture['id']}.json").exists() and not force else todo).append(fixture)
    stopped = []

    def work(fixture):
        if ledger.exhausted:
            stopped.append(fixture["id"])
            return
        token = _replay_ledger.set(ledger)
        try:
            result = translate_fixture(fixture, key, sender)
        finally:
            _replay_ledger.reset(token)
        if result.get("budget_stopped") and result["status"] == "pending":
            stopped.append(fixture["id"])  # not saved, so a later resume retries it
            return
        _write_private(out / f"{fixture['id']}.json", json.dumps(result, ensure_ascii=False))
        log(f"{fixture['id'][:8]} {result['status']:<8} "
            f"${result['spend_usd']:.4f} {result['wall_s']}s {(result.get('title') or '')[:50]}")

    with ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
        list(pool.map(work, todo))
    summary = summarize_run(out)
    summary.update({"max_usd": max_usd, "jobs": jobs, "ledger_spent_usd": round(ledger.spent, 6),
                    "ledger_reserved_usd": round(ledger.reserved, 6),
                    "skipped_existing": [f["id"] for f in skipped], "budget_stopped": sorted(stopped),
                    "updated_at": datetime.now(UTC).isoformat()})
    try:
        summary["config"] = effective_config()
    except Exception:
        pass
    _write_private(out / "summary.json", json.dumps(summary, ensure_ascii=False, indent=1))
    return summary


def load_run(label, root=DEFAULT_ROOT):
    directory = run_dir(label, root)
    if not directory.is_dir():
        raise FileNotFoundError(f"no run named {label!r}")
    return {p.stem: json.loads(p.read_text(encoding="utf-8"))
            for p in sorted(directory.glob("*.json")) if p.name != "summary.json"}


def _tokens(result):
    q = result.get("quality") or {}
    return q.get("input_tokens", 0) + q.get("output_tokens", 0)


def summarize_run(directory):
    results = [json.loads(p.read_text(encoding="utf-8"))
               for p in sorted(Path(directory).glob("*.json")) if p.name != "summary.json"]
    by_status = {}
    for r in results:
        by_status[r["status"]] = by_status.get(r["status"], 0) + 1
    return {
        "articles": len(results), "by_status": by_status,
        "publishable": sum(bool(r.get("publishable")) for r in results),
        "requests": sum((r.get("quality") or {}).get("requests", 0) for r in results),
        "tokens": sum(_tokens(r) for r in results),
        "cost_usd": round(sum(r.get("spend_usd", 0.0) for r in results), 6),
        "wall_s": round(sum(r.get("wall_s", 0.0) for r in results), 1),
    }


# --------------------------------------------------------------------------- compare

def article_metrics(result):
    from myrss.translation_checks import blocks_report

    blocks = result.get("blocks") or []
    report = blocks_report(blocks) if blocks else {
        "untranslated": [], "plain_text_blocks": [], "blocking_count": 0, "warning_count": 0, "issues": {}}
    q = result.get("quality") or {}
    return {
        "status": result.get("status"), "publishable": bool(result.get("publishable")),
        "untranslated": len(report["untranslated"]), "plain": len(report["plain_text_blocks"]),
        "blocking": report["blocking_count"],
        "warnings": q.get("warning_count", report["warning_count"]),
        "requests": q.get("requests", 0), "tokens": _tokens(result),
        "cost": result.get("spend_usd", 0.0), "wall": result.get("wall_s", 0.0),
        "issues": report["issues"],
    }


def compare_runs(base, candidate):
    """Metrics per shared article plus totals; ``base``/``candidate`` map id -> result."""
    ids = sorted(set(base) & set(candidate))
    rows = []
    for ident in ids:
        b, c = article_metrics(base[ident]), article_metrics(candidate[ident])
        rows.append({"id": ident, "title": candidate[ident].get("title") or "",
                     "feed": candidate[ident].get("feed_title") or "", "base": b, "candidate": c,
                     "problem": c["publishable"] and (c["blocking"] > 0 or c["untranslated"] > 0)})
    keys = ("untranslated", "plain", "blocking", "warnings", "requests", "tokens", "cost", "wall")
    totals = {}
    for side in ("base", "candidate"):
        totals[side] = {"publishable": sum(r[side]["publishable"] for r in rows),
                        **{k: round(sum(r[side][k] for r in rows), 6) for k in keys}}
    base_cost = totals["base"]["cost"]
    totals["cost_ratio"] = round(totals["candidate"]["cost"] / base_cost, 3) if base_cost else None
    return {"articles": rows, "totals": totals, "only_base": sorted(set(base) - set(candidate)),
            "only_candidate": sorted(set(candidate) - set(base))}


def format_comparison(cmp, base_label="base", cand_label="cand"):
    head = (f"{'id':<9}{'feed':<18}{'pub b/c':<9}{'untr b/c':<10}{'plain b/c':<10}{'block b/c':<10}"
            f"{'warn b/c':<10}{'req b/c':<9}{'cost b/c':<17}{'wall b/c'}")
    out = [f"base={base_label} candidate={cand_label}", head]
    for r in cmp["articles"]:
        b, c = r["base"], r["candidate"]
        out.append(
            f"{r['id'][:8]:<9}{r['feed'][:17]:<18}"
            f"{int(b['publishable'])}/{int(c['publishable']):<7}"
            f"{b['untranslated']}/{c['untranslated']:<8}{b['plain']}/{c['plain']:<8}"
            f"{b['blocking']}/{c['blocking']:<8}{b['warnings']}/{c['warnings']:<8}"
            f"{b['requests']}/{c['requests']:<7}{b['cost']:.4f}/{c['cost']:<9.4f} "
            f"{b['wall']:.0f}/{c['wall']:.0f}" + ("  <-- BLOCKING/UNTRANSLATED BUT PUBLISHABLE" if r["problem"] else ""))
    t = cmp["totals"]
    out.append("")
    for side in ("base", "candidate"):
        s = t[side]
        out.append(f"{side:<10} publishable={s['publishable']}/{len(cmp['articles'])} untranslated={s['untranslated']:g} "
                   f"plain={s['plain']:g} blocking={s['blocking']:g} warnings={s['warnings']:g} "
                   f"requests={s['requests']:g} tokens={s['tokens']:g} cost=${s['cost']:.4f} wall={s['wall']:.0f}s")
    out.append(f"cost ratio candidate/base: {t['cost_ratio']}")
    if cmp["only_base"] or cmp["only_candidate"]:
        out.append(f"not compared: {len(cmp['only_base'])} only in base, {len(cmp['only_candidate'])} only in candidate")
    return "\n".join(out)


def _zh(block):
    from myrss.translation import MARKER
    from myrss.zh_spacing import space_zh_text

    marked = (block or {}).get("translated_marked")
    return space_zh_text(MARKER.sub("", marked)) if marked else None


def render_html(cmp, base, candidate, base_label, cand_label, blocks_per_article=15):
    css = ("body{font:14px/1.5 system-ui,sans-serif;margin:1rem}table{border-collapse:collapse;width:100%;"
           "margin-bottom:2rem}td,th{border:1px solid #ccc;padding:.4rem;vertical-align:top;width:33%}"
           "th{background:#eee}.plain{background:#fff3cd}.warn{background:#ffe0e0}.miss{background:#f8d7da;"
           "color:#842029}.n{color:#888;font-size:11px}h2{margin-bottom:.2rem}")
    parts = ["<!doctype html><html lang='zh'><meta charset='utf-8'>",
             f"<title>replay {escape(base_label)} vs {escape(cand_label)}</title><style>{css}</style>",
             f"<h1>{escape(base_label)} vs {escape(cand_label)}</h1>",
             f"<pre>{escape(format_comparison(cmp, base_label, cand_label))}</pre>"]
    for row in cmp["articles"]:
        ident = row["id"]
        b_blocks = {x["index"]: x for x in base[ident].get("blocks") or []}
        c_blocks = {x["index"]: x for x in candidate[ident].get("blocks") or []}
        parts.append(f"<h2>{escape(row['title'])}</h2><div class='n'>{ident[:8]} · {escape(row['feed'])}"
                     f" · base {row['base']['status']} / candidate {row['candidate']['status']}</div>")
        parts.append(f"<table><tr><th>source</th><th>{escape(base_label)}</th><th>{escape(cand_label)}</th></tr>")
        indices = sorted(set(b_blocks) | set(c_blocks))[:blocks_per_article]
        for index in indices:
            source = (c_blocks.get(index) or b_blocks.get(index) or {}).get("source_text", "")
            cells = []
            for blocks, metrics in ((b_blocks, row["base"]), (c_blocks, row["candidate"])):
                block = blocks.get(index)
                zh = _zh(block)
                warned = str(index) in metrics["issues"]
                css_class = ("miss" if zh is None else "plain" if (block or {}).get("plain_text")
                             else "warn" if warned else "")
                note = "plain-text " if (block or {}).get("plain_text") else ""
                if warned:
                    note += "; ".join(f"{i['check']}: {i['detail']}" for i in metrics["issues"][str(index)])
                cells.append(f"<td class='{css_class}'>{escape(zh) if zh is not None else '(untranslated)'}"
                             + (f"<div class='n'>{escape(note)}</div>" if note else "") + "</td>")
            parts.append(f"<tr><td><span class='n'>{index}</span> {escape(source)}</td>{''.join(cells)}</tr>")
        parts.append("</table>")
    return "\n".join(parts) + "\n"


# --------------------------------------------------------------------------- CLI glue

def add_parser(commands):
    group = commands.add_parser(
        "translation-replay", help="Admin: offline replay/evaluation of the translation harness")
    group.add_argument("--root", default=str(DEFAULT_ROOT), help="Replay state directory")
    sub = group.add_subparsers(dest="replay_command", required=True)
    select = sub.add_parser("select", help="Pick representative fixtures from an exported candidates file")
    select.add_argument("--candidates", required=True)
    select.add_argument("--out", required=True)
    select.add_argument("--size", type=int, default=30)
    run = sub.add_parser("run", help="Translate fixtures through the production harness (PAID API calls)")
    run.add_argument("--fixtures")
    run.add_argument("--label")
    run.add_argument("--max-usd", type=float)
    run.add_argument("--only", help="Comma-separated fixture ids (full or 8-char prefix)")
    run.add_argument("--jobs", type=int, default=1)
    run.add_argument("--force", action="store_true", help="Redo articles that already have a result")
    run.add_argument("--check-credentials", action="store_true",
                     help="Print the resolved API hostname and model id, then exit")
    compare = sub.add_parser("compare", help="Compare two runs")
    compare.add_argument("--base", required=True)
    compare.add_argument("--candidate", required=True)
    compare.add_argument("--html", help="Write a side-by-side reading page here")
    return group


def dispatch(args, parser, log=print):
    # Replay must exercise the Haiku API harness. Production sets these in its environment; default
    # them here so a bare shell does not silently fall back to the DeepSeek path.
    os.environ.setdefault("MYRSS_TRANSLATION_BACKEND", "haiku")
    os.environ.setdefault("MYRSS_HAIKU_TRANSPORT", "api")
    root = Path(args.root).expanduser()
    if args.replay_command == "select":
        if args.size < 1:
            parser.error("--size must be positive")
        picked = select_fixtures(_read_jsonl(args.candidates), args.size)
        write_fixtures(picked, args.out)
        log(format_selection(picked))
        return 0
    if args.replay_command == "run":
        if args.check_credentials:
            ok, text = check_credentials()
            log(text)
            return 0 if ok else 1
        if not (args.fixtures and args.label and args.max_usd is not None):
            parser.error("run needs --fixtures, --label and --max-usd")
        if args.max_usd <= 0 or args.jobs < 1:
            parser.error("--max-usd and --jobs must be positive")
        try:
            run_dir(args.label, root)
        except ValueError as exc:
            parser.error(str(exc))
        cfg = effective_config()
        if cfg["translation_backend"] != "haiku" or cfg["haiku_transport"] != "api":
            parser.error("replay needs MYRSS_TRANSLATION_BACKEND=haiku and MYRSS_HAIKU_TRANSPORT=api")
        from myrss.translation import anthropic_credentials

        key = anthropic_credentials()[0]
        if not key:
            parser.error("no Anthropic credential resolved (see --check-credentials)")
        only = [x for x in (args.only or "").split(",") if x] or None
        summary = run_replay(_read_jsonl(args.fixtures), args.label, args.max_usd, only=only,
                             jobs=args.jobs, force=args.force, root=root, key=key, log=log)
        log(json.dumps({k: v for k, v in summary.items() if k != "config"}, ensure_ascii=False))
        return 0 if not summary["budget_stopped"] else 2
    try:
        base, candidate = load_run(args.base, root), load_run(args.candidate, root)
    except (FileNotFoundError, ValueError) as exc:
        parser.error(str(exc))
    cmp = compare_runs(base, candidate)
    log(format_comparison(cmp, args.base, args.candidate))
    if args.html:
        _write_private(args.html, render_html(cmp, base, candidate, args.base, args.candidate))
        log(f"wrote {args.html}")
    return 1 if any(r["problem"] for r in cmp["articles"]) else 0
