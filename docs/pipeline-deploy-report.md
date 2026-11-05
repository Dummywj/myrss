# Complete-before-publish pipeline: deploy, backfill and acceptance report (2026-11-05)

## Release
- Prod and the host browser worker run `2ff44d0` on `feature/server-rsshub-browser-worker` (was `b59c98c`; first pipeline commit `bee36c3`). Later commits are docs only.
- Migration `aa9b01c24f71` -> `b7d41c9e5a02`. Backup: `myrss-deploy/data/backups/pipeline-b59c98c-before-bee36c3-20261105-1845.dump` (verified). Row counts before and after: 64 articles, 13 feeds, 13 subscriptions, 4 groups, 14 states.
- Rollback: `alembic downgrade aa9b01c24f71`, then check out `b59c98c`, rebuild, repoint the host worker release. The local port line (8001) and `compose.yaml.before-dailygotcha` were preserved. Prod `.env` `MYRSS_TRANSLATION_DAILY_USD` changed 1 -> 20.

## Counts per group (64 articles)
| Group | published | in progress | failed_permanent |
| --- | --- | --- | --- |
| 清水河畔 | 7 | 0 | 0 |
| 芯片架构 | 27 | 0 | 3 (fabricatedknowledge paywall stubs: only a "continue reading" prompt, no body) |
| 个人博客 | 15 | 0 | 0 |
| AI 官方 | 10 | 2 (page HTTP 403, retry schedule running) | 0 |
| Total | 59 | 2 | 3 |

The two 403 articles become failed_permanent if they still fail 72 hours after their first failure.

## Acceptance (real authenticated API, temporary token created and deleted afterwards)
- 59 listed = 59 published; the list has no duplicates; all 5 unpublished articles return 404 on detail and on the state endpoint. Unread total 45 = 59 published minus 14 already read.
- 52 English articles: all have non-null `content_html_zh` and translation status `done`.
- 0 external or http `img` src in `content_html` and `content_html_zh`; every cover is a local path.
- 379 distinct local images fetched: all 200 with image/* (296 png, 48 jpeg, 31 webp, 2 svg, 1 gif, 1 heic). The image endpoint returns 401 without a token.
- Body length: 2 posts under 200 characters (172 and 126), both genuinely short 清水河畔 forum posts.
- Comparison with the original pages: 60 published articles audited, 43 compared; 3 were short (the paywall stubs, now failed_permanent). 17 could not be compared: 7 forum posts (login), 5 pages returning HTTP errors and 5 where robots.txt could not be fetched. The latter 10 are feed-sourced with long bodies (2.7k to 62k characters), unverified against the live page.
- The xania.org (Matt Godbolt) articles: all 5 published, translated, with local images. The 2 SVG diagrams that were wrongly dropped as invalid are restored.

## Images and spend
- 383 stored, 0 removed. The first backfill pass wrongly removed 334 (a srcset comma bug) and later 6 more (SVG, HEIC and images over the old 10 MB fetch cap); all were fixed, the affected articles restored from the backup, and none of it reached clients.
- Translation: USD 6.55 reserved today (an upper bound), USD 1.83 yesterday. Fuse USD 20/day, concurrency 6, 429/503 backoff.

## Fixes made during the backfill
srcset commas in CDN URLs; langdetect race; stale budget flag; translation validation (identifiers, URLs, numbers, labels, extra row keys, stray text outside slots); rejected batches are split so one bad block cannot fail an article; paywall stubs are not complete bodies; longer extraction preferred when the first looks truncated; SVG (sandboxed), HEIC and 20 MiB images; local images get their own rate-limit bucket.

## Known limitations
- `title_zh` is still not populated, so list titles stay in the source language.
- From `assets_ready` on, collection no longer overwrites a stored body.
- Before my paywall handling ran, the three paywall rows were set to failed_permanent (code `paywalled_stub`, no attempts or first_failed_at recorded) by something other than this pipeline, so they skipped the 72-hour retry window. I left them as they are.
