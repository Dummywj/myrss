# Complete-before-publish pipeline: deploy and backfill report (2026-11-05)

## Release
- Code: `feature/server-rsshub-browser-worker`. Prod and the host browser worker run `3a1e989`; the first pipeline commit was `bee36c3`. This report lands in a docs-only commit after `3a1e989`.
- Previous prod SHA: `b59c98c`. Migration `aa9b01c24f71` -> `b7d41c9e5a02` (article stages, `article_images`).
- Backup before deploy: `myrss-deploy/data/backups/pipeline-b59c98c-before-bee36c3-*.dump` (pg_dump -Fc, archive listing verified). Counts before and after: 64 articles, 13 feeds, 13 subscriptions, 4 groups, 14 article states, 1 user, 3 tokens. Nothing was deleted.
- Rollback: `alembic downgrade aa9b01c24f71` first, then check out `b59c98c`, rebuild, repoint the host worker release. The local compose port line (127.0.0.1:8001:8000) and `compose.yaml.before-dailygotcha` were preserved.
- Verified after each deploy: `/health/ready` 200, `/api/v1/me` 401 without a token, image volume writable by the app user, host browser worker active on the same SHA.
- `.env` change: `MYRSS_TRANSLATION_DAILY_USD` 1 -> 20 (the old value overrode the new default).

## Result per group (64 articles)
| Group | published | in progress | failed_permanent |
| --- | --- | --- | --- |
| 清水河畔 | 7 | 0 | 0 |
| 芯片架构 | 29 | 1 (translation retry) | 0 |
| 个人博客 | 14 | 1 (translation retry) | 0 |
| AI 官方 | 10 | 2 (page HTTP 403, retry schedule running) | 0 |
| Total | 60 | 4 | 0 |

The two 403 articles will become `failed_permanent` and stay hidden if they still fail 72 hours after their first failure.

## Images
- 377 stored in the content-addressed volume; 6 removed after permanent failure (404/410 or invalid image).
- Incident: the first run removed 334 images as 404. Cause: the srcset parser split Substack CDN URLs at their commas. Fixed in `9f6fabe`; the 30 affected articles were restored from the backup and reprocessed. Nothing from that run reached clients.

## Translation
- Today's reserved spend is USD 5.57, an upper bound, of which USD 0.96 was before the backfill. The fuse is USD 20/day. Concurrency 6, with 429/503 backoff honoring Retry-After.
- Fixes found during backfill: a langdetect race that skipped translation, a stale `budget_exhausted` flag, and over-strict validation of identifiers, URLs, numbers and title-like labels.

## Known limitations
- Two English articles (Arm & SoftBank Part 2, D2D China 省一芯) fail translation intermittently with "invalid block" from the provider response. Cause not found. They follow the 0.25h/1h/3h/6h/12h/24h retry schedule and stay hidden meanwhile.
- `title_zh` is still not populated by the existing translation code, so list titles remain in the source language.
- From `assets_ready` on, collection no longer overwrites a stored body, so later edits at the source are not picked up.
