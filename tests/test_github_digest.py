from datetime import UTC, datetime, timedelta
from pathlib import Path
from types import SimpleNamespace
from zoneinfo import ZoneInfo

import pytest
from sqlalchemy import select

from myrss.github_digest import (
    FEED_URL,
    LEGACY_FEED_URL,
    TrendingProject,
    choose_readme_image,
    enrich_weekly_gains,
    generate_copy,
    is_collection_repo,
    parse_github_trending_html,
    parse_rsshub_trending,
    parse_stars_gained,
    recent_repo_history,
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
from myrss.schedule import latest_github_digest_slot, next_github_digest_slot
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
    slot_at = datetime(2026, 12, 1, 1, tzinfo=UTC)
    db.add_all([
        GithubDigestRepo(repo_full_name="recent/repo", featured_at=slot_at - timedelta(days=2)),
        GithubDigestRepo(repo_full_name="boundary/repo", featured_at=slot_at - timedelta(days=30)),
        GithubDigestRepo(repo_full_name="expired/repo", featured_at=slot_at - timedelta(days=30, seconds=1)),
    ])
    db.commit()
    projects = [
        TrendingProject(f"{owner}/repo", "repo", f"https://github.com/{owner}/repo")
        for owner in ("recent", "boundary", "expired", "new", "New")
    ]
    recent = recent_repo_history(db, slot_at)
    assert [p.repo for p in select_candidates(projects, recent, slot_at, limit=2)] == ["expired/repo", "new/repo"]
    assert [p.repo for p in select_candidates(projects, recent, slot_at)] == [
        "expired/repo", "new/repo", "boundary/repo",
    ]


def test_selection_preserves_rsshub_order_when_weekly_gain_is_known():
    projects = [
        TrendingProject("old/repo", "repo", "https://github.com/old/repo", stars_gained_week=None),
        TrendingProject("fast/repo", "repo", "https://github.com/fast/repo", stars_gained_week=4600),
        TrendingProject("faster/repo", "repo", "https://github.com/faster/repo", stars_gained_week=6400),
    ]
    assert [p.repo for p in select_candidates(projects, {}, now())] == ["old/repo", "fast/repo", "faster/repo"]


def test_due_digest_fills_previously_empty_weekly_list_and_records_each_repo_once(db, monkeypatch):
    slot_at = datetime(2026, 12, 1, 1, tzinfo=UTC)
    history = [
        ("latest", timedelta(days=7, seconds=-1)),
        ("boundary", timedelta(days=7)),
        ("changed", timedelta(days=21)),
        ("Changed", timedelta(days=3)),
        ("tie-first", timedelta(days=12)),
        ("tie-second", timedelta(days=12)),
        ("oldest", timedelta(days=25)),
        ("next", timedelta(days=9)),
        ("too-recent", timedelta(days=6)),
        ("current", timedelta()),
        ("recent", timedelta(days=2)),
    ]
    db.add_all([
        GithubDigestRepo(repo_full_name=f"a/{name}", featured_at=slot_at - age)
        for name, age in history
    ])
    db.commit()
    ranked_names = [name for name, _ in history if name != "Changed"]
    ranked_names.insert(ranked_names.index("oldest"), "OLDEST")
    candidates = [
        TrendingProject(f"a/{name}", name, f"https://github.com/a/{name}", is_collection=name.startswith("list-"))
        for name in [*(f"list-{i}" for i in range(5)), *ranked_names]
    ]
    generated = []

    def generate(selected):
        repos = [project.repo for project in selected]
        generated.append(repos)
        return {"hook": "榜单播报", "projects": [_digest_row(repo) for repo in repos]}

    monkeypatch.setattr("myrss.github_digest.now", lambda: slot_at)
    monkeypatch.setattr("myrss.github_digest.fetch_candidates", lambda: candidates)
    monkeypatch.setattr("myrss.github_digest.enrich_project", lambda project: project)
    monkeypatch.setattr("myrss.github_digest.generate_copy", generate)

    article_id = schedule_due()
    assert article_id is not None
    assert schedule_due() == article_id
    assert generated == [["a/OLDEST", "a/tie-first", "a/tie-second", "a/next", "a/boundary"]]
    stored = db.scalars(select(GithubDigestRepo.repo_full_name).where(GithubDigestRepo.article_id == article_id))
    assert sorted(stored) == sorted(generated[0])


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


def _digest_row(repo="a/b", **overrides):
    row = {
        "repo": repo,
        "headline": "小而能打",
        "blurb": "这是一个面向日常工作的实用工具。它把复杂步骤拆成清晰的操作，用户可以按项目说明快速跑起来。对需要稳定效率的开发者很有帮助，遇到重复任务时尤其省心。它适合拿来处理琐碎工作，也方便团队一起维护和改进。",
        "audience": "开发者",
        "try_steps": [],
    }
    row.update(overrides)
    return row


def test_digest_json_validation_contract_and_extra_keys():
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    good = {"hook": "Meta 和 Sherlock 轮番上场", "projects": [_digest_row()]}
    assert validate_digest_response(good, [candidate])["projects"][0]["repo"] == "a/b"
    with pytest.raises(ValueError, match="invalid digest envelope"):
        validate_digest_response({"projects": [_digest_row()]}, [candidate])
    with pytest.raises(ValueError, match="invalid digest envelope"):
        validate_digest_response({**good, "extra": 1}, [candidate])


@pytest.mark.parametrize("text", ["一周涨了一万二", "1.2 万星", "一万二颗星", "涨了 1.2 万", "上万星", "新增 5000", "十颗星", "近万星", "数万星", "几万星", "上千星"])
def test_digest_json_validation_rejects_star_numbers(text):
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    text = text + "，" + "这段介绍补充具体用法和适用人群，方便读者理解项目。" * 4
    with pytest.raises(ValueError, match="star or gain numbers"):
        validate_digest_response({"hook": "榜单播报", "projects": [_digest_row(blurb=text)]}, [candidate])


def test_digest_json_validation_allows_non_star_numbers():
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    row = _digest_row(blurb="150+ 组件，做了八年还在更新。这个工具把常见流程整理成容易理解的步骤，开发者可以直接按说明使用，也能快速找到适合自己的场景。遇到重复任务时，它能让团队少走弯路并保持稳定产出。")
    assert validate_digest_response({"hook": "榜单播报", "projects": [row]}, [candidate])["projects"] == [row]


@pytest.mark.parametrize("text", ["一周涨得猛", "一个插件"])
def test_digest_json_validation_allows_lone_chinese_numeral(text):
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    row = _digest_row(blurb=text + "。" + "这个工具把常见流程整理成容易理解的步骤，开发者可以直接按说明使用，也能快速找到适合自己的场景。遇到重复任务时，它能让团队少走弯路并保持稳定产出。需要协作时也容易交接。")
    assert validate_digest_response({"hook": "榜单播报", "projects": [row]}, [candidate])["projects"] == [row]


@pytest.mark.parametrize("prefix", ["本期看点：", "本期看点:"])
def test_digest_json_validation_strips_hook_prefix(prefix):
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    value = validate_digest_response({"hook": prefix + "榜单播报", "projects": [_digest_row()]}, [candidate])
    assert value["hook"] == "榜单播报"
    rendered = render_html([candidate], {"hook": prefix + "榜单播报", "projects": [_digest_row()]}, datetime.now(UTC))
    assert rendered.count("本期看点") == 1


def test_digest_json_validation_blurb_and_audience_limits():
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    with pytest.raises(ValueError, match="blurb length"):
        validate_digest_response({"hook": "榜单播报", "projects": [_digest_row(blurb="短" * 79)]}, [candidate])
    with pytest.raises(ValueError, match="blurb length"):
        validate_digest_response({"hook": "榜单播报", "projects": [_digest_row(blurb="长" * 321)]}, [candidate])
    row = _digest_row(audience="人" * 20)
    assert validate_digest_response({"hook": "榜单播报", "projects": [row]}, [candidate])["projects"] == [row]
    with pytest.raises(ValueError, match="audience too long"):
        validate_digest_response({"hook": "榜单播报", "projects": [_digest_row(audience="开发者和产品工程团队以及管理者与项目负责人")]}, [candidate])


@pytest.mark.parametrize("length", [80, 320])
def test_digest_json_validation_accepts_blurb_boundary(length):
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    row = _digest_row(blurb="文" * length)
    assert validate_digest_response({"hook": "榜单播报", "projects": [row]}, [candidate])["projects"] == [row]


def test_generate_copy_retries_three_times_with_validation_feedback(monkeypatch):
    candidates = [TrendingProject(f"a/{name}", name, f"https://github.com/a/{name}") for name in ("one", "two", "three")]
    batches = []

    def sender(batch, key):
        batches.append(batch)
        return {"hook": "榜单播报", "projects": [_digest_row("a/one"), _digest_row("a/two")]}

    monkeypatch.setattr("myrss.github_digest.request_batch_haiku", sender)
    with pytest.raises(ValueError, match="有效项目只有 2 个"):
        generate_copy(candidates, dry_run=True)
    assert len(batches) == 3
    assert batches[0][0]["_github_digest_retry_error"] == ""
    assert all("有效项目只有 2 个" in batch[0]["_github_digest_retry_error"] for batch in batches[1:])


def test_digest_json_validation_drops_banned_row_when_three_valid_remain(caplog):
    candidates = [TrendingProject(f"a/{name}", name, f"https://github.com/a/{name}") for name in ("one", "two", "three", "four")]
    rows = [_digest_row(f"a/{name}") for name in ("one", "two", "three", "four")]
    rows[1]["blurb"] = "不仅快还稳。" + rows[1]["blurb"]
    value = {"hook": "四个项目轮番上榜", "projects": rows}
    with caplog.at_level("WARNING", logger="myrss.github_digest"):
        result = validate_digest_response(value, candidates, minimum_projects=3)
    assert [item["repo"] for item in result["projects"]] == ["a/one", "a/three", "a/four"]
    assert "banned stock phrase" in caplog.text


@pytest.mark.parametrize("dry_run", [True, False])
def test_generate_copy_retries_dropped_rows_with_repo_and_reason(monkeypatch, dry_run):
    candidates = [TrendingProject(f"a/{name}", name, f"https://github.com/a/{name}") for name in ("one", "two", "three", "four")]
    calls = []

    def sender(batch, key, **kwargs):
        calls.append(batch)
        rows = [_digest_row(p.repo) for p in candidates]
        if len(calls) == 1:
            rows[1]["audience"] = "人" * 21
        return {"hook": "四个项目轮番上榜", "projects": rows}

    monkeypatch.setattr("myrss.github_digest.request_batch_haiku", sender)
    monkeypatch.setattr("myrss.github_digest.budgeted_request", sender)
    result = generate_copy(candidates, dry_run=dry_run)
    assert len(calls) == 2
    assert "a/two: audience too long" in calls[1][0]["_github_digest_retry_error"]
    assert len(result["projects"]) == 4


@pytest.mark.parametrize("hook", ["TWO 这次抢镜", "A/TWO 这次抢镜", "大家一起抢镜"])
def test_generate_copy_accepts_partial_only_at_final_attempt_and_repairs_named_hook(monkeypatch, hook):
    candidates = [TrendingProject(f"a/{name}", name, f"https://github.com/a/{name}") for name in ("one", "two", "three", "four")]
    calls = []

    def sender(batch, key):
        calls.append(batch)
        rows = [_digest_row(p.repo, headline="标题" * 12) for p in reversed(candidates)]
        next(row for row in rows if row["repo"] == "a/two")["audience"] = "人" * 21
        return {"hook": hook, "projects": rows}

    monkeypatch.setattr("myrss.github_digest.request_batch_haiku", sender)
    result = generate_copy(candidates, dry_run=True)
    assert len(calls) == 3
    assert len(result["projects"]) == 3
    expected = "No.1 one：" + "标题" * 12 if "two" in hook.casefold() else hook
    assert result["hook"] == expected
    assert len(result["hook"]) <= 60


def test_generate_copy_partial_hook_fallback_fits_long_names(monkeypatch):
    candidates = [TrendingProject(f"a/{name}", name, f"https://github.com/a/{name}") for name in ("long" * 20, "two", "three", "four")]
    rows = [_digest_row(p.repo, headline="标题" * 12) for p in candidates]
    rows[1]["audience"] = "人" * 21
    monkeypatch.setattr("myrss.github_digest.request_batch_haiku", lambda *a: {"hook": "two 抢镜", "projects": rows})
    assert len(generate_copy(candidates, dry_run=True)["hook"]) == 60


def test_render_order_facts_and_verified_try_step():
    first = TrendingProject("a/first", "first", "https://github.com/a/first", stars=12, stars_gained_week=3, language="Python", readme="```\npip install first\n```")
    second = TrendingProject("a/second", "second", "https://github.com/a/second", stars=20, language="Go", readme="安装说明暂缺")
    copy = {"hook": "两个项目抢镜", "projects": [_digest_row("a/second", headline="后来的先上", blurb="第二个"), _digest_row("a/first", headline="先来的更稳", blurb="第一个", try_steps=["pip install first"])]}
    rendered = render_html([first, second], copy, datetime.now(UTC))
    assert rendered.index("No.1 ") < rendered.index("No.2 ")
    assert "⭐ 20 · Go ｜ 适合：开发者" in rendered
    assert "⭐ 12 · 本周 +3 · Python ｜ 适合：开发者" in rendered
    assert "🔧 上手：pip install first" in rendered


def test_summary_equals_hook(db):
    from myrss.github_digest import create_article
    feed = Feed(feed_url="https://example.test/feed")
    db.add(feed)
    db.flush()
    project = TrendingProject("a/b", "b", "https://github.com/a/b")
    copy = {"hook": "本期看点在这里", "projects": [_digest_row()]}
    article = create_article(db, datetime.now(UTC), [project], copy, feed.id)
    assert article.summary == article.summary_zh == "本期看点在这里"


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


BEIJING = ZoneInfo("Asia/Shanghai")


@pytest.mark.parametrize(
    (
        "local_date",
        "expected_latest_before",
        "expected_latest_at",
        "expected_next_before",
        "expected_next_at",
    ),
    [
        (
            datetime(2026, 11, 15, tzinfo=BEIJING),
            datetime(2026, 11, 13, tzinfo=BEIJING),
            datetime(2026, 11, 15, tzinfo=BEIJING),
            datetime(2026, 11, 15, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
        ),
        (
            datetime(2026, 11, 16, tzinfo=BEIJING),
            datetime(2026, 11, 15, tzinfo=BEIJING),
            datetime(2026, 11, 15, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
        ),
        (
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 15, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
        ),
        (
            datetime(2026, 11, 18, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
        ),
        (
            datetime(2026, 11, 19, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
        ),
        (
            datetime(2026, 11, 20, tzinfo=BEIJING),
            datetime(2026, 11, 17, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
            datetime(2026, 11, 22, tzinfo=BEIJING),
        ),
        (
            datetime(2026, 11, 21, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
            datetime(2026, 11, 20, tzinfo=BEIJING),
            datetime(2026, 11, 22, tzinfo=BEIJING),
            datetime(2026, 11, 22, tzinfo=BEIJING),
        ),
    ],
)
def test_digest_slot_is_sun_tue_fri_nine_beijing(
    local_date,
    expected_latest_before,
    expected_latest_at,
    expected_next_before,
    expected_next_at,
):
    before_nine = local_date.replace(hour=8, minute=59)
    at_nine = local_date.replace(hour=9)
    after_nine = local_date.replace(hour=9, minute=1)

    def slot(date_at_midnight):
        return date_at_midnight.replace(hour=9).astimezone(UTC)

    assert latest_github_digest_slot(before_nine.astimezone(UTC)) == slot(expected_latest_before)
    assert latest_github_digest_slot(at_nine.astimezone(UTC)) == slot(expected_latest_at)
    assert latest_github_digest_slot(after_nine.astimezone(UTC)) == slot(expected_latest_at)
    assert next_github_digest_slot(before_nine.astimezone(UTC)) == slot(expected_next_before)
    assert next_github_digest_slot(at_nine.astimezone(UTC)) == slot(expected_next_at)
    assert next_github_digest_slot(after_nine.astimezone(UTC)) == slot(expected_next_at)


def test_publish_gate_rejects_remote_image_until_localized():
    article = SimpleNamespace(
        media_kind=None,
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
