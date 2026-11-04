# Logged-in CLI follow-list import

This import keeps the production collection worker stopped. Installing tools, reading follows, and adding subscriptions do not trigger collection. The approved first-collection publication boundary is `2026-11-01T00:00:00+08:00`; see [collection-since.md](collection-since.md) for the migration and the mandatory cutoff update before collection resumes.

## Server installation and login

Public-clis `bilibili-cli` 0.6.2 and BAIGUANGMEI `pyzhihu-cli` 0.2.4 are installed in `~/.local/share/myrss-cli/venv`, from the pinned source checkouts evaluated in [platform-cli-live-eval.md](platform-cli-live-eval.md). User-facing wrappers are `~/.local/bin/myrss-bili` and `~/.local/bin/myrss-zhihu`; both redirect saved credentials to `~/.config/myrss/cli/`. That directory is mode 0700 and credential files are 0600. No credentials are in this repository.

The Bilibili SDK QR helper reported success but produced empty cookie fields. The login helper now reads the official QR polling response's Set-Cookie headers as well as its redirect URL, validates a non-empty session, and stores it privately. Zhihu CLI's QR poll returned HTTP 403 after phone confirmation and did not acquire an authenticated session. A fresh isolated Chrome session on the official sign-in page succeeded; its cookies were saved privately for the installed CLI. Neither flow reads the user's existing Chrome profile. QR screenshots were transferred by the coordinator and scanned by the user.

Persistent helpers reside beside the venv: `login-bilibili.py`, `login-zhihu-browser.py`, `bilibili-followings.py`, `bilibili-classify.py`, `bilibili-followers.py`, and `zhihu-followings.py`. They are operator tools, separate from the production collection pipeline. The stock CLIs expose individual pages; the follow-list helpers explicitly paginate and check completion rather than treating a successful first page as a full list.

## Follow-list coverage and selection

Bilibili returned **608 unique followed UIDs**, matching `total=608`, across 13 pages of up to 50. Main zones are classified from each account's ten most recent public videos (or all available if fewer), using the modal `typeid`; a tie selects the most recently appearing zone. Empty public lists are retained as unclassified, not silently dropped or guessed from names. Names and zone IDs are retained in the private evidence; zone names come from the installed SDK's `video_zone.json`.

The technology family includes `188` 科技, `95` 数码, `230` 软件应用, `231` 计算机技术, `232` 科工机械, `233` 极客DIY, and `201` 知识/科学科普. `122` 知识/野生技能协会 is reviewed separately using recent titles; only clearly technical accounts (chips, robotics, communications or programming) are proposed. General crafts are excluded. Other main zones are excluded even when an account name sounds technical. Follower counts are separately retrieved from account relationship statistics at review time. The complete candidate Markdown is presented to the coordinator before adding any Bilibili subscriptions.

Zhihu returned **122 unique followed people**, matching the authenticated account's `following_count=122`. The CLI fetched the first 120, then returned HTTP 403 for the last page. The official authenticated browser rendered page 7 and returned the final two people with `paging.is_end=true`. The combined list was checked for unique `url_token` values and shown in full Markdown, with three existing subscriptions marked. The user approved all **119 new subscriptions**, which were added in the **知乎** group using existing `add_subscription` and `set_feed_mode` functions, with `collection_mode=browser`. Existing subscriptions were skipped.

## Production evidence and handoff

A private `pg_dump -Fc` backup was taken before the Zhihu insertion. Subscription count in 知乎 increased from 3 to 122; job count remained 21 and feed-task count remained 67. The collection worker remained exited. Production Compose's local port edit and untracked backup file were preserved; this worker did not deploy code.

The private review files and import reports are under `/tmp/myrss-qr/`; exact new Zhihu feed IDs also persist in `~/.local/state/myrss/imports/task9-zhihu-added.json`. The deploy coordinator receives their paths, the backup path, and a SQL statement containing only these newly created feed IDs. After the combined deploy and migration, take another backup and set the cutoff on the new feed IDs before resuming collection. Login cookies, database backups, and personal follow-list evidence must remain outside Git.
