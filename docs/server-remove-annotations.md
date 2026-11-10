# Server annotation removal and deployment review

The server annotation router, request/response models, CRUD implementation and obsolete
tests are removed. The HTTP contract snapshot is regenerated. Chat uses the extracted
`myrss/article_text.py` helpers and a shared translated-article test fixture; its Chinese
reference still includes the served summary. Apple changes are reviewed separately.

`Annotation` in `myrss/models.py` is archival metadata only. Its definition and every
historical migration are retained unchanged apart from the explanatory model docstring.
There is no new migration, table drop, data cleanup, credential change or authentication
change. Alembic must continue to report no new upgrade operations.

## Validation and existing test isolation fixes

- Annotation/chat/foundation regression: **10 passed**. Removed paths return 404, an existing
  synthetic archival row remains unchanged, no annotation paths/models appear in OpenAPI,
  and chat still receives Chinese body/summary plus original text.
- The contract diff removes exactly three paths and five exclusively used schemas; no other
  OpenAPI content changes. Archival ORM structure is identical after ignoring its docstring;
  migration and Apple files are unchanged.
- First full suite: **596 passed, 3 failed**, 147.37 seconds. The failures are existing fixture
  isolation defects, reproduced against pristine `origin/main` `3528556` archived at
  `/tmp/myrss-annotation-baseline-v_kxg3b9`, using the same dedicated `myrss_test` database.
- Baseline reproduction command, with the dedicated test URL privately selected in-process:
  `.venv/bin/pytest -q --tb=short tests/test_collection.py::test_pagination_and_ownership
  tests/test_precheck.py::test_skip_completes_without_browser
  tests/test_precheck.py::test_defer_releases_lease` (use the feature checkout's absolute pytest
  executable when running from the pristine archive). Result: **1 passed, 2 failed**;
  both precheck cases reached host DNS and raised `blocked_address` during fixture setup.
- The baseline pagination case also fails deterministically with
  `-p pagination_boundary_plugin tests/test_collection.py::test_pagination_and_ownership`.
  That temporary plugin replaces only `test_collection.datetime.now` with wall time plus
  two additional seconds on each call. The fixture's refreshed publication dates then
  advance beyond its existing cursor, producing the original line-149 assertion failure
  (zero remaining articles). No production clock, SSRF guard or network code is changed.
- A separate test-only follow-up commit imports the existing offline DNS fixture into
  precheck tests and supplies a stable publication timestamp across pagination refreshes.
  All original assertions remain. Targeted collection/precheck/chat/foundation result:
  **28 passed**, 3.46 seconds.
- Final full `.venv/bin/pytest -q`: **599 passed**, 147.59 seconds; one existing
  Starlette/TestClient deprecation warning. The follow-up fixture fixes are separate from
  feature-removal commit `0ebb031`.
- Ruff and `git diff --check` pass. Alembic check, after asserting the configured DB is
  `myrss_test`, reports **No new upgrade operations detected**.
- Tests mock providers and browser activity; no live model generation or deployed runtime
  annotation/chat acceptance is claimed. Public authenticated Mac verification and deployment
  remain with the coordinator after exact `main` SHA review.

## Read-only production baseline

Observed on 2026-11-10; recheck immediately before deployment:

- Checkout: `/home/yuweijie/projects/myrss-deploy`, detached
  `b90268c958f313a47805fe1fc0844f42f196c648` (also the rollback code SHA).
- Schema: `d132e9a10003`; annotation count: **0**. This is the development-time baseline,
  not a claimed post-deployment count. Record fresh counts immediately before and after release.
- Compose project: `myrss`; both `compose.yaml` and `compose.claude.yaml` are in use.
  The existing local change maps API port `127.0.0.1:8001:8000`.
- `compose.yaml` SHA-256:
  `7b398c86bb6a6b07c18eddb64d5a7dec431e0e3b177383701b8f8da33c72f5d2`.
- Untracked `compose.yaml.before-dailygotcha` SHA-256:
  `976ec3418b75d37ebcf9f23580e2ff094c9d2a1bfa7c82c4afce699ea2d9fdae`.
- Actual running API image:
  `sha256:eb479e3cb4ae6e9373bf09c3aa440492648643bff32d95b7417f0536f354b075`.
- Actual running RSS worker image:
  `sha256:9260a8399ddac36a3e6965c94d188da2a0f576deb1ca74d3a329ef4bd6654bb5`.
- DB container `e70c04676fa4` and RSSHub container `70773efd2ed5` remain running.
  Preserve their configuration and existing `myrss_postgres`, `myrss_images` and
  `myrss_claude-chat` volumes.
- Host browser `current` link points to release
  `518905face5241a04ceee80e97c3fd520f25f170`.
  The queried user `myrss-browser-worker.service` is inactive and no `myrss*` user units
  are loaded in this worker's user manager; do not infer that no collector exists elsewhere.
  Preserve the actual host collector process/service and release configuration.
- Local API readiness returned 200; an unauthenticated `/api/v1/me` returned 401.

No production files, containers, service state, credentials or database rows were changed
during this task. No deployment was performed.

## Coordinator deployment sequence

1. Review/integrate this server branch with the separate Apple change and approve the exact
   resulting `main` commit. This branch introduces no schema changes; do not run migrations
   for annotation removal. Recheck the integrated commit for any independently added migrations.
2. From the deployment checkout only, record current SHA, actual image IDs, container IDs,
   Compose-file hashes, annotation count and schema head. Run the existing `scripts/backup.sh`
   before release and record its actual private dump path/checksum; no backup has been made by
   this task. Preserve the private environment, overlay, local Compose files and existing data.
3. Tag the actual running API image with an explicit rollback tag before rebuilding.
   Fetch the reviewed `main` commit and detach the deployment checkout at that exact SHA,
   preserving the port modification and untracked backup file. Stop on a checkout conflict;
   never reset/clean away the local configuration. `compose.yaml` and `compose.claude.yaml`
   have no changes in this branch.
4. Validate the effective existing project/overlay configuration privately (`docker compose
   config --quiet`). Build and recreate **only API** using `docker compose -p myrss -f compose.yaml -f compose.claude.yaml build api` and
   `docker compose -p myrss -f compose.yaml -f compose.claude.yaml up -d --no-deps api` from the deployment checkout. Annotation removal
   changes no worker behavior, so it requires no RSS or host browser worker restart. Preserve
   the existing host collector and do not start a second one. If unrelated integrated changes
   need worker updates, review that separate deployment scope explicitly.
5. Run the checks below plus the Mac's public authenticated checks using its existing private
   credential file. Check worker heartbeat through the existing read-only status command,
   DB/RSSHub identity, file hashes and annotation count again. Compare against the fresh
   pre-release count; investigate changes without restoring or deleting legitimate user data.

Rollback: restore detached `b90268c958f313a47805fe1fc0844f42f196c648`, preserving the same
Compose files and environment; retag the saved old API image to the current API image tag
and recreate only API with `docker compose -p myrss -f compose.yaml -f compose.claude.yaml up -d --no-build --no-deps api`.
There is no schema downgrade or database restore. Preserve all volumes and host collector
configuration. The old version re-exposes annotations; that is expected on rollback.

## Read-only verification commands

Run the server commands only in `/home/yuweijie/projects/myrss-deploy`. They print counts,
revision, health and authentication status only:

```sh
git rev-parse HEAD
git status --short --branch
sha256sum compose.yaml compose.yaml.before-dailygotcha
docker compose -p myrss -f compose.yaml -f compose.claude.yaml exec -T db psql -U myrss -d myrss -X -A -t \
  -c 'SELECT count(*) FROM annotations;'
docker compose -p myrss -f compose.yaml -f compose.claude.yaml exec -T db psql -U myrss -d myrss -X -A -t \
  -c 'SELECT version_num FROM alembic_version;'
curl --silent --fail http://127.0.0.1:8001/health/ready
curl --silent --output /dev/null --write-out '%{http_code}\n' \
  http://127.0.0.1:8001/api/v1/me
docker compose -p myrss -f compose.yaml -f compose.claude.yaml exec -T api myrss status
```

The coordinator handles authenticated Mac verification. After deployment, run this on the Mac with `MYRSS_VERIFY_BASE_URL` set to the existing
public server URL. The installed app preserves the existing legacy container credential path below;
use a non-container path only if it is the actual existing configured store. Never read or migrate
the old Keychain token. This example reads the private credential file in-process, prints only
check labels/statuses, and never calls a model or writes article/annotation/chat data:

```python
import json
import os
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import Request, urlopen

base = os.environ["MYRSS_VERIFY_BASE_URL"].rstrip("/")
credential = (Path.home() / "Library/Containers/app.myrss.client/Data/Library"
              / "Application Support/MyRSS/credentials.json")
token = json.loads(credential.read_text())["token"]

def get(path, authenticated=True, expected=200):
    headers = {"Authorization": "Bearer " + token} if authenticated else {}
    try:
        with urlopen(Request(base + path, headers=headers), timeout=15) as response:
            status, body = response.status, response.read()
    except HTTPError as error:
        status, body = error.code, error.read()
    assert status == expected, f"{path}: unexpected HTTP status {status}"
    print(path.split("?")[0], status)
    return json.loads(body) if body else None

get("/health/ready", authenticated=False)
get("/api/v1/me", authenticated=False, expected=401)
get("/api/v1/me")
spec = get("/openapi.json", authenticated=False)
assert not any("annotation" in path.lower() for path in spec["paths"])
assert not any("annotation" in name.lower() for name in spec["components"]["schemas"])
get("/api/v1/annotations", expected=404)
page = get("/api/v1/articles?limit=1")
assert page["items"], "Need one visible article to verify chat history"
article_id = page["items"][0]["id"]
history = get(f"/api/v1/articles/{article_id}/chat")
assert isinstance(history["messages"], list)
for message in history["messages"]:
    assert {"id", "role", "content", "created_at"} <= message.keys()
print("Retired annotation contract and chat GET contract verified")
```
