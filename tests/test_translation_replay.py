import json
import os
import stat

import pytest
from sqlalchemy import func, select

from myrss import translation as tr
from myrss import translation_replay as rp
from myrss.config import Settings
from myrss.models import TranslationBudget


@pytest.fixture
def config(monkeypatch):
    value = Settings(_env_file=None, translation_backend="haiku", haiku_transport="api",
                     claude_model="haiku", anthropic_model=None, translation_prepass_enabled=False,
                     translation_reflect_mode="off")
    monkeypatch.setattr(tr, "settings", lambda: value)
    return value


def fake_provider(monkeypatch, calls, usage=None):
    """Replace only the network call; budgeted_request and the whole harness stay real."""
    usage = usage or {"provider": "anthropic", "input_tokens": 1000, "cache_creation_input_tokens": 0,
                      "cache_read_input_tokens": 0, "output_tokens": 500}

    def provider(batch, key, usage_callback=None):
        calls.append(len(batch))
        usage_callback(dict(usage))
        return {"blocks": [{"index": row["index"],
                            "translated_text": tr.SLOT.sub(r"[[N\1]]译文[[/N\1]]", row["source_text"])}
                           for row in batch]}

    monkeypatch.setattr(tr, "request_batch_haiku", provider)


def article(ident, feed="Some Feed", body=None, day="2026-12-01", **extra):
    body = body or f"<p>This is an English sentence number {ident} about the harness.</p>"
    return {"id": ident, "title": f"Title {ident}", "feed_title": feed, "stage": "published",
            "first_seen_at": f"{day}T10:00:00+00:00", "content_html": body,
            "translation_status": "done", **extra}


def mode(path):
    return stat.S_IMODE(os.stat(path).st_mode)


def test_selection_is_deterministic_and_respects_rules(config, tmp_path):
    prose = " ".join(["The quick brown fox jumps over the lazy dog."] * 6)
    rows = [article(f"a{i:02d}", "Anthropic News", f"<p>{prose} {i}</p>",
                    day="2026-12-13" if i < 3 else "2026-12-01") for i in range(8)]
    rows += [article("gh", "GitHub 热门", f"<p>{prose}</p>"),
             article("tab", "OpenAI News", f"<p>{prose}</p><table><tr><td>cell text</td></tr></table>"),
             article("code", "Quanta Magazine", f"<p>{prose}</p><pre>x = 1</pre>"),
             article("stuck", "NOEMA", f"<p>{prose} stuck</p>", stage="failed_permanent",
                     translation_status="partial"),
             article("long", "SemiAnalysis", f"<p>{prose * 5}</p>"),
             article("zh", "NOEMA", "<p>这是一篇中文文章，不需要翻译。这是一篇中文文章。</p>")]
    rows[-4]["stage"], rows[-4]["translation_status"] = "failed_permanent", "partial"
    first = rp.select_fixtures(rows, 10)
    second = rp.select_fixtures(list(reversed(rows)), 10)
    assert [r["id"] for r, _ in first] == [r["id"] for r, _ in second]
    ids = [r["id"] for r, _ in first]
    assert len(ids) == len(set(ids)) <= 10
    assert "gh" not in ids and "zh" not in ids
    reasons = dict((r["id"], why) for r, why in first)
    assert reasons["stuck"].startswith("stuck") and "long" in ids and "tab" in ids and "code" in ids
    assert {"a00", "a01", "a02"} <= set(ids)  # preferred days come first
    out = tmp_path / "fx.jsonl"
    rp.write_fixtures(first, out)
    assert mode(out) == 0o600
    assert {json.loads(line)["id"] for line in out.read_text().splitlines()} == set(ids)
    assert "stuck" in rp.format_selection(first)


def test_run_uses_ledger_without_touching_database(config, db, monkeypatch, tmp_path):
    calls = []
    fake_provider(monkeypatch, calls)
    before = db.scalar(select(func.count()).select_from(TranslationBudget))
    fixtures = [article("one"), article("two")]
    summary = rp.run_replay(fixtures, "base", 5.0, root=tmp_path, key="fake")
    assert summary["by_status"] == {"done": 2} and summary["publishable"] == 2
    assert len(calls) == 2 and tr._replay_ledger.get() is None
    db.expire_all()
    assert db.scalar(select(func.count()).select_from(TranslationBudget)) == before
    result = json.loads((tmp_path / "runs" / "base" / "one.json").read_text())
    assert result["publishable"] and "译文" in result["content_html_zh"]
    assert result["spend_usd"] == pytest.approx((1000 * 0.10 + 500 * 0.50) / 1_000_000)
    assert summary["ledger_spent_usd"] == pytest.approx(2 * result["spend_usd"])
    assert mode(tmp_path / "runs" / "base") == 0o700 and mode(tmp_path / "runs" / "base" / "one.json") == 0o600
    assert mode(tmp_path / "runs" / "base" / "summary.json") == 0o600


def test_ledger_cap_raises_budget_exceeded_and_stops_run(config, monkeypatch, tmp_path):
    calls = []
    fake_provider(monkeypatch, calls, usage={"provider": "unknown"})  # unsettled: reservation stays
    batch = [{"index": 0, "source_text": "Hello there", "marked_source": "[[N0]]Hello there[[/N0]]"}]
    one_request = tr.request_cost(batch)
    ledger = rp.ReplayLedger(one_request * 1.5)
    token = tr._replay_ledger.set(ledger)
    try:
        tr.budgeted_request(batch, "fake")
        assert ledger.reserved == pytest.approx(one_request)
        with pytest.raises(tr.BudgetExceeded):
            tr.budgeted_request(batch, "fake")
    finally:
        tr._replay_ledger.reset(token)
    assert len(calls) == 1 and ledger.exhausted
    # A whole run under a tiny cap saves nothing and reports what it did not translate.
    calls.clear()
    summary = rp.run_replay([article("x"), article("y")], "tiny", one_request / 10, root=tmp_path, key="k")
    assert calls == [] and sorted(summary["budget_stopped"]) == ["x", "y"] and summary["articles"] == 0


def test_resume_skips_existing_unless_forced(config, monkeypatch, tmp_path):
    calls = []
    fake_provider(monkeypatch, calls)
    fixtures = [article("one"), article("two")]
    rp.run_replay(fixtures[:1], "r", 5.0, root=tmp_path, key="k")
    assert len(calls) == 1
    summary = rp.run_replay(fixtures, "r", 5.0, root=tmp_path, key="k", jobs=2)
    assert len(calls) == 2 and summary["skipped_existing"] == ["one"] and summary["articles"] == 2
    rp.run_replay(fixtures, "r", 5.0, root=tmp_path, key="k", force=True, only=["two"])
    assert len(calls) == 3
    with pytest.raises(ValueError):
        rp.run_dir("../escape", tmp_path)


def result(ident, translated, plain=(), cost=0.01, publishable=True):
    blocks = [{"index": i, "source_text": f"Source {i} sentence here.",
               "marked_source": f"[[N{i}]]Source {i} sentence here.[[/N{i}]]",
               "translated_marked": f"[[N{i}]]译文 {i}[[/N{i}]]" if i < translated else None,
               "plain_text": i in plain} for i in range(3)]
    return {"id": ident, "title": f"T {ident}", "feed_title": "F", "status": "done" if publishable else "partial",
            "publishable": publishable, "blocks": blocks, "quality": {
                "requests": 3, "input_tokens": 100, "output_tokens": 50, "cost_usd": cost, "warning_count": 1},
            "wall_s": 2.0, "spend_usd": cost}


def test_compare_two_synthetic_runs(tmp_path, capsys):
    for label, items in (("a", [result("p1", 3, cost=0.01), result("p2", 3, cost=0.02)]),
                         ("b", [result("p1", 3, plain=(1,), cost=0.03), result("p2", 2, cost=0.03, publishable=False),
                                result("p3", 3)])):
        directory = rp._private_dir(rp.run_dir(label, tmp_path))
        for item in items:
            (directory / f"{item['id']}.json").write_text(json.dumps(item))
    base, cand = rp.load_run("a", tmp_path), rp.load_run("b", tmp_path)
    cmp = rp.compare_runs(base, cand)
    assert [r["id"] for r in cmp["articles"]] == ["p1", "p2"] and cmp["only_candidate"] == ["p3"]
    p1, p2 = cmp["articles"]
    assert p1["candidate"]["plain"] == 1 and p1["base"]["plain"] == 0 and p1["candidate"]["blocking"] == 0
    assert p2["candidate"]["untranslated"] == 1 and not p2["candidate"]["publishable"] and not p2["problem"]
    assert cmp["totals"]["base"]["publishable"] == 2 and cmp["totals"]["candidate"]["publishable"] == 1
    assert cmp["totals"]["cost_ratio"] == pytest.approx(0.06 / 0.03)
    page = rp.render_html(cmp, base, cand, "a", "b")
    assert "译文 0" in page and "class='plain'" in page and "(untranslated)" in page and "http" not in page
    out = tmp_path / "cmp.html"
    parser = __import__("argparse").ArgumentParser()
    args = parser.parse_args([])
    args.base, args.candidate, args.html, args.root = "a", "b", str(out), str(tmp_path)
    args.replay_command = "compare"
    assert rp.dispatch(args, parser) == 0
    assert mode(out) == 0o600 and "cost ratio" in capsys.readouterr().out


def test_check_credentials_prints_only_host_and_model(config, monkeypatch):
    config.anthropic_api_key = None
    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-secret-value")
    monkeypatch.setenv("ANTHROPIC_BASE_URL", "https://gateway.example/v1")
    ok, text = rp.check_credentials()
    assert ok and "gateway.example" in text and "claude-haiku-5-5" in text
    assert "sk-secret-value" not in text and "/v1" not in text
