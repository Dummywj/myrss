# Codex production rollout — 2026-11-03 UTC

Status: production metadata repair, deployment, HTTP/client-model checks and authorized public refreshes are complete. DeepSeek's post-upgrade single-source retry failed with a bounded `execution_error` after a coordinator-reported 429 retry-limit exit; Git源宝 was not retried after that result. This record separates successful refreshes from retained failures. Dedicated-test acceptance is recorded in [codex-five-source-acceptance.md](codex-five-source-acceptance.md); the approved deployment and rollback procedure is in [codex-deployment-plan.md](codex-deployment-plan.md).

## Approved version and preserved baseline

The coordinator first approved runtime `0526ced0a23ebdd8b7355f0ea6e34edfb6063799` after reviewing the reports at `34c0166fb1d1a2739da6bd0a1f35811c681f3164`; the later diagnostic-only runtime `645873f024706ec7743160d229a66a7f42bf0b44` was separately approved after 270 tests. The deployment checkout was detached to `645873f`; `main` was not modified. The existing uncommitted Compose port mapping to `127.0.0.1:8001` and its `compose.yaml.before-dailygotcha` file were preserved byte for byte, as were the deployment and host environment files. No credential contents or database snapshots are included here.

The fresh production snapshot contained 173 articles, 37 article-state rows and seven subscriptions. The five approved browser sources contained 49 existing articles, with no extra or missing IDs relative to the reviewed repair inventory. The repair plan uses 14 batches of at most four explicit article IDs; updates cannot insert articles, rewrite identities or write reading/star state. Subscription names use the reviewed old-value compare-and-set; concurrent custom names win.

The host browser service was stopped and had no running or queued browser FeedTask before the snapshot. The DB and RSSHub containers remain the original instances, respectively `e70c04676fa4` (started `2026-11-02T07:26:09.379228785Z`) and `70773efd2ed5` (started `2026-11-02T13:29:52.526091701Z`). Their volumes and networks were preserved.

## Backup, schema and runtime evidence

The original repair backup was `/home/yuweijie/projects/myrss-deploy/data/backups/myrss-20261103T071745Z.dump` (88,615 bytes, mode `0600`, SHA-256 `b4ea8b5f1f4633738e60621c03994f9791876abd1429b30cf5a9c441d2289965`). Before the diagnostic-only upgrade, a fresh backup of the then-current 182-article database was taken at `/home/yuweijie/projects/myrss-deploy/data/backups/myrss-20261103T093109Z.dump`: 93,162 bytes, mode `0600`, SHA-256 `597579205db335ec0d2ae0a75dead683dd4b78caf1f618c0b456fd31b5ed4585`. Both `pg_restore --list` and full archive decoding to `/dev/null` passed; no restore was executed against a database. Old immutable API and RSS-worker images were retained under the two rollback tags documented in the deployment plan.

Migration `c28f961d4a10` from `b6ac904fb173` completed and adds only nullable JSON `articles.browser_metadata`. Immediately after migration, all 173 articles and 37 states remained, before any repair metadata was written.

The host uses a separate archived release of `645873f` and a non-editable installation in the existing venv. All 27 installed Python source files matched the archive by SHA-256 when checked outside the checkout. The matching user service has a 660-second stop timeout. Runtime versions remain Codex `0.166.0`, OpenCLI `2.0.2`, Node `24.22.2`, host Python `3.12.3` and PostgreSQL `18.6`. Real repair reports identify model `gpt-6.1-sol`, protocol `app-server/stdio` and the nine fixed browser tools; there is no model fallback.

The diagnostic runtime API and ordinary RSS worker started at `2026-11-03T09:32:45Z`; live/ready returned 200 and anonymous article requests returned 401. Each container's 27 Python files matched the approved host archive. Actual running image IDs from `docker inspect`, rather than BuildKit manifest/provenance digests, are:

| Service | Image ID |
| --- | --- |
| API | `sha256:93721ccec000532e063273b5b146edf36b38b9f54dcdd75d8d95304ecfad4af4` |
| RSS worker | `sha256:9637ae3d161b2e625845486e66cf7d0cf5625026a22603b3c1ff2529f222f9c3` |

The browser service stayed stopped while explicit repair owned Chrome. After both repair processes exited, the `645873f` service started at `09:32:45Z`, PID `1513152`, with process working directory and `current` symlink both pointing to the approved release. Browser and RSS heartbeats were independently confirmed fresh. The ordinary RSS worker claims RSS tasks only; browser refreshes run serially on the host.

## Production repair and acceptance

Public refresh acceptance is complete for the authorized jobs described below. Partial results, rejected attempts and the post-upgrade 429-limited retry remain in the final record; no further retry was submitted.

The 14 initial batches updated 45 existing articles: 12 succeeded, one partial with known evidence limits, and one rejected. Batch 7 was rejected with `navigation_blocked/disallowed_url` after reading one real detail; none of its four assigned articles was written and the owned tab was closed. After the main process exited, two smaller batches reread those four IDs and both succeeded (173.811 and 122.530 seconds). Their plan omitted already-repaired subscription titles. The original failure remains recorded and does not count as successful acceptance; its exact attempted URL was not retained, so the report does not invent a cause beyond the safe rejection code.

All 49 assigned production articles now have verified actual detail authors, 48 have supported introductions and 45 have verified original publication dates. No article was inserted or deleted. The original 173 IDs, URLs, dedupe keys and first-seen times remain, all 124 unrelated articles are unchanged, and all 37 reading/star state rows including timestamps are unchanged. The five reviewed subscription names were repaired using their exact old-value conditions; the other two subscription names remain unchanged. yahah's actual DOM name retains a zero-width site character in storage; the verified name comparison ignores only the explicitly supported invisible characters.

| Source blogger | Existing articles | Verified authors | Nonempty introductions | Verified dates | Introduction characters, min / median / max |
| --- | ---: | ---: | ---: | ---: | --- |
| yahah | 13 | 13 | 12 | 9 | 49 / 59 / 79 |
| 奇迹的闪光迪迦 | 12 | 12 | 12 | 12 | 48 / 63 / 78 |
| DeepSeek | 4 | 4 | 4 | 4 | 63 / 66.5 / 69 |
| 玄离199 | 10 | 10 | 10 | 10 | 1 / 33 / 110 |
| Git源宝 | 10 | 10 | 10 | 10 | 30 / 72.5 / 164 |

Zhihu introductions are generated from complete observed detail bodies with separately checked exact excerpts; Bili introductions are the actual descriptions, including genuine very short descriptions. Article authors follow actual detail authors, including reposted material whose author differs from the source blogger. Dates range from explicit original evidence, not first-seen times, edit times or inferred years. The machine-readable report lists each source's actual UTC date range and remaining unavailable URLs.

The 16 real repair attempts include 14 succeeded, one partial and one navigation rejection. Every owned tab was closed; the maximum attempt duration was 387.547 seconds, maximum action count 22 and maximum validation count three. All 15 completed runtime metadata records identify `gpt-6.1-sol` and Codex `0.166.0`; the aborted navigation report has no final runtime record and is explicitly excluded from that model-record count. Every attempt retained the same 600-second deadline, action/output bounds and validation gates.

The yahah source already has 13 verified authors, 12 supported introductions and nine verified original publication dates in production. One complete body contains only seven characters and cannot support a generated introduction; its old unsupported summary is cleared. Four details expose edit time without verifiable original publication time, so their publication dates remain null. These are explicit evidence limits, not invented summaries or inferred years.

The coordinator independently verified the deployed service using the existing private-file credential through real public HTTPS/Foundation URLSession/MyRSSKit: 173 articles, seven subscriptions and all 49 browser details passed; raw API pagination with limit seven had no duplicates and matched unread/publication/null/id ordering, while four client pages loaded consistently. Initial detail opening and cached reopening preserved unread state and star state; state writes and state differences were both zero. The scope is HTTP and client models, not a claim of MyRSS GUI verification. Private Mac evidence: `/tmp/myrss-evidence/editorial-production/verification.json` and `verified-snapshot.json`, reported in Orca `relay_cd8943aa4846`.

The coordinator submitted the first real public five-source refresh as job `9695853ab777411aa408ddd49095c36c`. The host processed all five FeedTasks serially; each succeeded on generation one/attempt one with zero new articles and no error, and the final Job succeeded with `new_articles: 0`. The article total remained 173. A second job `f4e0fb53625b475a814caf9bfbdbef59` included the five browser sources and two ordinary RSS sources: three browser sources succeeded with zero additions, DeepSeek and Git源宝 returned `extraction_incomplete` with zero additions, Hacker News succeeded with nine new articles, and Python Insider succeeded with zero additions. Its final status was `partial_failed` and result `new_articles: 9`; article total became 182. The JobItem storage status remained `queued`; final public item outcomes derive from associated FeedTasks rather than that unchanged storage field. The report keeps those raw observations distinct.

After that ordinary refresh, one existing Bili URL was normalized to [the same BV video](https://www.bilibili.com/video/BV1Lk4w6iEPo), removing its tracking query and trailing slash. Its article ID, dedupe key, first-seen time and all user state stayed unchanged. All original URLs were preserved exactly at manual backfill completion; the later ordinary refresh therefore has one equivalent URL normalization, not an exact-URL-preservation result. No non-equivalent identity change occurred, and no rollback of state or content was performed.

After deployment of `645873f`, the coordinator submitted one explicit DeepSeek-only retry as job `aec19d5ebad240d7b075e76e647dde89`. It failed with zero new articles and one stored bounded diagnostic: `status=failed`, `stop_reason=tool_error`, `issue=tool_error`, zero observations/items, `tab_closed=true`, 4.376 seconds, zero actions/scrolls/validations, and model/protocol confirmation false. The coordinator reported that this public attempt exited after a 429 exceeded-retry-limit condition; that provider/runtime fact is retained as reported, not inferred from the sanitized record. No Git源宝 retry was submitted after this failure, and no further retry is authorized in this run. The original second-round partial causes remain unknown because their ephemeral reports were not persisted; the two later read-only diagnostics succeeded with zero items but do not rewrite those failures.

## Chrome automation groups

The user requested that OpenCLI automation groups stop appearing as pinned groups on the Mac. The coordinator used Chrome's formal Appearance UI to turn off “Automatically pin new tab groups created on any device to the bookmarks bar,” refreshed the settings page and confirmed the switch stayed off. “Show tab groups in bookmarks bar” stayed on. This is a synchronized account preference affecting future new groups on signed-in devices; it is not limited to server automation groups.

The server then read only the selected preference keys and confirmed `account_values.auto_pin_new_tab_groups = false`. The worker did not write Preferences, alter sync/account/profile settings, or modify Chrome launch flags. The coordinator separately unpinned existing proven OpenCLI groups using the formal “Unpin group from bookmarks bar” menu, without deleting groups or closing the server's in-flight page; the original four Mac tabs remained.

At `08:03:56Z`, a read-only query restricted to the existing `OpenCLI Browser`/orange group observed naturally created production group `1561193702`, window `1861063685`, after the previous batch's `08:03:28Z` completion. No extra acceptance group was created. Chrome's group API exposes neither an exact creation timestamp nor saved/pinned state. The coordinator independently checked the actual Mac Chrome UI after that observation and confirmed zero new pinned OpenCLI entries and the original tabs intact. This combines the synchronized preference with actual subsequent production behavior; it does not claim an unsupported `pinned` API field.

The coordinator's private UI evidence is `/tmp/myrss-evidence/chrome-unpin/verification.json`, reported through Orca messages `relay_cc7ffe9d6dc7` and `relay_316ba347f523`. No screenshot containing personal tabs is committed. Chrome's supported group API has no unpin parameter, and extension debugger permissions do not authorize settings/WebUI automation; see the [official group API](https://developer.chrome.com/docs/extensions/reference/api/tabGroups) and [Chromium security FAQ](https://chromium.googlesource.com/chromium/src/+/refs/heads/main/extensions/docs/security_faq.md).

## Rollback boundary

Use the approved rollback procedure to stop and drain the new browser host, restore the exact recorded API/RSS images and baseline deployment commit, and retain the additive column. Browser collection must remain stopped: rollback must not resume Pi/DeepSeek. Do not restore a full dump over live user writes, delete old articles, reset state, recreate DB/RSSHub or remove volumes.
