# Server closeout, 2026-11-06 (review before deployment)

Development branch `feature/server-rsshub-browser-worker`, starting/production commit `518905face5241a04ceee80e97c3fd520f25f170`; clean development tree at start. No production data, credentials or deployment files were changed during this work.

## Six article diagnostics

Each URL received exactly one public HTTP fetch using the production transport/proxy and one without the proxy. All twelve requests returned HTTP 403. This isolates a source access denial on both available network paths; the precise upstream bot/WAF policy is unknown. No bypass, alternate paid content, summary substitution, publication, or stage reset was attempted. All six remain blocked awaiting legitimate source access; existing bounded scheduler retries and complete body/image/translation gates remain unchanged.

| URL | Prior reason | Proxy retry / direct retry | Result |
| --- | --- | --- | --- |
| https://openai.com/index/cultfit-builds-with-codex | http_error 403 | 403 / 403 | blocked, retained |
| https://openai.com/index/australian-universities-ai-native-graduates | http_error 403 | 403 / 403 | blocked, retained |
| https://openai.com/index/daybreak-red-aws-govcloud | http_error 403 | 403 / 403 | blocked, retained |
| https://openai.com/index/openai-to-acquire-pierre | http_error 403 | 403 / 403 | blocked, retained |
| https://openai.com/index/introducing-gpt-6-cyber | http_error 403 | 403 / 403 | blocked, retained |
| https://openai.com/index/setting-new-standard-responsible-ai-infrastructure | http_error 403 | 403 / 403 | blocked, retained |

Read-only post-diagnostic counts remain 13 subscriptions, 61 published, 3 permanent and 6 retryable.

## Pricing

Live production inspection (only nonsecret selected fields): model `deepseek-flash`, input/output 1.32/3.96, USD 20 daily fuse. Official [pricing](https://api-docs.deepseek.com/quick_start/pricing/) retrieved over HTTPS on 2026-11-06 confirms Flash peak cache hit/miss/output USD 0.006/0.30/1.20 per million tokens; off-peak 0.003/0.15/0.60. [Official cache counters](https://api-docs.deepseek.com/guides/kv_cache/) are used when valid. New defaults and Compose overrides match Flash peak; unknown/malformed cache data uses uncached input, unknown total usage retains reservation. Accounting intentionally overestimates off-peak charges (including Chinese holidays), rather than claiming invoice precision. Historical reservations remain untouched; daily limit remains 20.

## Concrete release and rollback plan (not executed)

1. Coordinator reviews the pushed task commit and this report. Production stays pinned at 518905f until review. No database migrations in this change.
2. In `/home/yuweijie/projects/myrss-deploy` record actual HEAD/status, current API/worker image IDs and host browser service state. Existing production `compose.yaml` is modified and `compose.yaml.before-dailygotcha` is untracked: preserve both privately, do not reset/clean. Preserve existing port/other local changes when applying the task Compose diff.
3. With `umask 077`, create private directory `data/backups/closeout-20261106-<UTC timestamp>/`; copy `.env` and both existing Compose files there without printing contents, record modes/checksums privately. Run `scripts/backup.sh` from production and record returned dump path/checksum; verify dump using `pg_restore --list` with output redirected privately. Never commit these artifacts. Tag exact existing image IDs `myrss-api:rollback-closeout-518905f` and `myrss-worker:rollback-closeout-518905f` before building.
4. Save the local Compose diff privately, then fast-forward detached production to the reviewed task SHA with local changes preserved (stop if a conflict; no forced checkout). Set only the three private rate keys to 0.30/0.006/1.20, retaining deepseek-flash and daily USD 20. Validate Compose without printing the rendered environment. Build `docker compose build api worker migrate`; no migration command is required for unchanged schema. Run `docker compose up -d --no-deps api worker` from production only; retain project myrss, existing DB/images volumes, RSSHub and host browser process.
5. Verify API health at the existing bound port, authentication, worker heartbeat, selected model/rates/fuse, stage counts and complete publication gates; exercise a normal scheduled collection and legitimate browser refresh without overlapping host workers. Six denied articles are not a release success criterion and must remain unpublished unless recovered through the normal gates.
6. Rollback: stop changed API/worker, return detached HEAD to recorded 518905f while preserving local Compose files, restore private pre-release `.env` and Compose copies, retag saved rollback images to `myrss-api:latest`/`myrss-worker:latest`, then `docker compose up -d --no-build --no-deps api worker`. Verify health/auth/heartbeat/counts. No database restore or volume deletion; ledger/schema are compatible. Do not touch browser service if unchanged.

## Validation

Full dedicated-test-database suite: 469 passed in 123.17s; the only warning is existing Starlette/httpx deprecation. Focused translation/pipeline/fulltext suite: 120 passed. `ruff check myrss tests migrations`, `git diff --check` and `alembic check` against `myrss_test` all passed (no upgrade operations). Cache tests cover valid hit/miss splits, omitted miss counters and malformed/inconsistent counters; existing budget and publication-gate regression tests remain green.
