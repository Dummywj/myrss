# Reader header and foreground validation — 2026-11-16

Scope: Apple client only, based on c75fbca, branch `fix/apple-reader-header`.

## Changes

The existing full native header is pinned on macOS. On iOS the same header slides above the viewport when scrolling down and returns on upward travel, using the existing 8-point threshold, 24-point reveal zone, and bottom bounce clamping. Reduce Motion disables the 0.2-second visibility animation. The compact macOS header and iOS principal article title/action duplicates are removed; the navigation bar and 问 AI remain.

The web viewport and reserved header space stay fixed during visibility transitions. Header measurements compensate the document offset by the change in reserved height once reading has progressed past the header. Position snapshots exclude the header from block coordinates, scroll offset and document height; restoration adds the current measured header height.

## Stutter cause and trace evidence

The simulator reproduced two document reloads during background snapshotting, before foreground activation. Appearance (`dark`) was part of both the document identity and loaded-template identity. UIKit requests dark and light snapshot appearances on backgrounding; SwiftUI propagated those changes into `apply`, which treated each as a different document. This was document reload/re-layout, rather than a direct scene-activation restore call.

The diagnostic run before the appearance fix recorded:

```
scene-inactive   generation=2 nativeY=12000
scene-background generation=2 nativeY=12000
load-document   generation=3 nativeY=12000
load-document   generation=4 nativeY=12000
scene-active    generation=4 nativeY=12000
```

The final run explicitly recorded `appearance-request-dark` followed by `appearance-request-light` while backgrounded, with generation remaining 2 and no new load, swap, or restore. Appearance now uses CSS color variables; changes are paint-only and transient inactive appearances are deferred. Automatic stale-list recovery also preserves detail identity, avoiding a separate path that could dismantle and remount the reader.

Background still snapshots/saves the position without changing the offset. A web-content-process termination reloads the last content, restores once, and reveals the WKWebView after positioning. Initial restoration no longer has delayed correction retries that could move an already visible document.

## Verification

- `swift test --package-path clients/apple`: **240 tests / 47 suites passed**, final log `/tmp/reader-swift-pass.log`.
- macOS Debug arm64 build: passed, `/tmp/reader-mac-final.log`.
- iOS Simulator Debug build and full Xcode test scheme: passed on iPhone 18 Pro / iOS 27.2, `/tmp/reader-ios-verified.log`. Three UI tests discovered: one passed, two existing live-service integration tests skipped because their opt-in production token was not supplied.
- Headless iPhone fixture uses the real ArticleReaderView, disk-cache model, WKWebView and native header. Background/foreground: `[y=12000, mutations=1, restores=1]` before and after. Notification Center presentation/dismissal, followed by a settling interval: the same values before and after. The initial restore happened before the recorded baseline; neither transition added one.
- UI assertions: downward scroll hides the full header; upward scroll reveals its title; the navigation bar contains no principal article title; 问 AI remains.
- Offscreen macOS test: the full ReaderHeaderView frame is identical at offsets 0, 1600, 1450 and 0. Activation/background callbacks and an AppKit active notification leave the offset within 1 point with unchanged document and restore counts. Header resizing preserves a body block's screen position within 1 point. Injecting the process-termination delegate callback loads once and restores once before revealing content.
- `git diff --check`: passed. No foreground macOS windows or screenshots were used.

The first complete Swift rerun exposed an unrelated chat keyboard test timing failure under concurrent build load; the subsequent full run passed. Header/restore regression tests passed after resetting shared header measurement state between test cases.

## Limits

Web-process loss was tested by invoking the actual termination delegate callback in the offscreen macOS integration test, rather than causing an operating-system process eviction on iPhone. Rotation, Dynamic Type and translation use the measured-height compensation path but were not separately driven through device UI in this run. Production-backed chat/image tests remain opt-in and were not run. No server, deployment, authentication, credentials or user data were changed.
