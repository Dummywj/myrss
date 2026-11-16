# Reader header restoration

Base: d7c59cdd88466bd0c8dbba2c50e57902e55e8e86; reference: c75fbca.
Branch: fix/apple-restore-reader-header.

## Implementation

Applied no-commit reverts in order e162fb7, 973624d, 3d9c2e6, cd26e80. The scrolling native header, measured-height handover, original compact controls, and original tracker tests are restored. Removed directional full-header placement, Mac hover handling, tinted full-header background/hairline, hidden-header diagnostics, their exclusive tests and two obsolete reports. ArticleWebView, ReaderChromeTracker, Theme and ReaderHeaderView match c75fbca.

Retained overlapping fixes deliberately:

- ArticleHTML.appearanceScript and CSS variables update paint without reloading the live document; removed only readerHeaderBackground. This preserves e550cb0 across background snapshot traits and appearance changes.
- ArticleHTML.headHeightScript preserves the visible body anchor when a measured header changes size; it retains fractional height rather than the old integer truncation. Position snapshots exclude header space, and restores add it back. These preserve e550cb0 reading positions independently of the restored scrolling header.
- ReaderWebHost.sceneChanged remains observational, flushes on background and applies deferred paint on activation; it never reapplies a scrolling position or document. Removed only the hover-era header-frame diagnostic property.
- ReaderWebHost.queuedContent, navigation identity checks, process recovery and delayed inset-aware unread reset remain from f076842. Warm-up and article loads stay serialized. The iOS DOM swap does not race UIKit's reset; fresh articles still begin at negative adjustedContentInset.top because ArticleWebView continues to extend under navigation chrome.
- ReaderHeaderPlacement is removed completely; ArticleWebView's original `reserve - offset` placement replaces it. It is not needed for either retained lifecycle fix.
- Kept ReaderBodyProbe and testBodyVisibleAcrossArticlesAndResume; removed its pinned-header argument and passed measured header height to the tracker. Adapted the retained pinned-frame test to require frame travel equal to document scroll distance and unchanged height.

## Remaining source differences from c75fbca

`git diff c75fbca HEAD -- clients/apple/Sources` is limited to six files:

1. ArticleHTML.swift: paint-only appearance variables/script, anchor-preserving measured height changes and body-relative reading-position coordinates.
2. ArticlesModel.swift: automatic foreground freshness avoids detail invalidation; explicit refresh still invalidates.
3. ArticleReaderView.swift: scene phase forwards lifecycle observations to ReaderWebHost; all header layout is original.
4. ReaderWebHost.swift: e550cb0 and f076842 lifecycle, position, serialized loading, visibility and recovery fixes described above.
5. ReaderRestoreProbe.swift: retained isolated resume fixture and counters for lifecycle checks.
6. ReaderBodyProbe.swift: retained isolated five-article visibility fixture, adapted to scrolling header.

No server, production, physical-device installation, credential migration or API-auth changes.

## Verification evidence

- Full Swift suite: 241 tests / 47 suites passed; `/tmp/restore-swift-final.log`.
- macOS arm64 Debug build, ad-hoc signed: passed; `/tmp/restore-mac.log`.
- Generic iOS Simulator Debug build, unsigned: passed; `/tmp/restore-ios-generic.log`.
- iOS Simulator build-for-testing, ad-hoc signed: passed; `/tmp/restore-ios-final.log`.
- Separate offscreen original/candidate frame runs: one test each passed; `/tmp/header-original-frames.log`, `/tmp/header-restored-frames.log`. Eight frames each in `/tmp/header-original-frames` and `/tmp/header-restored-frames`: mac and iPhone-width at top, down 1600, up 1450 (compact bar), back to top. Narrow-width images are pixel-identical; Mac full and compact native header regions are unchanged, with subpixel body differences from the retained fractional head-height script. Pixel comparison: `/tmp/header-image-fast.log`.
- An exploratory run enabled frame capture inside the full parallel suite; shared test-host interference caused failures. Verification uses a passing ordinary full suite and separate filtered frame runs.
- The initial iOS suite passed body visibility, live chat and live summary/image viewer; the two new compact-title queries failed. The original c75fbca binary with only the isolated fixture/test harness added reproduced the title failure (`/tmp/header-original-ui.xcresult`): iOS 27.2 elides its principal title to fit the action row on the 402pt iPhone 18 Pro. Tests check the compact action row instead; no product layout was changed to work around the system behavior.
- Initial lifecycle metrics: before and after home/activate and Notification Center were `[y=12000, mutations=2, restores=0]`. Five body fixtures had hidden=0, alpha=1, nonzero bounds and visible first paragraphs after switching and each home/activate; their mutation/restore counters did not change on resume. The inset reset yielded native y=-106 and first-paragraph nativeTop=236.5 (323.75 for the digest fixture).

Final simulator suite: **5 tests passed, zero failures** (289.779s), `/tmp/restore-ui-final.log`, `/tmp/restore-ui-final.xcresult`. Includes body visibility over five article switches/resumes, live chat, top/down/back-up header behavior, resume/Notification Center preservation, and live summary/image viewer. Final lifecycle run stayed at `[y=12000, mutations=1, restores=0]` across both transitions.

Reference iOS run: **1 test passed**, `/tmp/header-original-ui-final.log`, `/tmp/header-original-ui-final.xcresult`. Reference checkout is `/tmp/myrss-header-original-c75fbca`; only the DEBUG fixture and UI test harness were added from the candidate, with unavailable lifecycle counters replaced by zero. Its product header implementation remains c75fbca. Three original screenshots are `/tmp/header-original-ios-frames/header-{1-top,2-past-header,3-back-up}.png`, with matching candidate screenshots under `/tmp/header-restored-ios-frames`. All three have **zero changed pixels** in screenshot rows 150..<2400 (the entire article/header region, excluding the status clock and fixture counters); `/tmp/header-ios-region-compare.log`. The existing simulator app was restored to the candidate build afterward.

Remaining limitation: narrow iOS system toolbars can omit the compact principal title to fit actions, exactly as the reference does; the compact action row is shown after measured-header handover. Physical-device acceptance and installation belong to the coordinator. All simulator tests run without Simulator.app or foreground windows; Mac capture uses offscreen windows at (-20000,-20000).
