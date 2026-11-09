import json
import socket
from concurrent.futures import ThreadPoolExecutor
from datetime import timedelta
from pathlib import Path

import pytest
from sqlalchemy import func, select
from test_browser_runtime import FIXTURES, ITEM_URL, URL, FakeBackend, runtime  # noqa: F401
from test_collection import refresh, result, subscribe

from myrss.agent_contract import BrowserResult
from myrss.browser_content import article_entries
from myrss.browser_runner import run_browser
from myrss.browser_worker import execute_browser_task
from myrss.cli import set_feed_mode
from myrss.collector import public_addresses
from myrss.config import settings
from myrss.models import Article, ArticleState, Feed, FeedTask, Subscription, now
from myrss.worker import claim_task, execute_task, schedule, summarize


@pytest.fixture(autouse=True)
def offline_browser_dns(monkeypatch):
    monkeypatch.setattr(
        socket,
        "getaddrinfo",
        lambda host, port, **kwargs: [
            (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port))
        ],
    )


@pytest.fixture
def enabled(monkeypatch):
    monkeypatch.setattr(settings(), "browser_worker_enabled", True)


@pytest.fixture
def browser_run(request, monkeypatch):
    request.getfixturevalue("runtime")
    monkeypatch.setattr(settings(), "browser_create_blank_group", True)
    monkeypatch.setenv("FAKE_CODEX_MODE", "snapshot_text")
    monkeypatch.setenv("FAKE_OPENCLI_MODE", "success")

    def run(task, **kwargs):
        return run_browser(
            task,
            **kwargs,
            codex_executable=FIXTURES / "fake_codex.py",
            opencli_executable=FIXTURES / "fake_opencli.py",
            resolver=public_addresses,
            backend_factory=FakeBackend,
        )

    return run


def browser_sub(client, auth, db, url="https://example.com/browser"):
    sub = subscribe(client, auth, url)
    set_feed_mode(db, sub["feed_id"], "browser", URL)
    # Historical browser fixtures explicitly exercise unbounded backfill.
    db.get(Feed, sub["feed_id"]).collect_since = None
    db.commit()
    return sub


def test_browser_refresh_to_http_articles_dedup_and_read_state(
    client,
    auth,
    db,
    enabled,
    browser_run,
):
    sub = browser_sub(client, auth, db)
    job = refresh(client, auth)
    assert claim_task() is None
    claimed = claim_task("browser")
    assert claimed[2] == URL
    assert db.get(FeedTask, claimed[0]).lease_until > now() + timedelta(seconds=200)
    execute_browser_task(claimed, browser_run)
    summarize()
    detail = client.get("/api/v1/jobs/" + job, headers=auth).json()
    assert detail["status"] == "succeeded" and detail["result"]["new_articles"] == 1
    items = client.get("/api/v1/articles", headers=auth).json()["items"]
    assert len(items) == 1 and items[0]["title"] == "离线测试条目" and items[0]["url"] == ITEM_URL
    ident = items[0]["id"]
    assert (
        client.patch(
            "/api/v1/articles/" + ident + "/state",
            headers=auth,
            json={"is_read": True, "is_starred": True},
        ).status_code
        == 200
    )
    second = refresh(client, auth)
    execute_browser_task(claim_task("browser"), browser_run)
    summarize()
    repeated = client.get("/api/v1/jobs/" + second, headers=auth).json()
    assert repeated["status"] == "succeeded" and repeated["result"]["new_articles"] == 0
    assert db.scalar(select(func.count()).select_from(Article)) == 1
    article = client.get("/api/v1/articles/" + ident, headers=auth).json()
    assert article["is_read"] and article["is_starred"]
    assert article["content_source"] == "web"
    assert article["content_html"] and article["content_text"]
    assert article["summary"] == ""
    db.expire_all()
    assert db.get(Feed, sub["feed_id"]).last_success_at is not None


def test_global_browser_claim_one_and_rss_is_independent(client, auth, db, enabled, browser_run):
    browser_sub(client, auth, db)
    browser_sub(client, auth, db, "https://other.example/browser")
    subscribe(client, auth)
    refresh(client, auth)
    with ThreadPoolExecutor(max_workers=2) as pool:
        claims = list(pool.map(lambda _: claim_task("browser"), range(2)))
    assert sum(claim is not None for claim in claims) == 1
    rss = claim_task()
    assert rss is not None
    execute_task(rss, lambda *args: result())
    execute_browser_task(next(claim for claim in claims if claim), browser_run)
    assert claim_task("browser") is not None


@pytest.mark.parametrize(
    "mode,code",
    [
        ("login", "login_required"),
        ("challenge", "challenge"),
        ("snapshot_fabricated", "content_mismatch"),
        ("skip_validation", "validation_failed"),
    ],
)
def test_browser_failures_are_explicit_and_never_persist_or_retry(
    client,
    auth,
    db,
    enabled,
    browser_run,
    monkeypatch,
    mode,
    code,
):
    browser_sub(client, auth, db)
    job = refresh(client, auth)
    claimed = claim_task("browser")
    monkeypatch.setenv("FAKE_CODEX_MODE", mode)
    execute_browser_task(claimed, browser_run)
    summarize()
    db.expire_all()
    task = db.get(FeedTask, claimed[0])
    assert task.status == "failed" and task.error["code"] == code
    assert task.error["details"]["generation"] == claimed[1]
    assert task.error["details"]["tab_closed"]
    assert db.scalar(select(func.count()).select_from(Article)) == 0
    assert claim_task("browser") is None
    detail = client.get("/api/v1/jobs/" + job, headers=auth).json()
    items = client.get("/api/v1/jobs/" + job + "/items", headers=auth).json()["items"]
    assert detail["status"] == "failed" and items[0]["error"]["code"] == code
    assert "details" not in items[0]["error"]  # Existing public ErrorInfo is unchanged.


def test_partial_preserves_usable_items_without_claiming_complete(
    client,
    auth,
    db,
    enabled,
    browser_run,
    monkeypatch,
):
    browser_sub(client, auth, db)
    job = refresh(client, auth)
    monkeypatch.setenv("FAKE_CODEX_MODE", "snapshot_partial")
    claimed = claim_task("browser")
    execute_browser_task(claimed, browser_run)
    summarize()
    detail = client.get("/api/v1/jobs/" + job, headers=auth).json()
    assert detail["status"] == "failed" and detail["result"]["new_articles"] == 1
    items = client.get("/api/v1/jobs/" + job + "/items", headers=auth).json()["items"]
    assert items[0]["new_articles"] == 1 and items[0]["error"]["code"] == "extraction_incomplete"
    assert "部分" in items[0]["error"]["message"]
    task = db.get(FeedTask, claimed[0])
    assert task.error["details"]["status"] == "partial"
    assert task.error["details"]["issues"] == [
        {"code": "extraction_incomplete", "item_index": None}
    ]
    assert task.error["details"]["item_count"] == 1
    assert task.error["details"]["candidate_validated"]
    assert "details" not in items[0]["error"]
    assert len(client.get("/api/v1/articles", headers=auth).json()["items"]) == 1


def test_browser_url_matches_existing_rss_guid_preserving_identity_and_state(
    client,
    auth,
    db,
    enabled,
    browser_run,
):
    sub = subscribe(client, auth)
    db.get(Feed, sub["feed_id"]).collect_since = None
    db.commit()
    xml = (
        '<rss version="2.0"><channel><title>Old RSS</title><item><guid>unrelated-guid</guid>'
        f"<title>Old article</title><link>{ITEM_URL}</link></item></channel></rss>"
    ).encode()
    execute_task(claim_task(), lambda *args: result(xml))
    existing = db.scalar(select(Article))
    ident, original_key = existing.id, existing.dedupe_key
    client.patch(
        "/api/v1/articles/" + ident + "/state",
        headers=auth,
        json={"is_read": True, "is_starred": True},
    )
    set_feed_mode(db, sub["feed_id"], "browser", URL)
    # Historical browser fixtures explicitly exercise unbounded backfill.
    db.get(Feed, sub["feed_id"]).collect_since = None
    db.commit()
    job = refresh(client, auth)
    execute_browser_task(claim_task("browser"), browser_run)
    summarize()
    db.expire_all()
    assert db.scalar(select(func.count()).select_from(Article)) == 1
    assert db.get(Article, ident).dedupe_key == original_key
    detail = client.get("/api/v1/articles/" + ident, headers=auth).json()
    assert detail["title"] == "离线测试条目" and detail["is_read"] and detail["is_starred"]
    assert client.get("/api/v1/jobs/" + job, headers=auth).json()["result"]["new_articles"] == 0


def test_diagnostics_failure_cannot_skip_partial_completion_or_downgrade_data(
    client, auth, db, enabled, browser_run, monkeypatch, caplog
):
    from myrss.worker import browser_watermark

    sub = browser_sub(client, auth, db)
    stamp = now() - timedelta(days=1)
    article = Article(
        feed_id=sub["feed_id"],
        dedupe_key="original-guid",
        title="Old title",
        url=ITEM_URL,
        author="离线作者",
        published_at=stamp,
        summary="Verified introduction",
        content_text="文章简介\n\nVerified introduction",
        content_source="web",
        browser_metadata={
            "author_verified": True,
            "publication_verified": True,
            "introduction_verified": True,
            "introduction_kind": "generated",
            "watermark_eligible": True,
        },
    )
    db.add(article)
    db.commit()
    client.patch(
        "/api/v1/articles/" + article.id + "/state",
        headers=auth,
        json={"is_read": True, "is_starred": True},
    )
    state = db.scalar(select(ArticleState).where(ArticleState.article_id == article.id))
    previous_state = state.is_read, state.is_starred, state.updated_at

    def broken_diagnostics(*args):
        raise RuntimeError("DO_NOT_LOG_DIAGNOSTIC_SECRET")

    monkeypatch.setattr("myrss.browser_worker.failure_details", broken_diagnostics)
    monkeypatch.setenv("FAKE_CODEX_MODE", "snapshot_partial")
    refresh(client, auth)
    claimed = claim_task("browser")
    execute_browser_task(claimed, browser_run)
    db.expire_all()
    task = db.get(FeedTask, claimed[0])
    assert task.status == "failed" and task.lease_until is None and task.attempts == 1
    assert task.error == {"code": "extraction_incomplete", "message": "已保存部分内容，采集尚不完整"}
    assert claim_task("browser") is None
    # Usable partial metadata was processed, while already verified fields/state survived.
    assert article.title == "离线测试条目" and article.dedupe_key == "original-guid"
    assert article.published_at == stamp and article.summary == "Verified introduction"
    assert browser_watermark(db, sub["feed_id"]) == stamp
    assert (state.is_read, state.is_starred, state.updated_at) == previous_state
    assert "browser_diagnostics_unavailable" in caplog.text
    assert "DO_NOT_LOG_DIAGNOSTIC_SECRET" not in caplog.text


def test_partial_browser_and_rss_job_reports_saved_counts_and_error(
    client,
    auth,
    db,
    enabled,
    browser_run,
    monkeypatch,
):
    browser_sub(client, auth, db)
    subscribe(client, auth)
    job = refresh(client, auth)
    execute_task(claim_task(), lambda *args: result())
    monkeypatch.setenv("FAKE_CODEX_MODE", "snapshot_partial")
    execute_browser_task(claim_task("browser"), browser_run)
    summarize()
    detail = client.get("/api/v1/jobs/" + job, headers=auth).json()
    assert detail["status"] == "partial_failed" and detail["result"]["new_articles"] == 4
    assert detail["progress"] == {"total": 2, "completed": 2, "succeeded": 1, "failed": 1}
    items = client.get("/api/v1/jobs/" + job + "/items", headers=auth).json()["items"]
    failed = next(item for item in items if item["status"] == "failed")
    assert failed["new_articles"] == 1 and failed["error"]["code"] == "extraction_incomplete"


def test_mode_change_fences_result_after_browser_read(client, auth, db, enabled, browser_run):
    sub = browser_sub(client, auth, db)
    refresh(client, auth)
    claimed = claim_task("browser")

    def changed(task, **kwargs):
        report = browser_run(task, **kwargs)
        assert report.result.items
        set_feed_mode(db, sub["feed_id"], "rss")
        db.commit()
        return report

    execute_browser_task(claimed, changed)
    assert db.scalar(select(func.count()).select_from(Article)) == 0


def test_expired_browser_lease_fails_without_restart_or_new_validation_budget(
    client,
    auth,
    db,
    enabled,
    browser_run,
):
    browser_sub(client, auth, db)
    refresh(client, auth)
    claimed = claim_task("browser")
    task = db.get(FeedTask, claimed[0])
    task.lease_until = now() - timedelta(seconds=1)
    db.commit()
    execute_browser_task(claimed, lambda *args, **kwargs: pytest.fail("must not start Codex"))
    assert claim_task("browser") is None
    db.refresh(task)
    assert task.status == "failed" and task.error["code"] == "lease_expired"
    assert db.scalar(select(func.count()).select_from(Article)) == 0


def test_enabled_browser_daily_schedule_queues_in_existing_task_table(
    client,
    auth,
    db,
    enabled,
    browser_run,
):
    browser_sub(client, auth, db)
    sub = db.scalar(select(Subscription))
    sub.next_refresh_at = now() - timedelta(seconds=1)
    db.commit()
    schedule()
    assert claim_task("browser") is not None


def test_text_conversion_escapes_html_and_marks_summary():
    value = json.loads(
        (Path(__file__).parents[1] / "examples/browser-agent-result.json").read_bytes()
    )
    value["page_type"] = "list"
    value["items"][0]["content_extent"] = "summary"
    value["items"][0]["blocks"][0]["text"] = "<script>alert(1)</script><img src=x onerror=alert(1)>"
    value["items"][0]["introduction"] = value["items"][0]["blocks"][0]["text"]
    value["items"][0]["introduction_kind"] = "generated"
    parsed = article_entries(BrowserResult.model_validate(value))
    entry = parsed["entries"][0]
    assert "<script>" not in entry["content_html"] and "<img src=x" not in entry["content_html"]
    assert "&lt;script&gt;" in entry["content_html"]
    assert entry["content_text"] == "\n\n".join(
        block["text"] for block in value["items"][0]["blocks"] if block["type"] == "text"
    )
    assert entry["content_extent"] == "summary"
    assert entry["content_source"] == "web"


def test_backfill_compare_and_set_preserves_name_changed_during_collection(client, auth, db):
    from sqlalchemy import update
    from sqlalchemy.orm import Session

    from myrss.browser_backfill import backfill_batch
    from myrss.browser_runner import RunReport
    from myrss.db import engine

    sub = browser_sub(client, auth, db)
    subscription = db.get(Subscription, sub["id"])
    subscription.display_title = "Automatic old title"
    article = Article(
        feed_id=sub["feed_id"], dedupe_key="cas", title="original", url=ITEM_URL, summary=""
    )
    db.add(article)
    db.commit()
    ident = article.id

    def runner(task, **kwargs):
        # Independent user request arrives while model is running; parent identity map stays stale.
        with Session(engine()) as other:
            other.execute(
                update(Subscription)
                .where(Subscription.id == subscription.id)
                .values(display_title="用户自定义名")
            )
            other.commit()
        value = json.loads(
            (Path(__file__).parents[1] / "examples/browser-agent-result.json").read_text()
        )
        value.update(
            task_id=task.task_id,
            target_url=task.target_url,
            final_url=task.target_url,
            page_type="list",
            source_author="实际博主",
            assets=[],
        )
        value["items"] = []
        return RunReport(
            BrowserResult.model_validate(value), None, None, [], True, {"matched": True}
        )

    backfill_batch(
        db,
        sub["feed_id"],
        [ident],
        expected_titles={subscription.id: "Automatic old title"},
        runner=runner,
    )
    db.commit()
    db.expire_all()
    assert db.get(Subscription, subscription.id).display_title == "用户自定义名"


def test_worker_partial_then_next_batch_known_urls_and_final_zero(client, auth, db, enabled):
    from myrss.browser_runner import RunReport
    from myrss.worker import browser_watermark

    sub = browser_sub(client, auth, db)
    stamp = now() - timedelta(days=1)
    calls = []

    def runner(task, **kwargs):
        phase = len(calls)
        calls.append(task)
        assert (
            (task.watermark is None)
            if phase < 2
            else task.watermark == stamp + timedelta(seconds=20)
        )
        assert len(task.known_urls) == [0, 12, 20][phase]
        count = 12 if phase == 0 else 8 if phase == 1 else 0
        base = 0 if phase == 0 else 12
        result = BrowserResult.model_validate(
            {
                "schema_version": "1.0",
                "task_id": task.task_id,
                "target_url": URL,
                "final_url": URL,
                "page_title": "test",
                "source_author": None,
                "page_type": "list",
                "page_evidence_ids": ["obs"],
                "status": "partial" if phase == 0 else "succeeded",
                "stop_reason": "budget_exceeded" if phase == 0 else "completed",
                "assets": [],
                "issues": [
                    {
                        "code": "extraction_incomplete",
                        "message": "More entries remain",
                        "item_id": None,
                    }
                ]
                if phase == 0
                else [],
                "items": [
                    {
                        "id": str(i),
                        "url": f"https://www.zhihu.com/question/123/answer/{i + 1}",
                        "title": f"article{i}",
                        "author": None,
                        "published_at": stamp + timedelta(seconds=20 - i),
                        "content_extent": "none",
                        "blocks": [],
                        "evidence_ids": ["obs"],
                    }
                    for i in range(base, base + count)
                ],
            }
        )
        return RunReport(result, None, None, [], True, {"matched": True})

    new_counts = []
    for _ in range(3):
        refresh(client, auth)
        claim = claim_task("browser")
        execute_browser_task(claim, runner)
        db.expire_all()
        new_counts.append(db.get(FeedTask, claim[0]).new_articles)
    assert new_counts == [12, 8, 0]
    assert db.scalar(select(func.count()).select_from(Article)) == 20
    assert browser_watermark(db, sub["feed_id"]) == stamp + timedelta(seconds=20)
