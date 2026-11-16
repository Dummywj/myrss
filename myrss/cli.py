import argparse
import json
import logging
import secrets
from datetime import datetime

from sqlalchemy import select, text
from sqlalchemy.orm import Session

from myrss.auth import digest
from myrss.db import engine
from myrss.models import ApiToken, Feed, FeedTask, User, now
from myrss.service import normalize_url


def set_feed_mode(db, identifier, mode, target_url=None):
    """Atomically fence in-flight HTTP results before changing a shared feed."""
    from urllib.parse import urlsplit

    from myrss.collector import FetchError, public_addresses
    from myrss.errors import Problem

    if mode == "browser":
        if not target_url:
            raise ValueError("browser mode requires --target-url")
        try:
            target_url = normalize_url(target_url)
            target = urlsplit(target_url)
            from myrss.browser_security import BrowserExecutionError, NavigationPolicy
            from myrss.config import settings

            try:
                NavigationPolicy(target_url, settings().browser_target_hosts)
            except BrowserExecutionError:
                raise ValueError("browser target must be public and inside the administrator host allowlist") from None
            public_addresses(
                target.hostname, target.port or (443 if target.scheme == "https" else 80), 10
            )
        except (Problem, FetchError) as exc:
            raise ValueError("target URL must resolve to a public HTTP(S) address") from exc
    elif target_url is not None:
        raise ValueError("--target-url is only valid for browser mode")
    db.execute(text("SELECT pg_advisory_xact_lock(726202611)"))
    if "://" in identifier:
        try:
            identifier = normalize_url(identifier)
        except Problem as exc:
            raise ValueError("invalid feed URL") from exc
        feed = db.scalar(select(Feed).where(Feed.feed_url == identifier).with_for_update())
    else:
        feed = db.scalar(select(Feed).where(Feed.id == identifier).with_for_update())
    if feed is None:
        raise ValueError("feed not found")
    if feed.collection_mode == mode and feed.browser_target_url == target_url:
        return feed, False
    active = db.scalars(
        select(FeedTask)
        .where(FeedTask.feed_id == feed.id, FeedTask.status.in_(["queued", "running"]))
        .with_for_update()
    )
    for task in active:
        task.status = "failed"
        task.generation += 1
        task.lease_until = None
        task.error = {"code": "mode_changed", "message": "采集模式已由管理员切换"}
    feed.collection_mode = mode
    feed.browser_target_url = target_url
    feed.etag = feed.last_modified = feed.cooldown_until = None
    feed.refresh_status, feed.last_error = "never_fetched", None
    return feed, True


def main():
    parser = argparse.ArgumentParser(prog="myrss")
    commands = parser.add_subparsers(dest="command", required=True)
    create = commands.add_parser("token-create")
    create.add_argument("--user", default="owner")
    create.add_argument("--name", default="client")
    create.add_argument("--admin", action="store_true", help="Allow administrative manual collection")
    commands.add_parser("token-list")
    revoke = commands.add_parser("token-revoke")
    revoke.add_argument("id")
    commands.add_parser("worker")
    commands.add_parser("browser-worker", help="Opt-in host worker using Codex gpt-6.1-sol and existing Chrome")
    commands.add_parser("status")
    commands.add_parser("cleanup")
    dedupe = commands.add_parser("article-dedupe", help="Admin: preview or merge global URL duplicates")
    dedupe.add_argument("--apply", action="store_true", help="Commit the merge; preview is the default")
    dedupe.add_argument("--limit", type=int, default=0)
    article_import = commands.add_parser(
        "article-import", help="Admin: idempotently add one reviewed article to a subscription"
    )
    article_import.add_argument("--subscription-id", required=True)
    article_import.add_argument("--url", required=True)
    article_import.add_argument("--title", required=True)
    article_import.add_argument("--body-file", required=True)
    article_import.add_argument("--summary", default="")
    article_import.add_argument("--published-at")
    commands.add_parser("pipeline-report", help="Admin: article counts by group and stage")
    commands.add_parser("pipeline-run", help="Admin: advance every due article, then exit")
    fulltext = commands.add_parser("fulltext-backfill", help="Explicitly extract existing summary-only articles")
    fulltext.add_argument("--feed-id")
    fulltext.add_argument("--limit", type=int, default=100)
    translation = commands.add_parser("translation-backfill", help="Admin: translate existing English articles")
    translation.add_argument("--feed-id")
    translation.add_argument("--limit", type=int, default=0, help="0: all English articles, daily budget applies")
    titles = commands.add_parser("title-backfill", help="Admin: fill missing English title translations")
    titles.add_argument("--limit", type=int, default=0, help="0: all missing titles, daily budget applies")
    summaries = commands.add_parser("summary-backfill", help="Admin: fill missing Chinese summaries")
    summaries.add_argument("--limit", type=int, default=0, help="0: all missing summaries")
    typography = commands.add_parser(
        "zh-typography-backfill", help="Admin: normalize existing Chinese typography without model calls"
    )
    typography.add_argument("--dry-run", action="store_true")
    related = commands.add_parser(
        "related-links-cleanup", help="Admin: remove standalone related links from explicit articles"
    )
    related.add_argument("--article-id", action="append", required=True)
    related_mode = related.add_mutually_exclusive_group()
    related_mode.add_argument("--dry-run", action="store_true")
    related_mode.add_argument("--apply", action="store_true")
    related.add_argument("--backup-path")
    retranslate = commands.add_parser("translation-redo", help="Admin: discard and redo translation of given articles")
    retranslate.add_argument("articles", nargs="+")
    retranslate.add_argument("--backup-dir", required=True)
    mode_command = commands.add_parser("feed-mode")
    mode_command.add_argument("feed")
    mode_command.add_argument("--mode", choices=("rss", "browser"), required=True)
    mode_command.add_argument("--target-url")
    browser = commands.add_parser("browser-run", help="Local browser prototype; never writes the database")
    browser.add_argument("--target-url", required=True)
    execution = browser.add_mutually_exclusive_group()
    execution.add_argument("--live", action="store_true")
    execution.add_argument("--dry-run", action="store_true")
    ai_summary = commands.add_parser("ai-summary", help="Generate Haiku summaries for chosen articles")
    ai_summary.add_argument("--article", action="append", required=True)
    ai_summary.add_argument("--force", action="store_true")
    github_digest_parser = commands.add_parser("github-digest", help="Create the scheduled GitHub trending digest")
    github_digest_parser.add_argument("--dry-run", action="store_true", help="Fetch and render without database writes")
    github_digest_parser.add_argument("--output", help="Write rendered HTML to this path")
    setup = commands.add_parser("github-digest-setup", help="Create the GitHub 热门 feed and group idempotently")
    setup.add_argument("--user", default="owner")
    args = parser.parse_args()
    if args.command == "article-dedupe":
        from myrss.article_dedupe import dedupe

        if args.limit < 0:
            parser.error("--limit must be nonnegative")
        print(json.dumps(dedupe(dry_run=not args.apply, limit=args.limit), ensure_ascii=False))
        return
    if args.command == "article-import":
        from myrss.article_dedupe import add_article

        try:
            published_at = datetime.fromisoformat(args.published_at) if args.published_at else None
            with open(args.body_file, encoding="utf-8") as body:
                result = add_article(
                    subscription_id=args.subscription_id,
                    url=args.url,
                    title=args.title,
                    body_html=body.read(),
                    summary=args.summary,
                    published_at=published_at,
                )
        except (OSError, ValueError) as exc:
            parser.error(str(exc))
        print(json.dumps(result, ensure_ascii=False))
        return
    if args.command == "ai-summary":
        from myrss.ai_summary import ensure_ai_summary

        results = {ident: ensure_ai_summary(ident, force=args.force) for ident in args.article}
        print(json.dumps(results))
        if any(state != "done" for state in results.values()):
            raise SystemExit(1)
        return
    if args.command == "github-digest":
        from myrss.github_digest import run_dry_run, run_slot
        from myrss.schedule import latest_github_digest_slot

        if args.dry_run:
            result = run_dry_run(output=args.output)
            print(json.dumps({"slot": result["slot"], "repos": result["repos"], "output": args.output}, ensure_ascii=False))
            if not args.output:
                print(result["html"])
            return
        slot = latest_github_digest_slot(now())
        if slot is None:
            parser.error("当前没有可运行的 GitHub 热门时段")
        print(json.dumps({"slot": slot.isoformat(), "article_id": run_slot(slot)}, ensure_ascii=False))
        return
    if args.command == "github-digest-setup":
        from myrss.github_digest import setup_feed

        with Session(engine()) as db:
            sub, group, feed = setup_feed(db, args.user)
            db.commit()
            print(json.dumps({"subscription_id": sub.id, "group_id": group.id, "feed_id": feed.id}, ensure_ascii=False))
        return
    if args.command in {"pipeline-report", "pipeline-run"}:
        from myrss import pipeline

        logging.basicConfig(level=logging.INFO)
        if args.command == "pipeline-run":
            pipeline.drain()
        print(json.dumps(pipeline.report(), ensure_ascii=False, default=str))
        return
    if args.command == "translation-backfill":
        from myrss.translation import backfill

        if args.limit < 0:
            parser.error("--limit must be nonnegative")
        print(json.dumps(backfill(feed_id=args.feed_id, limit=args.limit)))
        return
    if args.command == "title-backfill":
        from myrss.translation import title_backfill

        if args.limit < 0:
            parser.error("--limit must be nonnegative")
        print(json.dumps(title_backfill(limit=args.limit)))
        return
    if args.command == "summary-backfill":
        from myrss.translation import summary_backfill

        if args.limit < 0:
            parser.error("--limit must be nonnegative")
        print(json.dumps(summary_backfill(limit=args.limit)))
        return
    if args.command == "zh-typography-backfill":
        from myrss.zh_typography_backfill import backfill

        print(json.dumps(backfill(dry_run=args.dry_run)))
        return
    if args.command == "related-links-cleanup":
        from myrss.related_links_backfill import backfill

        try:
            result = backfill(args.article_id, dry_run=not args.apply, backup_path=args.backup_path)
        except (OSError, ValueError) as exc:
            parser.error(str(exc))
        print(json.dumps(result, ensure_ascii=False))
        return
    if args.command == "translation-redo":
        from myrss.translation import redo

        print(json.dumps(redo(args.articles, args.backup_dir)))
        return
    if args.command == "fulltext-backfill":
        from myrss.fulltext_backfill import backfill

        if not 1 <= args.limit <= 10000:
            parser.error("--limit must be between 1 and 10000")
        print(json.dumps(backfill(feed_id=args.feed_id, limit=args.limit)))
        return
    if args.command == "browser-run":
        from myrss.browser_runner import make_task, run_browser
        from myrss.browser_security import BrowserExecutionError, NavigationPolicy
        from myrss.config import settings

        try:
            NavigationPolicy(args.target_url, settings().browser_target_hosts)
            task = make_task(args.target_url)
        except (BrowserExecutionError, ValueError):
            parser.error("browser target must be a permitted public HTTP(S) URL")
        if not args.live:
            print(json.dumps({
                "dry_run": True, "live_required": True,
                "task": task.model_dump(mode="json"),
                "network_enforcement": "top_level_pre_post_only",
                "live_backend": "requires_verified_single_opencli_blank_tab",
            }, ensure_ascii=False))
            return
        report = run_browser(task, hosts=settings().browser_target_hosts)
        print(json.dumps(report.summary(), ensure_ascii=False))
        if report.execution_error:
            raise SystemExit(1)
        return
    if args.command in {"status", "cleanup"}:
        from myrss.maintenance import cleanup, status

        if args.command == "cleanup":
            cleanup()
        else:
            print(json.dumps(status(), ensure_ascii=False))
        return
    if args.command == "worker":
        logging.basicConfig(level=logging.INFO)
        from myrss.worker import run

        run()
        return
    if args.command == "browser-worker":
        from myrss.browser_worker import run
        from myrss.config import settings

        if not settings().browser_worker_enabled:
            parser.error("Set MYRSS_BROWSER_WORKER_ENABLED=true to enable the host browser worker")
        logging.basicConfig(level=logging.INFO)
        run()
        return
    with Session(engine()) as db:
        if args.command == "feed-mode":
            try:
                feed, changed = set_feed_mode(db, args.feed, args.mode, args.target_url)
            except ValueError as exc:
                parser.error(str(exc))
            db.commit()
            print(
                f"Feed {feed.id}: {feed.collection_mode} ({'updated' if changed else 'unchanged'})"
            )
        elif args.command == "token-create":
            user = db.scalar(select(User).where(User.name == args.user))
            if not user:
                user = User(name=args.user)
                db.add(user)
                db.flush()
            value = secrets.token_urlsafe(32)
            token = ApiToken(owner_id=user.id, name=args.name, digest=digest(value), is_admin=args.admin)
            db.add(token)
            db.commit()
            print(f"Token ID: {token.id}\nToken (shown once): {value}")
        elif args.command == "token-list":
            for token in db.scalars(select(ApiToken).order_by(ApiToken.created_at)):
                print(token.id, token.name, "revoked" if token.revoked_at else "active")
        else:
            token = db.get(ApiToken, args.id)
            if not token:
                parser.error("token not found")
            token.revoked_at = now()
            db.commit()
