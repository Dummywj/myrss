# Browser failure diagnostics

The normal host queue previously reduced a validated partial result to `extraction_incomplete`. Its ephemeral candidate/report was removed after cleanup, so later read-only resampling could not explain the original failure. In production on runtime `0526ced`, DeepSeek and Git源宝 each returned partial in the second public refresh, while one subsequent bounded read-only run per source succeeded with zero items. The original detailed causes remain **unknown**; successful resampling does not establish that the original page was unavailable or that the model alone caused the failure.

`browser_worker.execute_browser_task` now attaches a bounded `details` object to a browser failure before the existing generation/lease-fenced completion transaction. It is stored in the existing JSON error columns on FeedTask and Feed. No migration is required. The existing public `ErrorInfo` response contract still emits only `code` and `message`; no HTTP fields change and Apple callers need no update. The owning task row, its generation and linked JobItems provide correlation.

The object includes only explicitly selected facts:

- Version, validated result status/stop reason, issue count, at most 16 issue enums and optional numeric item indices; an explicit flag records omitted issues.
- Returned item count and counts without author, original publication or introduction; source-author presence, observation counts and complete/truncated body-observation counts. Presence counts do not claim that an unvalidated field is verified.
- Content-audit and candidate-validation booleans, a validated hexadecimal candidate hash, safe navigation reason enums, execution-failure and owned-tab-cleanup booleans.
- Exact-model/protocol confirmation booleans and bounded finite duration/action/scroll/validation numbers. Unknown enum values become `unknown`; invalid numerical/hash values become null.

No model issue messages, titles, authors, bodies, descriptions, URLs, query strings, fragments, tool arguments, headers, provider diagnostics, credentials or arbitrary nested report values are copied. Free text is excluded rather than truncated and called sanitized. This diagnostic record is independent of article metadata and cannot admit a result, change its status, advance a partial watermark, relax validation, add retries or bypass a generation fence. Successful tasks keep a null error and do not acquire an error record.

Tests exercise malicious nested prose/URLs/headers and unknown enums, clipping and finite numeric bounds, real queue error persistence, unchanged public error shapes, partial/new-count semantics, no automatic retry and existing metadata/watermark/state preservation. Offline fixtures are explicitly tests; real source acceptance remains separately recorded in the production rollout report.

For deployment, keep the reviewed runtime fixed until coordinator approval. Install the new host package from its approved archive and verify all installed file hashes. API/RSS containers can use the same approved commit for version alignment; their response contracts and RSS execution are unchanged. No migration, DB/RSSHub recreation, credential change or data repair is needed. Rollback stops/drains the new host and restores the previous reviewed Codex release and images; it must never restart Pi/DeepSeek or restore a database dump over user writes. Original failed Jobs remain failed; any explicit retry creates a new Job.
