from datetime import UTC, datetime, timedelta
from pathlib import Path
from types import SimpleNamespace

import pytest
from sqlalchemy import select

from myrss.github_digest import (
    FEED_URL,
    LEGACY_FEED_URL,
    TrendingProject,
    choose_readme_image,
    enrich_weekly_gains,
    is_collection_repo,
    parse_github_trending_html,
    parse_rsshub_trending,
    parse_stars_gained,
    render_html,
    run_slot,
    schedule_due,
    select_candidates,
    setup_feed,
    validate_digest_response,
)
from myrss.models import (
    Feed,
    FeedTask,
    GithubDigestRepo,
    GithubDigestSlot,
    Group,
    Job,
    JobItem,
    Subscription,
    User,
    now,
)
from myrss.pipeline import publish_violations
from myrss.schedule import latest_github_digest_slot
from myrss.worker import schedule, summarize


def test_rsshub_trending_parser_and_stars():
    xml = b'''<?xml version="1.0"?><rss version="2.0"><channel><title>Trending</title>
      <item><title>acme/demo + 1,234 stars this week</title>
      <link>https://github.com/acme/demo</link><description>A useful tool</description></item>
      </channel></rss>'''
    rows = parse_rsshub_trending(xml)
    assert rows[0].repo == "acme/demo"
    assert rows[0].stars_gained_week == 1234
    assert parse_stars_gained("+ 42 stars") == 42


def test_rsshub_real_fixture_parses_structured_facts():
    fixture = Path(__file__).parent / "fixtures/github_digest/rsshub_trending.xml"
    rows = parse_rsshub_trending(fixture.read_bytes())
    assert (rows[0].repo, rows[0].stars, rows[0].stars_gained_week, rows[0].language) == (
        "meta/astryx", 28489, None, "TypeScript"
    )


def test_setup_migrates_legacy_feed_in_place(db):
    owner = User(name="owner")
    feed = Feed(feed_url=LEGACY_FEED_URL, collection_mode="rss")
    db.add_all([owner, feed])
    db.flush()
    group = Group(owner_id=owner.id, name="旧分组")
    sub = Subscription(
        owner_id=owner.id,
        feed_id=feed.id,
        group_id=group.id,
        display_title="旧标题",
        next_refresh_at=now(),
    )
    db.add_all([group, sub])
    db.commit()

    migrated_sub, migrated_group, migrated_feed = setup_feed(db)
    db.commit()
    assert migrated_feed.id == feed.id
    assert migrated_feed.feed_url == FEED_URL
    assert migrated_feed.collection_mode == "digest"
    assert migrated_sub.id == sub.id
    assert migrated_group.name == "GitHub 热门"
    assert db.scalar(select(Feed).where(Feed.feed_url == LEGACY_FEED_URL)) is None
    assert db.scalar(select(Feed).where(Feed.feed_url == FEED_URL)).id == feed.id


def test_digest_feed_is_skipped_by_scheduled_and_manual_refresh(client, auth, db):
    owner = db.scalar(select(User).where(User.name == "test"))
    group = Group(owner_id=owner.id, name="GitHub 热门")
    feed = Feed(feed_url=FEED_URL, collection_mode="digest", title="GitHub 热门")
    db.add_all([group, feed])
    db.flush()
    sub = Subscription(
        owner_id=owner.id,
        feed_id=feed.id,
        group_id=group.id,
        display_title="GitHub 热门",
        next_refresh_at=now(),
    )
    db.add(sub)
    db.commit()

    schedule()
    assert db.scalar(select(FeedTask).where(FeedTask.feed_id == feed.id)) is None

    job_ref = client.post(
        "/api/v1/refresh-jobs", headers=auth, json={"subscription_ids": [sub.id]}
    )
    assert job_ref.status_code == 202
    job_id = job_ref.json()["id"]
    assert db.scalar(select(FeedTask).where(FeedTask.feed_id == feed.id)) is None
    summarize()
    db.expire_all()
    job = db.get(Job, job_id)
    item = db.scalar(select(JobItem).where(JobItem.job_id == job_id))
    assert job.status == "succeeded"
    assert job.result == {"new_articles": 0}
    assert item.status == "succeeded" and item.outcome == "unchanged"
    assert db.scalar(select(FeedTask).where(FeedTask.feed_id == feed.id)) is None


def test_github_trending_real_fixture_parses_structured_facts():
    fixture = Path(__file__).parent / "fixtures/github_digest/github_trending.html"
    rows = parse_github_trending_html(fixture.read_bytes())
    assert (rows[0].repo, rows[0].stars, rows[0].stars_gained_week, rows[0].language) == (
        "sherlock-project/sherlock", 111981, 12401, "Python"
    )


@pytest.mark.parametrize("repo", ["foo/awesome-list", "foo/interview-questions", "foo/roadmap"])
def test_collection_repositories_are_excluded(repo):
    assert is_collection_repo(repo)


def test_thirty_day_dedupe_selection(db):
    db.add(GithubDigestRepo(repo_full_name="old/repo", featured_at=now() - timedelta(days=2)))
    db.add(GithubDigestRepo(repo_full_name="expired/repo", featured_at=now() - timedelta(days=31)))
    db.commit()
    projects = [
        TrendingProject("old/repo", "repo", "https://github.com/old/repo"),
        TrendingProject("expired/repo", "repo", "https://github.com/expired/repo"),
        TrendingProject("new/repo", "repo", "https://github.com/new/repo"),
    ]
    recent = {"old/repo"}
    assert [p.repo for p in select_candidates(projects, recent)] == ["expired/repo", "new/repo"]


def test_selection_preserves_rsshub_order_when_weekly_gain_is_known():
    projects = [
        TrendingProject("old/repo", "repo", "https://github.com/old/repo", stars_gained_week=None),
        TrendingProject("fast/repo", "repo", "https://github.com/fast/repo", stars_gained_week=4600),
        TrendingProject("faster/repo", "repo", "https://github.com/faster/repo", stars_gained_week=6400),
    ]
    assert [p.repo for p in select_candidates(projects, set())] == ["old/repo", "fast/repo", "faster/repo"]


def test_weekly_gain_enrichment_matches_repo_and_preserves_order(monkeypatch):
    projects = [
        TrendingProject("first/repo", "repo", "https://github.com/first/repo"),
        TrendingProject("second/repo", "repo", "https://github.com/second/repo"),
    ]
    html = b'''<main>
      <article><h2><a href="/second/repo">second/repo</a></h2>
        <p class="color-fg-muted">A project</p><a href="/second/repo/stargazers">Stars</a>
        <span>+ 42 stars this week</span></article>
      <article><h2><a href="/first/repo">first/repo</a></h2>
        <p class="color-fg-muted">A project</p><a href="/first/repo/stargazers">Stars</a>
        <span>+ 17 stars this week</span></article>
    </main>'''
    monkeypatch.setattr("myrss.github_digest.fetch", lambda *args, **kwargs: {"content": html})
    enriched = enrich_weekly_gains(projects)
    assert [project.repo for project in enriched] == ["first/repo", "second/repo"]
    assert [project.stars_gained_week for project in enriched] == [17, 42]


def test_weekly_gain_enrichment_failure_keeps_unknown_gains(monkeypatch, caplog):
    projects = [TrendingProject("first/repo", "repo", "https://github.com/first/repo", stars_gained_week=99)]
    monkeypatch.setattr("myrss.github_digest.fetch", lambda *args, **kwargs: (_ for _ in ()).throw(RuntimeError("offline")))
    with caplog.at_level("WARNING", logger="myrss.github_digest"):
        assert enrich_weekly_gains(projects) == projects
    assert projects[0].stars_gained_week is None
    assert "weekly_gain_enrichment_failed" in caplog.text


def test_readme_image_skips_badges_and_uses_first_screenshot():
    readme = '''<p><img src="https://img.shields.io/badge/build-passing-green.svg"></p>
    <p><img src="./docs/screenshot.gif" alt="Screenshot"></p>'''
    assert choose_readme_image(readme, "https://raw.githubusercontent.com/a/b/main/README.md", "social") == "https://raw.githubusercontent.com/a/b/main/docs/screenshot.gif"


def test_readme_image_skips_external_sponsor_banners_and_keeps_hero_fixture():
    stock = (Path(__file__).parent / "fixtures/github_digest/daily_stock_analysis_README.md").read_text()
    assert choose_readme_image(
        stock,
        "https://raw.githubusercontent.com/ZhuLinsen/daily_stock_analysis/main/README.md",
        "social",
    ) == "social"

    openmausbot = (Path(__file__).parent / "fixtures/github_digest/OpenMausBot_README.md").read_text()
    assert choose_readme_image(
        openmausbot,
        "https://raw.githubusercontent.com/milind-soni/OpenMausBot/main/README.md",
        "social",
    ) == "https://raw.githubusercontent.com/milind-soni/OpenMausBot/main/docs/screenshots/hero.png"


def test_render_omits_unknown_facts_and_vague_steps():
    project = TrendingProject("a/b", "b", "https://github.com/a/b", stars=12, readme="安装说明暂缺")
    copy = [{
        "repo": "a/b", "summary": "一个工具", "what_it_is": "解决问题",
        "why_attention": "最近受到关注", "audience": "开发者", "try_steps": ["按 README 安装"],
    }]
    rendered = render_html([project], copy, datetime.now(UTC))
    assert "Stars：12" in rendered
    assert "本周新增" not in rendered
    assert "主要语言" not in rendered
    assert "试试看" not in rendered


def test_digest_json_validation_rejects_extra_keys_and_accepts_strict_rows():
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    good = {"projects": [{"repo": "a/b", "summary": "一个工具", "what_it_is": "解决问题", "why_attention": "本周关注", "audience": "开发者", "try_steps": ["安装并运行"]}]}
    assert validate_digest_response(good, [candidate])[0]["repo"] == "a/b"
    with pytest.raises(ValueError):
        validate_digest_response({"projects": [{**good["projects"][0], "html": "<p>x</p>"}]}, [candidate])


def test_digest_json_validation_rejects_mismatched_numeric_prose():
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b", stars=100, stars_gained_week=10)
    row = {"repo": "a/b", "summary": "一个工具", "what_it_is": "解决问题", "why_attention": "本周新增 11 个星标", "audience": "开发者", "try_steps": ["安装并运行"]}
    with pytest.raises(ValueError, match="fact mismatch"):
        validate_digest_response({"projects": [row]}, [candidate])


def test_digest_json_validation_allows_normal_model_data_and_non_star_numbers():
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b", stars=100, stars_gained_week=10)
    row = {
        "repo": "a/b", "summary": "一个工具", "what_it_is": "提供 150 多个无障碍组件",
        "why_attention": "所用模型可以在本机运行", "audience": "开发者", "try_steps": ["安装并运行"],
    }
    assert validate_digest_response({"projects": [row]}, [candidate])[0] == row


@pytest.mark.parametrize("why_attention", [
    "发布 3 天就受到关注",
    "它用 2 个命令就能跑起来，因此受到关注",
])
def test_digest_json_validation_allows_numbers_near_attention_word(why_attention):
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b", stars=100, stars_gained_week=10)
    row = {
        "repo": "a/b", "summary": "一个工具", "what_it_is": "解决问题", "why_attention": why_attention,
        "audience": "开发者", "try_steps": ["安装并运行"],
    }
    assert validate_digest_response({"projects": [row]}, [candidate])[0] == row


def test_digest_json_validation_drops_bad_rows_when_three_valid_remain(caplog):
    candidates = [
        TrendingProject(f"a/{name}", name, f"https://github.com/a/{name}", stars=100 + index)
        for index, name in enumerate(("one", "two", "three", "four"))
    ]
    def row(repo, text="一个工具"):
        return {
            "repo": repo, "summary": text, "what_it_is": "解决问题", "why_attention": "本周受到关注",
            "audience": "开发者", "try_steps": ["安装并运行"],
        }
    value = {"projects": [row("a/one"), row("a/two", "候选项目中增长最快"), row("a/three"), row("a/four")]}
    with caplog.at_level("WARNING", logger="myrss.github_digest"):
        result = validate_digest_response(value, candidates, minimum_projects=3)
    assert [item["repo"] for item in result] == ["a/one", "a/three", "a/four"]
    assert "github_digest_row_dropped repo=a/two reason=forbidden digest metadata in prose" in caplog.text
    assert "候选项目中增长最快" not in caplog.text


def test_digest_json_validation_rejects_reader_facing_metadata_terms():
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    row = {
        "repo": "a/b", "summary": "一个工具", "what_it_is": "解决数据处理问题",
        "why_attention": "它是候选项目中增长最快的", "audience": "开发者", "try_steps": ["安装并运行"],
    }
    with pytest.raises(ValueError, match="forbidden digest metadata"):
        validate_digest_response({"projects": [row]}, [candidate])


def test_digest_copy_retries_after_forbidden_metadata(monkeypatch):
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    good = {
        "projects": [{
            "repo": "a/b", "summary": "一个工具", "what_it_is": "解决实际问题",
            "why_attention": "本周受到关注", "audience": "开发者", "try_steps": ["安装并运行"],
        }]
    }
    bad = {"projects": [{**good["projects"][0], "why_attention": "它是候选项目中增长最快的"}]}
    responses = iter([bad, good])
    calls = []

    def fake_request(*args, **kwargs):
        calls.append(1)
        return next(responses)

    monkeypatch.setattr("myrss.github_digest.request_batch_haiku", fake_request)
    from myrss.github_digest import generate_copy

    assert generate_copy([candidate], dry_run=True)[0]["repo"] == "a/b"
    assert len(calls) == 2


def test_digest_slot_counts_each_failed_attempt_once(db, monkeypatch):
    slot_at = datetime(2026, 11, 13, 1, 0, tzinfo=UTC)

    def fail_setup(*args, **kwargs):
        raise ValueError("fixture failure")

    monkeypatch.setattr("myrss.github_digest.setup_feed", fail_setup)
    for expected in (1, 2):
        with pytest.raises(RuntimeError, match="fixture failure"):
            run_slot(slot_at)
        db.expire_all()
        row = db.scalar(select(GithubDigestSlot).where(GithubDigestSlot.slot_at == slot_at))
        assert row.attempts == expected
        assert row.status == "failed_retryable"
        row.next_attempt_at = now() - timedelta(seconds=1)
        db.commit()
    for expected in (3, 4):
        with pytest.raises(RuntimeError, match="fixture failure"):
            run_slot(slot_at)
        db.expire_all()
        row = db.scalar(select(GithubDigestSlot).where(GithubDigestSlot.slot_at == slot_at))
        assert row.attempts == expected
        if expected == 3:
            row.next_attempt_at = now() - timedelta(seconds=1)
            db.commit()
    assert row.status == "failed_permanent"


def test_failed_permanent_slot_is_terminal_for_schedule(db, monkeypatch):
    slot_at = latest_github_digest_slot(now())
    assert slot_at is not None
    db.add(GithubDigestSlot(slot_at=slot_at, status="failed_permanent", attempts=4))
    db.commit()
    calls = []

    def fail_generate(*args, **kwargs):
        calls.append(1)
        raise AssertionError("permanent failures must not call Haiku")

    monkeypatch.setattr("myrss.github_digest.generate_copy", fail_generate)
    assert schedule_due() is None
    db.expire_all()
    row = db.scalar(select(GithubDigestSlot).where(GithubDigestSlot.slot_at == slot_at))
    assert row.status == "failed_permanent"
    assert calls == []


def test_run_slot_respects_retryable_backoff(db, monkeypatch):
    slot_at = latest_github_digest_slot(now())
    assert slot_at is not None
    retry_at = now() + timedelta(hours=1)
    db.add(GithubDigestSlot(slot_at=slot_at, status="failed_retryable", attempts=1, next_attempt_at=retry_at))
    db.commit()
    calls = []

    def fail_generate(*args, **kwargs):
        calls.append(1)
        raise AssertionError("backoff must prevent a new Haiku call")

    monkeypatch.setattr("myrss.github_digest.generate_copy", fail_generate)
    assert run_slot(slot_at) is None
    db.expire_all()
    row = db.scalar(select(GithubDigestSlot).where(GithubDigestSlot.slot_at == slot_at))
    assert row.status == "failed_retryable"
    assert row.attempts == 1
    assert row.next_attempt_at == retry_at
    assert calls == []


def test_schedule_due_retries_stale_running_slot(db, monkeypatch):
    slot_at = latest_github_digest_slot(now())
    assert slot_at is not None
    db.add(GithubDigestSlot(slot_at=slot_at, status="running", updated_at=now() - timedelta(minutes=31)))
    db.commit()
    called = []

    def fake_run(slot):
        called.append(slot)
        return "article-id"

    monkeypatch.setattr("myrss.github_digest.run_slot", fake_run)
    assert schedule_due() == "article-id"
    assert called == [slot_at]


def test_digest_slot_is_mon_wed_fri_nine_beijing():
    value = datetime(2026, 11, 16, 1, 0, tzinfo=UTC)  # Monday 09:00 in Shanghai
    assert latest_github_digest_slot(value) == value


def test_publish_gate_rejects_remote_image_until_localized():
    article = SimpleNamespace(
        media_kind=None,
        browser_metadata=None,
        platform="github",
        content_source="feed",
        content_extent="full",
        content_text="中文正文足够长",
        content_html='<p>中文正文</p><img src="https://example.com/x.png">',
        content_html_zh='<p>中文正文</p><img src="https://example.com/x.png">',
        cover_image_url=None,
        translation=None,
        title="GitHub 热门",
        title_zh="GitHub 热门",
        summary="摘要",
        summary_zh="摘要",
    )
    assert "remote_image" in publish_violations(article, None)
