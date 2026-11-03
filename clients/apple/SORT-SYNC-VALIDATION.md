# Time-only sorting and sync-only refresh — 2026-11-04

- Branch: `feat/apple-client`; baseline: `a57f6b691e448f1dc0880341ff17b8c001309fe5`.
- `swift test --package-path clients/apple`: 129 tests in 16 suites passed. Coverage includes all/subscription/group/starred ordering independent of read state, first-seen fallback, null or missing initial task IDs with no polling, GET-only foreground/network recovery, and OPML submission retry semantics. The current client has no search list.
- macOS Release: `xcodebuild -project clients/apple/MyRSS.xcodeproj -scheme MyRSS -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath /tmp/myrss-sort-release CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- build` succeeded.
- Quit previous app and copied Release with `ditto` to `/Applications/MyRSS.app`; strict deep signature verification passed. Built and installed executable SHA-256 match: `90e4bffea6ff36f77a462d918e0d694807456bfc914f5730323abea033a5a613`.
- Orca Computer Use launched the installed app with existing credentials: no password prompt, real subscriptions and articles loaded. Toolbar exposes “同步” and “同步文章”; subscription actions expose pause/edit/unsubscribe with no fetch action. No “刷新全部” button remains.
- On Hacker News, marked newest “Ashby (YC W19) Is Hiring EMs” (Nov 4 01:00) read: it stayed above unread “Gitbook Breached” (00:45) and “USDB” (00:40). Command-R synchronized successfully and the read article stayed first. Restored its original unread state; total unread count returned to 159 and source count to 93. Screenshot and AX observations were inspected through Orca Computer Use.
- Source audit: no production code references `/refresh-jobs`, refresh creation API, or server-job restart. Initial task tracking, when supplied by the server, uses GET polling only. Import, subscription edits, article state changes and schedule settings remain explicit mutations.
- Connected physical iPhone: `clients/apple/scripts/install-ios.sh` built Release and installed `app.myrss.yuweijie101.ios`; provisioning expiry reported as 2026-11-10T17:12:20Z. Automatic launch failed because the device is locked (CoreDevice 10002 / FBS Locked); on-device runtime checks remain unverified until unlocked.
- Cross-page chronology requires the corresponding server ordering contract. No server/deployment changes were made. The pre-existing `VALIDATION.md` edit is deliberately excluded from this commit.

Local build/test logs: `/tmp/myrss-sort-tests.log`, `/tmp/myrss-sort-release.log`, `/tmp/myrss-sort-ios-install.log`.
