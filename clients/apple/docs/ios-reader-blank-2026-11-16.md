# iOS reader blank-body regression

Base: bc9dbc3, including 37db154. Reproduced headlessly on iPhone 18 Pro / iOS 27.2 with XCUITest, without opening Simulator.app.

## Cause

`MainView.startServices` warms the shared WKWebView before it is mounted. Opening an article before that navigation finishes called `loadHTMLString` again. Both asynchronous policy callbacks consulted one shared `initialDocument` flag. The first callback consumed it; the current article's callback was canceled. The host had already hidden the web view pending restoration, and no matching `didFinish` arrived to reveal it.

The fixture regression failed on the base implementation with these consecutive trace events:

- `load-document`: warm-up, unmounted, zero bounds.
- `begin-presentation`, then `load-document`: article, hidden.
- `scene-active`: hidden=true, alpha=1, bounds=402×840, contentHeight=0, insetTop=106, nativeY=-106.
- `navigation-allowInitialDocument`, immediately followed by `navigation-cancel`.
- The body-visible expectation timed out after 15 seconds.

This explains why cached article and image downloads do not prove rendering, and why the existing resume regression passed: it bypassed library warm-up and explicitly simulated a pan, which also reveals the view.

## Change

While a template navigation is in flight, retain the latest requested content and width. Once that navigation finishes, apply that content, using the normal in-place body swap when the template matches. There are no overlapping initial navigations and no timer-based reveal or reload on resume. Process termination clears the queued load state before recovery. On iOS, unread article switches also reset the native offset to minus the reserved inset after WebKit commits body layout (two animation frames); this avoids covering the first paragraph with the header. The deferred reset is generation-checked and canceled by reader interaction, and never runs on resume.

`ReaderBodyProbe` uses the production ArticleWebView, representable, native header and shared WKWebView. It intentionally starts warm-up immediately before presenting the first reader, and recreates the representable on switches. Its XCUITest checks hidden/alpha/bounds, DOM text length, paragraph coordinates below the header and within the viewport, accessibility hit testing, and unchanged mutation/restore counters across real background/foreground cycles. Fixtures cover English, its Chinese body replacement, Chinese-only, an inline image, and a GitHub-shaped digest. No production credentials are needed for this regression.

The production-backed summary/image UI test also passed independently. A temporary local credential copy was used only in the simulator and removed after verification; no token appears in committed fixtures or reports.

Validation: `swift test --package-path clients/apple` passed 240 tests in 47 suites; the macOS Xcode Debug build passed. The full simulator UI suite has four tests: two fixture/lifecycle tests run without credentials, and two opt-in production tests skip without the live runner. The production summary/image test passed separately using the live runner.
