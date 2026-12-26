"""Collect, write, and publish the private GitHub trending digest.

The module deliberately keeps the model responsible for prose only.  Repository facts,
links, images, sanitization, and article HTML are all produced by Python.
"""

from __future__ import annotations

import json
import logging
import os
import re
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from html import escape
from html.parser import HTMLParser
from urllib.error import HTTPError, URLError
from urllib.parse import urljoin, urlparse
from urllib.request import Request, urlopen
from zoneinfo import ZoneInfo

from lxml import html
from sqlalchemy import func, select, text
from sqlalchemy.orm import Session

from myrss import translation
from myrss.collector import fetch, parse_feed
from myrss.config import settings
from myrss.db import engine
from myrss.models import (
    Article,
    ArticleFeed,
    Feed,
    GithubDigestRepo,
    GithubDigestSlot,
    Group,
    Subscription,
    User,
    now,
    uid,
)
from myrss.translation import (
    GITHUB_DIGEST_PROMPT as GITHUB_DIGEST_PROMPT,
)
from myrss.translation import (
    BudgetExceeded,
    budgeted_request,
    request_batch_haiku,
)

RSSHUB_ROUTE = "/github/trending/weekly/any"
LEGACY_FEED_URL = "http://rsshub:1200" + RSSHUB_ROUTE
FEED_URL = "https://rsshub.app" + RSSHUB_ROUTE
DIGEST_COLLECTION_MODE = "digest"
GROUP_NAME = "GitHub 热门"
FEED_TITLE = "GitHub 热门"
MAX_PROJECTS = 5
DEDUP_DAYS = 30
REPEAT_MIN_DAYS = 7
BEIJING = ZoneInfo("Asia/Shanghai")
TRENDING_URL = "https://github.com/trending?since=weekly"
log = logging.getLogger("myrss.github_digest")

COLLECTION_WORDS = re.compile(
    r"(?:^|[\W_])(?:awesome|tutorials?|courses?|interview(?:-question)?s?|books?|"
    r"roadmaps?|cheat[- ]?sheets?|prompt(?:s)?|resources?|links?|skills?)(?:$|[\W_])",
    re.I,
)
REPO_RE = re.compile(r"(?:https?://)?(?:www\.)?github\.com/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)")
TRENDING_NAV_OWNERS = {"features", "security", "en", "open-source", "resources", "enterprise", "apps", "sponsors", "meta"}
WEEKLY_STARS_RE = re.compile(
    r"(?:\+\s*|gained\s+)([\d,]+)|([\d,]+)\s*(?:stars?|颗星)\s+(?:this\s+week|this\s+weekend)",
    re.I,
)
TOTAL_STARS_RE = re.compile(r"\b(?:stars?|星标)\s*[:：]\s*([\d,]+)", re.I)
LANGUAGE_RE = re.compile(
    r"\b(?:language|主要语言)\s*[:：]\s*(.+?)(?=\s+(?:stars?|forks?)\s*[:：]|$)", re.I
)
COMMAND_RE = re.compile(
    r"(?:^|[`\s>])((?:npm|npx|pnpm|yarn|pipx?|uv|python3?|docker|git|cargo|go|make|brew|curl|wget)\s+[^`\n<]{1,180}|(?:\./|bash\s+)[^`\n<]{1,180})",
    re.I,
)
HTML_TAG_RE = re.compile(r"<[^>]+>")
SPONSOR_IMAGE_RE = re.compile(r"(?:sponsors?|adverts?|backers|赞助|广告|(?<![a-z])ads?(?![a-z]))", re.I)
FORBIDDEN_META_RE = re.compile(r"(?:候选(?:项目)?|输入数据|提供的数据|根据数据|数据显示|RSSHub)", re.I)
PROSE_FIELDS = ("hook", "headline", "blurb", "audience")
STAR_NUMBER_RE = re.compile(
    r"(?:\d[\d,.]*\s*(?:万|千|百|亿)?|(?:上|数|几|近)(?:万|千)|"
    r"[零〇一二三四五六七八九两十百千万亿]{2,}|[十百千万亿])"
)
STAR_CONTEXT_RE = re.compile(r"(?i)(?:stars?|星|标星|涨|新增|增长)")
BANNED_STYLE_RE = re.compile(
    r"值得一提|不仅[\s\S]{0,24}还|无论是[\s\S]{0,24}还是|赋能|助力|一站式|强大的|"
    r"革命性|在当今|总之|简而言之|旨在|致力于|解决方案|因此受到关注|堪称|引发热议"
)


def trusted_feed_url() -> str:
    """Build the digest route on the operator-configured trusted alias host."""
    return f"https://{settings().trusted_rsshub_alias_host}{RSSHUB_ROUTE}"


@dataclass
class TrendingProject:
    repo: str
    name: str
    url: str
    description: str = ""
    stars: int | None = None
    stars_gained_week: int | None = None
    language: str = ""
    readme: str = ""
    image_url: str | None = None
    is_collection: bool = False
    model: dict = field(default_factory=dict)


def _plain(value: str | None) -> str:
    if not value:
        return ""
    return " ".join(HTML_TAG_RE.sub(" ", value).split())


def parse_stars_gained(value: str | None) -> int | None:
    """Extract the weekly delta from RSSHub's human-readable title/summary."""
    text_value = _plain(value)
    matches = list(WEEKLY_STARS_RE.finditer(text_value))
    if not matches:
        return None
    match = matches[-1]
    return int(next(group for group in match.groups() if group).replace(",", ""))


def parse_total_stars(value: str | None) -> int | None:
    """Extract a repository's total stars from a structured source field."""
    match = TOTAL_STARS_RE.search(_plain(value))
    return int(match.group(1).replace(",", "")) if match else None


def parse_language(value: str | None) -> str:
    match = LANGUAGE_RE.search(_plain(value))
    return match.group(1).strip() if match else ""


def repo_from_value(value: str | None) -> str | None:
    match = REPO_RE.search(value or "")
    if match:
        return f"{match.group(1)}/{match.group(2).removesuffix('.git')}"
    path = (value or "").split("?", 1)[0].split("#", 1)[0].strip("/")
    parts = path.split("/")
    if len(parts) == 2 and all(re.fullmatch(r"[A-Za-z0-9_.-]+", item) for item in parts):
        return f"{parts[0]}/{parts[1].removesuffix('.git')}"
    return None


def is_collection_repo(repo: str, title: str = "", description: str = "") -> bool:
    """Cheap first-pass filter for list-like repositories."""
    value = f"{repo} {title} {description}".replace("/", " ")
    return bool(COLLECTION_WORDS.search(value) or re.search(
        r"(?:awesome|collection|curated|list of|合集|教程|课程|面试题|书籍|路线图|提示词)",
        value,
        re.I,
    ))


def parse_rsshub_trending(content: bytes | str, base: str = FEED_URL) -> list[TrendingProject]:
    """Parse RSSHub weekly trending items into normalized project candidates."""
    parsed = parse_feed(content.encode() if isinstance(content, str) else content, base)
    result: list[TrendingProject] = []
    seen: set[str] = set()
    for entry in parsed["entries"]:
        repo = repo_from_value(entry.get("url")) or repo_from_value(entry.get("title"))
        if not repo or repo in seen:
            continue
        title = _plain(entry.get("title"))
        description = _plain(entry.get("summary")) or _plain(entry.get("content_text"))
        candidate = TrendingProject(
            repo=repo,
            name=repo.rsplit("/", 1)[-1],
            url=f"https://github.com/{repo}",
            description=description[:2000],
            stars=parse_total_stars(description),
            stars_gained_week=parse_stars_gained(f"{title} {description}"),
            language=parse_language(description),
            is_collection=is_collection_repo(repo, title, description),
        )
        seen.add(repo)
        result.append(candidate)
    return result


def parse_github_trending_html(content: bytes | str) -> list[TrendingProject]:
    """Small fallback parser used by the host dry-run when RSSHub is unavailable."""
    text_value = content.decode("utf-8", "replace") if isinstance(content, bytes) else content
    root = html.fromstring(text_value)
    result, seen = [], set()
    for article in root.xpath("//article"):
        anchor = article.xpath(".//h2//a[@href][1]")
        if not anchor:
            continue
        repo = repo_from_value(anchor[0].get("href"))
        if not repo or repo in seen or repo.count("/") != 1:
            continue
        if repo.split("/", 1)[0].lower() in TRENDING_NAV_OWNERS:
            continue
        text_content = " ".join(article.text_content().split())
        description = " ".join(article.xpath('.//p[contains(@class,"color-fg-muted")][1]//text()'))
        language = " ".join(article.xpath('.//*[@itemprop="programmingLanguage"][1]//text()')).strip()
        stars_link = article.xpath('.//a[contains(@href,"/stargazers")][1]')
        stars = parse_number(stars_link[0].text_content()) if stars_link else None
        result.append(TrendingProject(
            repo=repo,
            name=repo.rsplit("/", 1)[-1],
            url=f"https://github.com/{repo}",
            description=(description or text_content)[:2000],
            stars=stars,
            stars_gained_week=parse_stars_gained(text_content),
            language=language,
            is_collection=is_collection_repo(repo, text_content, description),
        ))
        seen.add(repo)
    return result


def enrich_weekly_gains(projects: list[TrendingProject]) -> list[TrendingProject]:
    """Fill RSSHub candidates' weekly gains from GitHub's public trending page.

    RSSHub remains the source of candidates and their order.  A failure to fetch or
    parse the public page is deliberately non-fatal: the digest can still be published
    with its RSSHub facts and without a weekly gain field.
    """
    if not projects:
        return projects
    try:
        response = fetch(TRENDING_URL, public_only=True, accept="text/html")
        trending = parse_github_trending_html(response["content"])
    except Exception:
        log.warning("github_digest_weekly_gain_enrichment_failed", exc_info=True)
        for project in projects:
            project.stars_gained_week = None
        return projects
    gains = {
        project.repo: project.stars_gained_week
        for project in trending
        if project.stars_gained_week is not None
    }
    for project in projects:
        project.stars_gained_week = gains.get(project.repo)
    return projects


def parse_number(value: str | None) -> int | None:
    if not value:
        return None
    value = value.strip().replace(",", "")
    return int(value) if value.isdigit() else None


def _github_request(url: str, *, accept: str = "application/vnd.github+json") -> bytes:
    headers = {"Accept": accept, "User-Agent": "myrss-github-digest"}
    token = os.getenv("MYRSS_GITHUB_TOKEN")
    if token:
        headers["Authorization"] = "Bearer " + token
    request = Request(url, headers=headers)
    with urlopen(request, timeout=30) as response:
        return response.read(5_000_000)


def _meaningful_image(src: str, alt: str = "", width: str = "", height: str = "") -> bool:
    value = f"{src} {alt}".lower()
    if not src or src.lower().startswith("data:") or any(
        token in value for token in ("shields.io", "badge", "travis-ci", "github.com/actions")
    ):
        return False
    image_path_and_alt = f"{urlparse(src).path} {alt}"
    if SPONSOR_IMAGE_RE.search(image_path_and_alt):
        return False
    if src.lower().split("?", 1)[0].endswith(".svg"):
        return False
    try:
        if width and int(width) < 120 or height and int(height) < 80:
            return False
    except ValueError:
        pass
    return True


class _ReadmeImages(HTMLParser):
    def __init__(self, base: str, readme_url: str):
        super().__init__(convert_charrefs=True)
        self.base = base
        self.readme_url = readme_url
        self.link_href: str | None = None
        self.image: str | None = None

    def handle_starttag(self, tag, attrs):
        values = dict(attrs)
        if tag == "a" and self.link_href is None:
            self.link_href = values.get("href") or ""
            return
        if self.image or tag != "img":
            return
        src = values.get("src") or values.get("data-src") or ""
        if (
            _meaningful_image(src, values.get("alt", ""), values.get("width", ""), values.get("height", ""))
            and _allowed_image_link(self.link_href, self.readme_url)
        ):
            self.image = urljoin(self.base, src)

    def handle_endtag(self, tag):
        if tag == "a":
            self.link_href = None


def _allowed_image_link(href: str | None, readme_url: str) -> bool:
    """Allow local/repository image links, filtering common sponsor banners."""
    if not href:
        return True
    target = urlparse(urljoin(readme_url, href))
    if target.scheme not in {"http", "https"}:
        return True
    readme = urlparse(readme_url)
    if target.netloc.lower() == readme.netloc.lower():
        return True
    match = re.match(r"/([^/]+)/([^/]+)(?:/|$)", readme.path)
    if match and target.netloc.lower() in {"github.com", "www.github.com"}:
        return target.path.lower().startswith(f"/{match.group(1)}/{match.group(2)}".lower())
    return False


def choose_readme_image(readme: str, readme_url: str, social_url: str) -> str:
    parser = _ReadmeImages(readme_url, readme_url)
    parser.feed(readme or "")
    if parser.image:
        return parser.image
    # Most READMEs use Markdown image syntax instead of literal HTML.
    for match in re.finditer(r"!\[([^\]]*)\]\(([^)\s]+)(?:\s+[^)]*)?\)", readme or ""):
        src, alt = match.group(2), match.group(1)
        wrapped_link = None
        if match.start() and readme[match.start() - 1] == "[":
            outer = re.match(r"\]\(([^)\s]+)", readme[match.end():])
            wrapped_link = outer.group(1) if outer else None
        if _meaningful_image(src, alt) and _allowed_image_link(wrapped_link, readme_url):
            return urljoin(readme_url, src)
    return social_url


def enrich_project(project: TrendingProject) -> TrendingProject:
    owner, name = project.repo.split("/", 1)
    api_url = f"https://api.github.com/repos/{owner}/{name}"
    try:
        metadata = json.loads(_github_request(api_url))
        project.name = metadata.get("name") or project.name
        project.description = (metadata.get("description") or project.description or "")[:2000]
        if project.stars is None and metadata.get("stargazers_count") is not None:
            project.stars = int(metadata["stargazers_count"])
        if not project.language and metadata.get("language"):
            project.language = metadata["language"]
        branch = metadata.get("default_branch") or "main"
    except (HTTPError, URLError, OSError, ValueError, TypeError):
        branch = "main"
    readme_url = f"https://raw.githubusercontent.com/{owner}/{name}/{branch}/README.md"
    try:
        project.readme = _github_request(readme_url, accept="text/plain").decode("utf-8", "replace")[:120000]
    except (HTTPError, URLError, OSError):
        project.readme = ""
    project.image_url = choose_readme_image(
        project.readme,
        readme_url,
        f"https://opengraph.githubassets.com/1/{project.repo}",
    )
    return project


def fetch_candidates(*, route_url: str | None = None, allow_fallback: bool = False) -> list[TrendingProject]:
    route_url = route_url or trusted_feed_url()
    try:
        response = fetch(route_url)
        projects = parse_rsshub_trending(response["content"], response.get("url") or route_url)
        return enrich_weekly_gains(projects)
    except Exception:
        if not allow_fallback:
            raise
        # This path is intentionally only a fallback for CLI dry-runs on the host.  Production
        # uses the trusted internal RSSHub route above.
        response = fetch(TRENDING_URL, public_only=True, accept="text/html")
        return parse_github_trending_html(response["content"])


def select_candidates(
    projects: list[TrendingProject],
    recent_history: dict[str, datetime],
    slot_at: datetime,
    limit: int = MAX_PROJECTS,
) -> list[TrendingProject]:
    fresh: list[TrendingProject] = []
    repeats: list[tuple[datetime, TrendingProject]] = []
    seen: set[str] = set()
    repeat_cutoff = slot_at - timedelta(days=REPEAT_MIN_DAYS)
    for project in projects:
        repo_key = project.repo.lower()
        if project.is_collection or repo_key in seen:
            continue
        seen.add(repo_key)
        last_featured = recent_history.get(repo_key)
        if last_featured is None:
            fresh.append(project)
        elif last_featured <= repeat_cutoff:
            repeats.append((last_featured, project))

    shortfall = limit - len(fresh)
    if shortfall <= 0:
        return fresh[:limit]
    # Stable sorting keeps weekly ranking order among equally old appearances.
    repeats.sort(key=lambda repeat: repeat[0])
    return fresh + [project for _, project in repeats[:shortfall]]


def _candidate_payload(projects: list[TrendingProject]) -> list[dict]:
    return [{
        "repo": p.repo,
        "name": p.name,
        "description": p.description,
        "stars": p.stars,
        "stars_gained_week": p.stars_gained_week,
        "language": p.language or None,
        "readme_excerpt": _plain(p.readme)[:5000],
    } for p in projects]


def _normalize_hook(hook: str) -> str:
    return re.sub(r"^本期看点[：:]\s*", "", hook.strip())


def _validate_digest_row(
    row: object,
    candidate_by_repo: dict[str, TrendingProject],
    seen: set[str],
) -> dict:
    keys = {"repo", "headline", "blurb", "audience", "try_steps"}
    if not isinstance(row, dict) or set(row) != keys or row.get("repo") not in candidate_by_repo:
        raise ValueError("invalid digest project")
    if row["repo"] in seen:
        raise ValueError("duplicate digest project")
    if any(not isinstance(row[k], str) or not row[k].strip() for k in keys - {"try_steps"}):
        raise ValueError("empty digest field")
    if len(row["headline"]) > 24:
        raise ValueError("headline too long")
    if not 80 <= len(row["blurb"]) <= 320:
        raise ValueError("blurb length must be between 80 and 320 chars")
    if len(row["audience"]) > 20:
        raise ValueError("audience too long")
    if any(FORBIDDEN_META_RE.search(row[field_name]) for field_name in ("headline", "blurb", "audience")):
        raise ValueError("forbidden digest metadata in prose")
    if any(BANNED_STYLE_RE.search(row[field_name]) for field_name in ("headline", "blurb", "audience")):
        raise ValueError("banned stock phrase in prose")
    steps = row["try_steps"]
    if not isinstance(steps, list) or not 0 <= len(steps) <= 1 or any(
        not isinstance(step, str) or not step.strip() for step in steps
    ):
        raise ValueError("invalid digest steps")
    if any("<" in row[k] or ">" in row[k] or "\n" in row[k] for k in keys - {"try_steps"}):
        raise ValueError("unsafe digest text")
    for field_name in ("headline", "blurb", "audience"):
        prose = row[field_name]
        if any(
            STAR_NUMBER_RE.search(prose[max(0, context.start() - 8):min(len(prose), context.end() + 8)])
            for context in STAR_CONTEXT_RE.finditer(prose)
        ):
            raise ValueError("digest prose must not contain star or gain numbers")
    return row


def validate_digest_response(
    value: object,
    candidates: list[TrendingProject],
    *,
    minimum_projects: int = 1,
    dropped_rows: list[tuple[str, str]] | None = None,
) -> dict:
    if not isinstance(value, dict) or set(value) != {"hook", "projects"} or not isinstance(value["projects"], list):
        raise ValueError("invalid digest envelope")
    hook = _normalize_hook(value["hook"]) if isinstance(value["hook"], str) else value["hook"]
    if not isinstance(hook, str) or not hook.strip():
        raise ValueError("invalid digest hook")
    if len(hook) > 60:
        raise ValueError("hook too long")
    if re.search(r"<[^>]+>|[\r\n]", hook):
        raise ValueError("unsafe digest hook")
    if FORBIDDEN_META_RE.search(hook):
        raise ValueError("forbidden digest metadata in hook")
    if BANNED_STYLE_RE.search(hook):
        raise ValueError("banned stock phrase in hook")
    if any(
        STAR_NUMBER_RE.search(hook[max(0, context.start() - 8):min(len(hook), context.end() + 8)])
        for context in STAR_CONTEXT_RE.finditer(hook)
    ):
        raise ValueError("digest hook must not contain star or gain numbers")
    candidate_by_repo = {p.repo: p for p in candidates}
    result, seen = [], set()
    errors = []
    dropped = []
    for index, row in enumerate(value["projects"], 1):
        try:
            validated = _validate_digest_row(row, candidate_by_repo, seen)
        except ValueError as exc:
            reason = str(exc)
            errors.append(f"项目 {index}: {reason}")
            repo_value = row.get("repo") if isinstance(row, dict) else None
            repo = repo_value if isinstance(repo_value, str) and repo_value in candidate_by_repo else "<unknown>"
            dropped.append((repo, reason))
            continue
        result.append(validated)
        seen.add(validated["repo"])
    if dropped_rows is not None:
        dropped_rows.extend(dropped)
    if len(result) > MAX_PROJECTS:
        raise ValueError(f"digest validation: 项目数量超过 {MAX_PROJECTS}")
    if len(result) < minimum_projects:
        detail = "；".join(errors) or f"有效项目只有 {len(result)} 个"
        raise ValueError(f"digest validation: {detail}")
    for repo, reason in dropped:
        log.warning("github_digest_row_dropped repo=%s reason=%s", repo, reason)
    return {"hook": hook.strip(), "projects": result}


def generate_copy(projects: list[TrendingProject], *, dry_run: bool = False) -> dict:
    sender, key = request_batch_haiku, "claude-cli"
    if settings().translation_backend == "openai":
        sender, key = translation.request_batch_openai, translation.credentials()
        if not key:
            raise ValueError("OpenAI credentials are unavailable")
    minimum_projects = min(3, len(projects))
    last_error = ""
    for attempt in range(3):
        batch = [{
            "index": 0,
            "source_text": json.dumps(_candidate_payload(projects), ensure_ascii=False),
            "_github_digest": True,
            "_github_digest_retry_error": last_error,
        }]
        dropped = []
        try:
            if dry_run:
                value = sender(batch, key)
            else:
                value = budgeted_request(batch, key, sender=sender)
            result = validate_digest_response(
                value, projects, minimum_projects=minimum_projects, dropped_rows=dropped,
            )
            if dropped and attempt < 2:
                raise ValueError("digest rows dropped")
            if dropped:
                hook = result["hook"].casefold()
                dropped_repos = {repo for repo, _ in dropped}
                if any(
                    project.repo in dropped_repos
                    and (project.repo.casefold() in hook or project.name.casefold() in hook)
                    for project in projects
                ):
                    shown = {row["repo"]: row for row in result["projects"]}
                    first = next(project for project in projects if project.repo in shown)
                    prefix = f"No.1 {first.name[:53]}："
                    result["hook"] = prefix + shown[first.repo]["headline"][:60 - len(prefix)]
            return result
        except BudgetExceeded:
            raise
        except (ValueError, KeyError, TypeError) as exc:
            last_error = str(exc)
            if dropped:
                last_error += "; " + "; ".join(f"{repo}: {reason}" for repo, reason in dropped)
            if attempt == 2:
                raise ValueError(f"digest model response failed validation: {last_error}") from None
    raise ValueError(f"digest model response failed validation: {last_error}")


def _concrete_readme_steps(readme: str, steps: list[str]) -> list[str]:
    """Keep only steps that quote an actionable command or link in the README."""
    if not readme:
        return []
    normalized_readme = " ".join(readme.split()).lower()
    readme_urls = {url.rstrip(".,;，。；") for url in re.findall(r"https?://[^)\s<>]+", readme)}
    readme_commands = [" ".join(match.group(1).split()).lower() for match in COMMAND_RE.finditer(readme)]
    def command_prefix(command: str) -> str:
        command = command.removeprefix("bash ")
        command = re.split(r"[,;，。；]|\s+(?:and|then|然后|再|并)\s*", command, maxsplit=1, flags=re.I)[0]
        return " ".join(command.split()[:4])

    readme_command_prefixes = {command_prefix(command) for command in readme_commands}
    result = []
    for step in steps:
        normalized = " ".join(step.split())
        urls = [url.rstrip(".,;，。；") for url in re.findall(r"https?://[^)\s<>]+", normalized)]
        has_readme_url = any(url in readme_urls for url in urls)
        commands = [" ".join(match.group(1).split()).lower() for match in COMMAND_RE.finditer(normalized)]
        has_readme_command = any(
            command_prefix(command) in normalized_readme
            or command_prefix(command) in readme_command_prefixes
            for command in commands
        )
        if has_readme_url or has_readme_command:
            result.append(normalized)
    return result[:1]


def _facts(project: TrendingProject, audience: str) -> str:
    fields = []
    if project.stars is not None:
        fields.append(f"⭐ {project.stars:,}")
    if project.stars_gained_week is not None:
        fields.append(f"本周 +{project.stars_gained_week:,}")
    if project.language:
        fields.append(escape(project.language))
    facts = " · ".join(fields)
    return f"{facts} ｜ 适合：{escape(audience)}" if facts else f"适合：{escape(audience)}"


def render_html(projects: list[TrendingProject], copy: dict, slot_at: datetime) -> str:
    by_repo = {p.repo: p for p in projects}
    rows = copy["projects"] if isinstance(copy, dict) else copy
    hook = _normalize_hook(copy.get("hook", "")) if isinstance(copy, dict) else ""
    order = {project.repo: index for index, project in enumerate(projects)}
    rows = sorted((row for row in rows if row.get("repo") in by_repo), key=lambda row: order[row["repo"]])
    parts = [f"<p>🔥 本期看点：{escape(hook)}</p>"] if hook else []
    for index, row in enumerate(rows, 1):
        project = by_repo[row["repo"]]
        facts = _facts(project, row["audience"])
        concrete_steps = _concrete_readme_steps(project.readme, row["try_steps"])
        try_section = f"<p>🔧 上手：{escape(concrete_steps[0])}</p>" if concrete_steps else ""
        image = ""
        if project.image_url:
            image = (
                f'<p><img src="{escape(project.image_url, quote=True)}" '
                f'alt="{escape(project.name, quote=True)}"></p>'
            )
        parts.append(
            f"<h2>No.{index} <a href=\"{escape(project.url, quote=True)}\">{escape(project.name)}</a> ｜ "
            f"{escape(row['headline'])}</h2>{image}<p>{escape(row['blurb'])}</p>"
            f"<p>{facts}</p>{try_section}"
        )
    return "".join(parts)


def slot_title(slot_at: datetime) -> str:
    return f"GitHub 热门项目 · {slot_at.astimezone(BEIJING):%m月%d日}"


def setup_feed(db: Session, owner_name: str = "owner") -> tuple[Subscription, Group, Feed]:
    feed_url = trusted_feed_url()
    owner = db.scalar(select(User).where(User.name == owner_name))
    if owner is None:
        owner = User(name=owner_name)
        db.add(owner)
        db.flush()
    group = db.scalar(select(Group).where(Group.owner_id == owner.id, Group.parent_id.is_(None), Group.name == GROUP_NAME))
    if group is None:
        group = Group(owner_id=owner.id, name=GROUP_NAME)
        db.add(group)
        db.flush()
    feed = db.scalar(select(Feed).where(Feed.feed_url == feed_url))
    if feed is None:
        feed = db.scalar(select(Feed).where(Feed.feed_url == LEGACY_FEED_URL))
        if feed is not None:
            # Migrate an existing pre-release digest row in place so its articles and
            # subscription keep the same identity when the trusted alias is adopted.
            feed.feed_url = feed_url
        else:
            feed = Feed(
                feed_url=feed_url,
                title=FEED_TITLE,
                collection_mode=DIGEST_COLLECTION_MODE,
                refresh_status="never_fetched",
            )
            db.add(feed)
            db.flush()
    feed.title = FEED_TITLE
    feed.collection_mode = DIGEST_COLLECTION_MODE
    sub = db.scalar(select(Subscription).where(Subscription.owner_id == owner.id, Subscription.feed_id == feed.id))
    if sub is None:
        from myrss.service import next_refresh
        sub = Subscription(owner_id=owner.id, feed_id=feed.id, group_id=group.id, display_title=FEED_TITLE, next_refresh_at=next_refresh())
        db.add(sub)
        db.flush()
    elif sub.group_id != group.id or sub.display_title != FEED_TITLE:
        sub.group_id, sub.display_title = group.id, FEED_TITLE
    return sub, group, feed


def recent_repo_history(db: Session, slot_at: datetime) -> dict[str, datetime]:
    cutoff = slot_at - timedelta(days=DEDUP_DAYS)
    repo_key = func.lower(GithubDigestRepo.repo_full_name)
    history = db.execute(
        select(repo_key, func.max(GithubDigestRepo.featured_at))
        .where(GithubDigestRepo.featured_at >= cutoff)
        .group_by(repo_key)
    )
    return {repo: featured_at for repo, featured_at in history}


def create_article(db: Session, slot_at: datetime, projects: list[TrendingProject], copy: dict, feed_id: str) -> Article:
    body = render_html(projects, copy, slot_at)
    hook = _normalize_hook(copy["hook"]) if isinstance(copy, dict) else ""
    article = Article(
        feed_id=feed_id,
        canonical_url=f"https://github.com/trending?since=weekly&slot={slot_at.isoformat()}",
        dedupe_key="github-digest:" + slot_at.isoformat(),
        title=slot_title(slot_at), title_zh=slot_title(slot_at), summary=hook,
        summary_zh=hook, content_html=body, content_html_zh=body,
        content_text=html.fragment_fromstring(body, create_parent="div").text_content(),
        content_source="feed", content_extent="full", platform="github", content_type="github-digest",
        stage="discovered", published_at=slot_at,
    )
    db.add(article)
    db.flush()
    db.add(ArticleFeed(id=uid(), article_id=article.id, feed_id=feed_id))
    for project in projects:
        db.add(GithubDigestRepo(repo_full_name=project.repo, featured_at=slot_at, article_id=article.id))
    return article


def run_dry_run(*, output: str | None = None) -> dict:
    slot_at = now()
    candidates = [enrich_project(p) for p in fetch_candidates(allow_fallback=True)]
    selected = select_candidates(candidates, {}, slot_at)
    copy = generate_copy(selected, dry_run=True)
    rendered = render_html(selected, copy, slot_at)
    shown = [row["repo"] for row in copy["projects"]]
    if output:
        with open(output, "w", encoding="utf-8") as handle:
            handle.write(rendered)
    return {"slot": slot_at.isoformat(), "repos": shown, "html": rendered}


def run_slot(slot_at: datetime) -> str | None:
    """Build one slot and return its article ID; duplicate slots are harmless."""
    with Session(engine()) as db:
        db.execute(text("SELECT pg_advisory_xact_lock(726202615)"))
        slot = db.scalar(select(GithubDigestSlot).where(GithubDigestSlot.slot_at == slot_at).with_for_update())
        if slot and slot.status == "succeeded" and slot.article_id:
            return slot.article_id
        if slot and slot.status == "failed_permanent":
            return slot.article_id
        if slot and slot.status == "failed_retryable" and slot.next_attempt_at and slot.next_attempt_at > now():
            return slot.article_id
        if slot and slot.status == "running" and slot.updated_at > now() - timedelta(minutes=30):
            return slot.article_id
        if slot is None:
            slot = GithubDigestSlot(slot_at=slot_at, status="running", updated_at=now())
            db.add(slot)
            db.flush()
        else:
            slot.status, slot.updated_at = "running", now()
        db.commit()
    try:
        with Session(engine()) as db:
            sub, _, feed = setup_feed(db)
            candidates = [enrich_project(p) for p in fetch_candidates()]
            selected = select_candidates(candidates, recent_repo_history(db, slot_at), slot_at)
            if not selected:
                raise ValueError("no eligible GitHub projects")
            copy = generate_copy(selected)
            # A model may omit candidates down to min(3, len(selected));
            # persist only repositories actually shown.
            shown_repos = {row["repo"] for row in copy["projects"]}
            shown = [project for project in selected if project.repo in shown_repos]
            article = create_article(db, slot_at, shown, copy, feed.id)
            slot = db.scalar(select(GithubDigestSlot).where(GithubDigestSlot.slot_at == slot_at).with_for_update())
            slot.article_id, slot.status, slot.error, slot.updated_at = article.id, "succeeded", None, now()
            db.commit()
            return article.id
    except BudgetExceeded:
        error = {"code": "budget_exhausted", "message": "翻译日预算已用尽"}
    except Exception as exc:
        error = {"code": "github_digest_failed", "message": str(exc)[:500]}
    with Session(engine()) as db:
        slot = db.scalar(select(GithubDigestSlot).where(GithubDigestSlot.slot_at == slot_at).with_for_update())
        slot.attempts += 1
        slot.status = "failed_permanent" if slot.attempts >= 4 else "failed_retryable"
        slot.next_attempt_at = None if slot.status == "failed_permanent" else now() + timedelta(hours=6)
        slot.error, slot.updated_at = error, now()
        db.commit()
    raise RuntimeError(error["message"])


def schedule_due() -> str | None:
    from myrss.schedule import latest_github_digest_slot
    slot = latest_github_digest_slot(now())
    if slot is None:
        return None
    with Session(engine()) as db:
        row = db.scalar(select(GithubDigestSlot).where(GithubDigestSlot.slot_at == slot))
        if row and row.status == "succeeded":
            return row.article_id
        if row and row.status == "failed_permanent":
            return row.article_id
        if row and row.status == "failed_retryable" and row.next_attempt_at and row.next_attempt_at > now():
            return row.article_id
    try:
        return run_slot(slot)
    except RuntimeError:
        return None
