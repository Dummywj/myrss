# Codex collector deployment and metadata repair plan

This is a review plan, not production authorization. Dedicated-test five-source repair, two successful real refreshes per source and authenticated HTTP checks are complete; see codex-five-source-acceptance.md/json, including version scope and retained historical failures. Request explicit coordinator approval before executing these production steps. Runtime candidate: `0526ced0a23ebdd8b7355f0ea6e34edfb6063799`; branch `feature/server-rsshub-browser-worker`. The document-bound recapture started at `40c023e`; later candidates add safe error reasons, a completion guard for unresolved new dates, bounded validation history and the strict complete-short-body exception. The short-body rule is separately verified on three real formerly missing introductions. Final author evidence is confined to assigned profile names and actual detail author nodes, including same-slug institutional redirects and explicit Bili coauthors; unknown names cannot claim succeeded.

## Recorded baseline

- Deployment checkout: `/home/yuweijie/projects/myrss-deploy`, clean detached `397eccd0a98624ce3b9a9651c251af1d53b2317c`.
- Host release: `/home/yuweijie/.local/share/myrss-browser/releases/397eccd0a98624ce3b9a9651c251af1d53b2317c`; host service active, old stop grace 210 seconds.
- Existing API image: `sha256:55d825ee0d0f99a6f6e4c10680b4eecc512308783e5d9a710520eb03c7b22244`.
- Existing RSS worker image: `sha256:addefd92ad2717a208b22a8c477390e7e9a00110bff48dcab9698ac33e9db058`.
- Preserve DB container `e70c04676fa4` and RSSHub container `70773efd2ed5`, their volumes, environments, project `myrss` and network configuration.
- Current schema head `b6ac904fb173`. PostgreSQL 18.6, host Python 3.12.3, container Python 3.12.16, Node 24.22.2, OpenCLI 2.0.2, Codex 0.166.0. Chrome/profile/daemon and provider credentials remain in place.

Recheck these values immediately before execution. All production Compose commands run only in the deployment checkout.

## Proposed execution sequence

1. Stop `myrss-browser-worker.service`, allow its existing run and owned-tab cleanup to finish, and verify there is no live old collector or running browser FeedTask. Do not reset a live lease. If a crashed run remains, use its existing expiry/generation fence before proceeding.
2. Take a fresh read-only snapshot of all existing article IDs/URLs and state IDs/read/star/updated_at, and the five subscription IDs/titles. Regenerate the explicit repair plan with every newly appeared article for these five targets. The earlier private dry-run covered 49 articles in 14 batches; that count is not a cap. Preserve unrelated/new user content. Snapshot/plan files stay private mode 0600 outside Git.
3. From the still-pinned deployment checkout, run `scripts/backup.sh`; record its actual private dump path, mode and checksum. Preserve private copies of the current `.env`, host environment file and service unit without printing contents. Record the old release symlink and tag the two exact image hashes as `myrss-api:rollback-397eccd-codex` and `myrss-worker:rollback-397eccd-codex` before rebuilding.
4. Fetch the reviewed branch and detach the deployment checkout at the approved fixed runtime SHA. Build only `api`, `worker` and `migrate`. Run the migration service with `--rm --no-deps` against the existing DB. Migration `c28f961d4a10` adds nullable JSON `articles.browser_metadata`; it neither rewrites nor deletes existing rows. Keep DB/RSSHub running.
5. Archive that exact commit into a separate host release directory, install it non-editably with the existing host venv and dependencies, and atomically update `current`. Verify installed package source hashes from outside the checkout. Install the same commit's user service unit and reload systemd; new stop grace is 660 seconds. Preserve the existing private EnvironmentFile/PATH and authentication. Confirm the configured production database name privately. Keep the host worker stopped while the explicit repair owns the browser.
6. Dry-run the fresh explicit plan again, then execute `scripts/browser-metadata-backfill.py /tmp/myrss-reviewed-backfill-plan.json --apply` with the new host package and private host environment loaded in-process. Each bounded batch uses the real fixed Codex model and existing OpenCLI/Chrome, never a mock. Save sanitized reports privately. Only assigned existing IDs/URLs can update; no inserts/deletes or ArticleState writes are permitted. Unknown dates stay null, unreadable introductions stay empty, and existing verified metadata survives partial reads. Failures remain explicit and require a bounded follow-up or an accepted real unavailability reason.
7. Subscription repair uses exact expected old values and SQL compare-and-set. The five verified names are yahah, 奇迹的闪光迪迦, DeepSeek, 玄离199 and Git源宝. A user rename during collection must win; never restore the snapshot name. Article authors follow actual detail authors, including reposts whose authors differ from the source blogger.
8. Start/recreate only API and RSS worker at the approved SHA, then start the matching host service. Existing queued browser jobs may now run serially. Do not run old and new host collectors together. HTTP fields and token authentication remain unchanged.
9. Verify API live/ready health, both worker heartbeats, host model/version/tool evidence, unchanged DB/RSSHub container IDs, ordinary RSS, real five-source refresh and repeated zero-insert refresh. Verify authenticated HTTP unread/publication/id ordering, nullable dates, detail reads and client display. Compare original article/state IDs; preserve legitimate user state changes made after the snapshot rather than overwriting them. Report exact deployed SHA, images, migration head, source coverage and remaining unavailable fields.

## Rollback

Stop the new host collector and let its bounded cleanup finish. Restore the recorded API/RSS worker images and detached baseline SHA from the deployment checkout, preserving the current environment and volumes. Keep browser collection stopped: rollback must not automatically resume Pi/DeepSeek, which would violate the selected Codex engine requirement. Retain the old host package/release as a recorded baseline, not an enabled fallback.

The additive nullable column can remain when the old API/RSS code runs. Do not drop it or restore the full database automatically. A dump restore could erase read/star changes or newly added content after backup; any metadata repair must instead use an explicitly reviewed, ID-scoped procedure that preserves those writes. Do not use `compose down -v` or reset user state.

## Exact deployment commands after approval

Run the following only in `/home/yuweijie/projects/myrss-deploy`, after the stopped-host fresh snapshot and private backup steps above. These are a reviewable command sequence; none has been executed during development.

```sh
git fetch origin feature/server-rsshub-browser-worker
git checkout --detach 0526ced0a23ebdd8b7355f0ea6e34edfb6063799
docker compose build api worker migrate
docker compose run --rm --no-deps migrate
docker compose up -d --no-deps api worker
```

Tag the recorded immutable images before the build:

```sh
docker tag sha256:55d825ee0d0f99a6f6e4c10680b4eecc512308783e5d9a710520eb03c7b22244 myrss-api:rollback-397eccd-codex
docker tag sha256:addefd92ad2717a208b22a8c477390e7e9a00110bff48dcab9698ac33e9db058 myrss-worker:rollback-397eccd-codex
```

For rollback, stop and drain the new host first; from the deployment checkout restore the pinned old code and exact images, then recreate only API/RSS worker. Keep browser collection stopped and leave the additive column in place:

```sh
git checkout --detach 397eccd0a98624ce3b9a9651c251af1d53b2317c
docker tag myrss-api:rollback-397eccd-codex myrss-api:latest
docker tag myrss-worker:rollback-397eccd-codex myrss-worker:latest
docker compose up -d --no-build --no-deps api worker
```

The Mac coordinator uses its existing private-file credential for public authenticated refresh and client checks; do not create or print production API credentials for this procedure. Server-side read-only DB checks and health checks complement that real public API/client verification.
