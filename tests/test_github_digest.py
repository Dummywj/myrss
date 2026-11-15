from datetime import UTC, datetime, timedelta
from types import SimpleNamespace

import pytest

from myrss.github_digest import (
    TrendingProject,
    choose_readme_image,
    is_collection_repo,
    parse_rsshub_trending,
    parse_stars_gained,
    select_candidates,
    validate_digest_response,
)
from myrss.models import GithubDigestRepo, now
from myrss.pipeline import publish_violations
from myrss.schedule import latest_github_digest_slot


def test_rsshub_trending_parser_and_stars():
    xml = b'''<?xml version="1.0"?><rss version="2.0"><channel><title>Trending</title>
      <item><title>acme/demo + 1,234 stars this week</title>
      <link>https://github.com/acme/demo</link><description>A useful tool</description></item>
      </channel></rss>'''
    rows = parse_rsshub_trending(xml)
    assert rows[0].repo == "acme/demo"
    assert rows[0].stars_gained_week == 1234
    assert parse_stars_gained("+ 42 stars") == 42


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


def test_readme_image_skips_badges_and_uses_first_screenshot():
    readme = '''<p><img src="https://img.shields.io/badge/build-passing-green.svg"></p>
    <p><img src="./docs/screenshot.gif" alt="Screenshot"></p>'''
    assert choose_readme_image(readme, "https://raw.githubusercontent.com/a/b/main/README.md", "social") == "https://raw.githubusercontent.com/a/b/main/docs/screenshot.gif"


def test_digest_json_validation_rejects_extra_keys_and_accepts_strict_rows():
    candidate = TrendingProject("a/b", "b", "https://github.com/a/b")
    good = {"projects": [{"repo": "a/b", "summary": "一个工具", "what_it_is": "解决问题", "why_attention": "本周关注", "audience": "开发者", "try_steps": ["安装并运行"]}]}
    assert validate_digest_response(good, [candidate])[0]["repo"] == "a/b"
    with pytest.raises(ValueError):
        validate_digest_response({"projects": [{**good["projects"][0], "html": "<p>x</p>"}]}, [candidate])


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
