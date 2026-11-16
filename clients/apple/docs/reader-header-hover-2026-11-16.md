# Shared directional reader header and macOS hover reveal

Supersedes the pinned macOS header behavior documented in READER_HEADER_VALIDATION.md. The full native header now uses ReaderChromeTracker on both platforms: down hides, up reveals, the top 24 points always reveal, and overscroll is clamped. Visibility changes retain the existing 0.2-second ease-in-out transition and respect Reduce Motion.

On macOS, a continuous hover observer on the reader pane reveals the header when the pointer enters its top 24-point strip. The tracker holds it visible while the pointer is within the revealed header. Leaving resets directional travel without hiding it; a subsequent downward scroll must cross the threshold again. No hit-testing overlay is added over the web view, so article clicks and scrolling use the existing native targets.

The header tint comes from ArticleHTML.readerBackground, the same palette used by document generation and appearanceScript. Light blends 4% toward black (#fbfaf8 → #f1f0ee); dark blends 6% toward white (#1c1d21 → #2a2b2e), rounded to eight-bit channels. Both platforms use the tint and a half-point, half-opacity system-separator bottom hairline. Header text styles and document/header reserved space are unchanged.

Regression coverage:

- Hover tracker test: reveal, hold during scrolling, leave without hiding, a fresh downward threshold, upward reveal, and reset.
- Numeric tint test in both appearances, including the web appearanceScript palette source.
- Offscreen NSHostingView/NSWindow test of the actual ArticleReaderView: at scroll offsets 0/1200/1100, the header/background/header pixels appear in the top strip, in both appearances. Color references are rendered through the same AppKit capture path to account for display-profile conversion; no window is ordered onscreen.
- The iOS body-visibility regression still covers warm-up, five body variants, representable replacement, and background/foreground cycles. The separate resume regression includes Notification Center, directional header behavior, and unchanged document/restore counters.

Validation uses the full Swift package suite, macOS Xcode Debug build, and full iOS simulator UI suite. The simulator suite runs two fixture/lifecycle tests and skips two opt-in live tests without credentials. The production-backed summary/image UI test passed separately during blank-body investigation; no physical iPhone was modified.

Final results: 243 Swift tests in 49 suites passed; macOS Debug build passed; iOS simulator suite passed (4 tests, 2 expected live-test skips, 0 failures). The offscreen test confirmed both light and dark top/down/up states. Simulator credentials copied for the earlier live verification were deleted; the user's original credentials were preserved.

## Hover exit refinement

Hover-only reveals now close on pointer exit after a cancellable 150 ms grace, using the same transition and Reduce Motion handling. Headers already visible at the article top or from scrolling up stay visible on exit. Upward scrolling through the threshold while hovering promotes a temporary reveal to scroll-visible; scrolling down while hovering keeps the header visible. Leaving the pane/window uses the same exit path. The offscreen reader test now includes reveal, brief exit/reentry, and final exit/hide in both appearances; tracker tests cover visibility provenance. Full Swift validation passes 245 tests in 49 suites.
