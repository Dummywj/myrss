# iOS delayed reading restore regression (2026-11-07)

Baseline: `5d9cd7e`, `feat/apple-client`, clean checkout before edits.
Physical iPhone-cherry was unavailable to CoreDevice; installed app/version query failed with error 4016. The previously reported ccd3cc6 / 0.1 build 1 remains historical evidence, not a verified current installation. No physical device installation, credential migration, cache clearing or user position reset was performed.

## Cause and change

A pan could begin before the initial position lookup/snapshot returned. Initial restoration had no interaction guard; retry cancellation only compared DOM y to the previous programmatic target. When the user had not yet moved far enough, or during asynchronous initial restoration, old saved fractions could still overwrite the user's position. A stale-length fallback of 94% therefore appeared as a sudden jump near the bottom. UIKit's content offset plus adjusted inset drives chrome, while DOM y drives stored positions; neither offset comparison reliably establishes user intent.

The pan recognizer now transfers ownership at `.began`. Each restore captures an interaction generation and checks it after its asynchronous snapshot and delayed retry, in addition to document generation and DOM owner. Ownership persists through deceleration. A same-article body refresh preserves current scroll once the reader owns it. WKNavigation identity also rejects completed callbacks from replaced loads. Restoration delay/count, saved data, fraction/block fallback and authentication are unchanged.

## Actual iOS runtime evidence

Ran the real app and shared WKWebView on booted iPhone 18 Pro, iOS 27.2 Simulator, UDID C52EAB40-FFC8-4B53-A745-E24A8C64F8A9. The DEBUG-only `MYRSS_RESTORE_PROBE=1` entry displays the WKWebView and uses a new temporary ReadingPositionStore, independent of user positions and credentials.

The probe warms the document, swaps in an article with a stale-length saved fraction of .94, invokes the pan-began handling entry, and queues DOM scroll to 3000 before the asynchronous restore completes. Baseline runs used the original host plus a no-op event entry solely to compile the identical probe.

Baseline output:

```
initial-pan y=29196.0 pass=false
image-refresh y=29196.0 pass=false
A-B-A y=29196.0 pass=false
```

Candidate output:

```
initial-pan y=3000.0 pass=true
image-refresh y=3000.0 pass=true
A-B-A y=3000.0 pass=true
delayed-inertia before=18664.0 after=18664.0 pass=true
```

The image phase inserts a real data-URI image with explicit height at the end of the document, then applies revalidated text. The final delayed-inertia phase first permits a legitimate 60% initial restore, transfers interaction ownership without changing DOM y, and inserts a tall image before the outstanding retries return; output must retain the same y. These are deterministic injected event tests, not evidence of real touchscreen drag or actual UIKit deceleration. The production recognizer wiring is compiled for iOS; real gesture dispatch still needs device or accessible Simulator UI verification. Computer Use returned `Invalid app: Simulator` on this host.

To run after a Debug Simulator build/install:

```
SIMCTL_CHILD_MYRSS_RESTORE_PROBE=1 xcrun simctl launch --terminate-running-process --stdout=/tmp/reader-probe.log booted app.myrss.yuweijie101.ios
```

Output is under the simulator device's `data/tmp/reader-probe.log`. All four `IOS_RESTORE_PROBE` checks must report `pass=true`; errors or missing checks fail acceptance. Normal launch without this variable uses the normal app.

## Checks and limitations

Full Swift package suite: 217 tests passed, including Mac A→B→A, cache refresh and provisional-body preservation. macOS arm64 Debug and iOS Simulator Debug builds passed. Targeted position suite was rerun following interaction-generation changes. Existing macOS lifecycle flush continues to be used; an actual terminate/relaunch session was not rerun in this task.

The deterministic iOS race is fixed in the candidate; whether it accounts for every occurrence on the user's phone remains unverified. Physical acceptance requires the phone connected to this Mac, unlocked and trusted, then version inspection before any proposed installation. Preserve the existing app container and all reading positions when installing; do not uninstall.

## Physical delivery attempt (2026-11-07, device clock)

Started on clean `feat/apple-client` at `ab306646330fb8a6c13f51a12cb417f0913f9480`. CoreDevice now lists physical iPhone-cherry, iPhone 17 (iPhone18,3), UDID `00008150-000625690E9B401C`, as available/paired. Before and after installation the device reports `app.myrss.yuweijie101.ios`, marketing version `0.1.0`, build `1`; those numbers alone do not identify the fix.

Built the exact clean source with Xcode Debug / generic iOS into `/tmp/myrss-device-ab306646`. The existing embed script only applies to macOS, so the final iOS build used a temporary copy of `Configuration/Info-Debug.plist` at `/tmp/myrss-ab306646-Info.plist`, with `MyRSSGitCommit=ab306646330fb8a6c13f51a12cb417f0913f9480` and `MyRSSGitBranch=feat/apple-client`, passed via `INFOPLIST_FILE`. No implementation or project change was needed. Xcode processed and signed this plist normally; `plutil` confirmed the full commit in the final bundle and `codesign --verify --deep --strict` passed. Team: `M7FNUMRM94`; signed timestamp: Nov 7 2026 12:00:28. Final `MyRSS.debug.dylib` SHA-256: `d480285cdc4bcfb6f7d3caa1726bc0fe3a54654f157d47a9697523f14cb1c316`.

`devicectl device install app` succeeded as an in-place update. Final bundle installation URL ends in `6FE24690-E98B-49DC-B8F3-D75FC675141D/MyRSS.app/`; the earlier unsigned-identity build was also installed in place before the final identity-bearing rebuild. Neither attempt uninstalled the app, cleared caches/positions, or read/migrated credentials. Temporary build/install/query records remain under `/tmp/myrss-device-*`; no secrets or user containers were copied into Git. No server or installed Mac app was changed. Existing 217 tests and two-platform checks above were not rerun for this delivery-only work.

Computer Use selected `com.apple.ScreenContinuity` and visibly connected to the actual iPhone home screen without asking the user to lock the phone. Launch then failed with CoreDevice 10002 / FBSOpenApplicationErrorDomain 3 (Security). The real mirrored screen displayed “无法验证 App” and required an Internet connection to verify trust in the development signer; the app is unavailable until verification. Local signature validity does not establish device trust. No trust/network settings were changed and no security prompt was bypassed.

**Acceptance remains blocked:** no real reader screen, touchscreen pan, image load, background refresh, A-B-A or normal exit/reopen was tested on this installed fix. Coordinator was notified to have the user complete device developer verification with Internet connectivity and open myrss. After that, the hand-test checklist is:

1. Open a long article with a saved position and immediately scroll by finger before restoration completes; old restoration must not seize the position or jump near the bottom.
2. Keep reading through delayed image loading and background article refresh; verify position remains stable.
3. Leave article A at a recognizable paragraph, open B, then return to A and verify position.
4. Normally leave the app and reopen; verify the expected article/position survives. Record observed results separately from injected probes and mirrored pointer scrolling.

### Developer verification follow-up

Coordinator relayed the user's “好了” as completion of developer verification. Retried launch of the already installed identity-bearing ab306646 build without reinstalling: CoreDevice returned `Launched application with app.myrss.yuweijie101.ios bundle identifier.` The developer-trust launch blocker is therefore cleared. This is process-launch evidence only; the user's reply does not report acceptance results.

Computer Use then showed `iPhone in Use`, `iPhone Mirroring ended due to iPhone use`, and `Lock your iPhone to connect`. No reader UI was visible. Did not lock the phone or ask the user to lock it independently; reported this new blocker to the coordinator for a hand-test or authorized mirror handoff. All four physical interaction acceptance items remain unverified.

## Follow-up: iOS switch-time native layout gate (2026-11-07)

User reports ab30664 stopped jumps during continuous reading, but switching articles still jumps to the end. This report remains unresolved on the physical device. Started at clean 93c5c46; CUA showed `iPhone in Use` / mirroring ended, so no physical interaction or installation was attempted. No credential/Keychain access. Existing Mac and Simulator position files were privately backed up under `/tmp/myrss-switch-private` without printing their contents; the probe uses a fresh temporary store.

Added opt-in `MYRSS_SWITCH_PROBE=1` alongside `MYRSS_RESTORE_PROBE=1`. Copy the repository's `ee35-detail.json` `content_html` to the installed Simulator app's `tmp/switch-a.html`, and `Fixtures/openai-zh-body.html` to `tmp/switch-b.html`. These are two real article bodies (27,572 and 3,006 rendered characters). `MYRSS_SWITCH_DETACH=1` removes the shared view, gives it zero native frame during A→B, and reattaches after 200ms. This is an injected lifecycle experiment, not proof of actual SwiftUI timing or real touch input. Scroll positioning uses UIKit directly, never simulated finger events. Metrics include UIKit offset/inset/content size and DOM y/height/viewport; A return checks block/offset because image layout can change pixel y.

Baseline fixed-window run: A y=11894, height=24966, viewport=778; B first unread y=0, height=6085; A return=11893, B return=1593 (saved=1594). All passed. Native adjusted top inset was 106, native y matched DOM y in this runtime; no inherited-offset clamp was reproduced for unread B.

Baseline detached run failed A return (19591 versus 11894). A traced repeat showed the valid save at y=11894/height=24966 followed by another outgoing A save at y=313380/height=634527, **still claiming DOM width=402 and viewport=778**. DOM owner still correctly belonged to A. The existing positive DOM viewport check therefore accepted a corrupted iOS native-layout snapshot; owner/generation checks alone cannot detect this case. Return restored y≈20104 and saved it again. This reproduces wrong-position corruption, not the user's exact end-of-article observation.

Candidate requires a mounted iOS WKWebView with positive native bounds both when requesting a save and when its callback returns. Mac retains the existing DOM viewport gate. No delay, saved-position deletion, fraction fallback, pan ownership or restoration generation logic changed. Same detached test: A block 91/offset 324.359375 → block 91/323.359375 (`pass=true`), unread B y=0, B saved y=1594 → return=1593. A separate run changed y by 52pt as document height changed by 52pt; that motivated checking semantic block/offset instead of fixed pixels.

Checks: 217 tests / 41 suites passed; macOS arm64 Debug and generic iOS Simulator Debug builds passed. Private logs: `/tmp/myrss-switch-*`, Simulator `data/tmp/switch-*.log`. No physical build/install was made. Before a proposed physical install, report the final commit, identity-bearing bundle and these baseline/candidate results; preserve the container. Remaining acceptance: determine whether the reported path is A→B or A→B→A, reproduce that actual UI path and verify the candidate with the user's hand-test or an agreed mirror handoff. This is a confirmed corruption fix candidate, **not completed acceptance of the user's remaining iPhone issue**.
