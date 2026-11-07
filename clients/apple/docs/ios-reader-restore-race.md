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
