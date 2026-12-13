import argparse
import json
import logging
import secrets
import sys
from datetime import datetime
from pathlib import Path

from sqlalchemy import select
from sqlalchemy.orm import Session

from myrss.auth import digest
from myrss.db import engine
from myrss.models import ApiToken, User, now
from myrss.translation_replay import add_parser as add_replay_parser
from myrss.translation_replay import dispatch as replay_dispatch


def run_column(args):
    from myrss.columns import list_columns, publish_lesson, setup_column

    with Session(engine()) as db:
        if args.column_command == "list":
            return list_columns(db, args.owner)
        if args.column_command == "setup":
            sub, group, feed = setup_column(db, args.slug, args.owner)
            result = {
                "group_id": group.id, "feed_id": feed.id, "subscription_id": sub.id,
                "slug": args.slug, "title": feed.title,
            }
        else:
            published_at = datetime.fromisoformat(args.published_at) if args.published_at else None
            source_file = args.html_file if args.markdown_file is None else args.markdown_file
            asset_dir = args.assets_dir
            if source_file == "-":
                source = sys.stdin.read()
            else:
                path = Path(source_file)
                source = path.read_text(encoding="utf-8")
                asset_dir = asset_dir or path.resolve().parent
            markdown, body_html = (None, source) if args.markdown_file is None else (source, None)
            result = publish_lesson(
                db, args.slug, args.lesson, markdown=markdown, body_html=body_html,
                title=args.title, summary=args.summary, published_at=published_at,
                url=args.url, replace=args.replace, owner_name=args.owner, asset_dir=asset_dir,
            )
        db.commit()
        return result


def format_check_report(report):
    lines = [f"{report['id']}  {report['title']}",
             f"status={report['status']}  blocks={report['blocks']}  translated={report['translated']}  "
             f"blocking={report['blocking_count']}  warnings={report['warning_count']}  "
             f"plain_text={len(report['plain_text_blocks'])}"]
    if report["untranslated"]:
        lines.append(f"untranslated blocks: {report['untranslated']}")
    if report["plain_text_blocks"]:
        lines.append(f"plain-text blocks: {report['plain_text_blocks']}")
    for block, issues in report["issues"].items():
        for issue in issues:
            lines.append(f"  block {block}  [{issue['level']}] {issue['check']}: {issue['detail']}")
    return "\n".join(lines)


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
    anthropic_import = commands.add_parser(
        "anthropic-initial-import", help="Admin: preview or import the exact Anthropic source manifest"
    )
    anthropic_import.add_argument("--owner-id", required=True)
    anthropic_import.add_argument("--apply", action="store_true")
    commands.add_parser("prewarm-covers", help="Generate missing thumbnails for stored article covers")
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
    check = commands.add_parser("translation-check", help="Admin: run translation checks over a stored article")
    check.add_argument("--article", required=True)
    check.add_argument("--json", action="store_true")
    review = commands.add_parser(
        "translation-review", help="Admin: list articles needing translation review (read-only)")
    review.add_argument("--limit", type=int, default=50)
    review.add_argument("--warn-threshold", type=int, default=10,
                        help="Also list translated articles with more warnings than this")
    review.add_argument("--json", action="store_true")
    replay = add_replay_parser(commands)
    retranslate = commands.add_parser("translation-redo", help="Admin: discard and redo translation of given articles")
    retranslate.add_argument("articles", nargs="+")
    retranslate.add_argument("--backup-dir", required=True)
    ai_summary = commands.add_parser("ai-summary", help="Generate Haiku summaries for chosen articles")
    ai_summary.add_argument("--article", action="append", required=True)
    ai_summary.add_argument("--force", action="store_true")
    github_digest_parser = commands.add_parser("github-digest", help="Create the scheduled GitHub trending digest")
    github_digest_parser.add_argument("--dry-run", action="store_true", help="Fetch and render without database writes")
    github_digest_parser.add_argument("--output", help="Write rendered HTML to this path")
    setup = commands.add_parser("github-digest-setup", help="Create the GitHub 热门 feed and group idempotently")
    setup.add_argument("--user", default="owner")
    column = commands.add_parser("column", help="Manage manually published teaching columns")
    subcommands = column.add_subparsers(dest="column_command", required=True)
    column_list = subcommands.add_parser("list", help="Show the catalog and publication progress")
    column_setup = subcommands.add_parser("setup", help="Create a column subscription")
    publish = subcommands.add_parser("publish", help="Publish one lesson")
    for command in (column_list, column_setup, publish):
        command.add_argument("--owner", default="owner")
    column_setup.add_argument("slug")
    publish.add_argument("slug")
    publish.add_argument("--lesson", type=int, required=True)
    source = publish.add_mutually_exclusive_group(required=True)
    source.add_argument("--file", "--markdown-file", dest="markdown_file",
                        help="Path to Markdown, or - to read stdin")
    source.add_argument("--html-file", type=Path)
    publish.add_argument("--assets-dir", type=Path, help="Directory for local lesson images")
    publish.add_argument("--title")
    publish.add_argument("--summary")
    publish.add_argument("--published-at", help="ISO 8601 timestamp, defaulting to UTC without an offset")
    publish.add_argument("--url")
    publish.add_argument("--replace", action="store_true")
    args = parser.parse_args()
    if args.command == "column":
        try:
            result = run_column(args)
        except (OSError, ValueError) as exc:
            column.error(str(exc))
        print(json.dumps(result, ensure_ascii=False))
        return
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
    if args.command == "anthropic-initial-import":
        from myrss.anthropic_sources import import_sources

        try:
            with Session(engine()) as db:
                result = import_sources(db, args.owner_id, apply=args.apply)
        except ValueError as exc:
            parser.error(str(exc))
        print(json.dumps(result, ensure_ascii=False, default=str))
        return
    if args.command == "prewarm-covers":
        from myrss.cover_thumbnails import prewarm_covers

        with Session(engine()) as db:
            print(json.dumps(prewarm_covers(db)))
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
    if args.command == "translation-check":
        from myrss.translation import check_article

        try:
            report = check_article(args.article)
        except LookupError as exc:
            parser.error(str(exc))
        if args.json:
            print(json.dumps(report, ensure_ascii=False))
        else:
            print(format_check_report(report))
        return
    if args.command == "translation-review":
        from myrss.translation import review_articles

        if args.limit < 1:
            parser.error("--limit must be positive")
        rows = review_articles(args.limit, args.warn_threshold)
        if args.json:
            print(json.dumps(rows, ensure_ascii=False))
        else:
            for row in rows:
                print(f"{row['id']}  {row['status']:<8}  warnings={row['warnings']:<3} "
                      f"plain={row['plain_text_blocks']:<3} untranslated={row['untranslated']:<3} "
                      f"{row['title']}")
            print(f"{len(rows)} article(s)")
        return
    if args.command == "translation-replay":
        sys.exit(replay_dispatch(args, replay))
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
    with Session(engine()) as db:
        if args.command == "token-create":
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
