# Collection publication boundary

`feeds.collect_since` is an optional timezone-aware publication cutoff, added by migration `aa9b01c24f71`. A null value preserves existing collection behavior. Set explicit feed IDs to the user's approved timestamp; do not apply a blanket update to existing subscriptions.

For browser collection, the model receives `max(collect_since, verified incremental watermark)`. Ingestion checks the cutoff again, including updates to existing articles: older and undated candidates are ignored, and existing stored articles are retained. New URLs at the exact boundary timestamp remain eligible. Partial browser scans still cannot advance the verified watermark.

RSS and RSSHub feeds with a configured cutoff also reject older and undated items. Their incremental boundary is the later of the configured cutoff and the latest valid stored publication date, captured before processing a batch. RSS feeds without a configured cutoff retain their existing ability to import older and undated entries. Setting the field does not start collection or create tasks.

For the approved CLI follow-list import, the first-collection cutoff is **2026-11-01T00:00:00+08:00**, equivalent to **2026-10-31T16:00:00Z**. New Zhihu subscriptions were created while the production collection worker was deliberately stopped, before this migration was deployed. The private import report lists the exact new feed IDs. After the combined deploy and migration, take a fresh database backup and set the cutoff on those IDs before resuming any collection. Do the same for subsequently approved Bilibili additions. This worker does not deploy code or resume collection.

Validation uses a dedicated `myrss_task9_test` database: boundary and same-second overlap for both transports, unknown dates, preservation of old articles, browser incremental regressions, browser task execution, and RSS collection. No live collection is part of these tests.
