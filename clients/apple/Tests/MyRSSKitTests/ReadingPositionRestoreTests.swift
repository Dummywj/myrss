#if os(macOS)
import AppKit
import SwiftUI
import WebKit
import Testing
@testable import MyRSSKit
import MyRSSSharedUI
@testable import MyRSSMacUI

/// Hosts the real shared `WKWebView` in an offscreen window and drives it the way the reader does.
@Suite("Reading position restore", .serialized)
@MainActor
struct ReadingPositionRestoreTests {
    static func content(_ id: String, images: Bool = false) -> ReaderWebContent {
        let image = images ? #"<img src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7" width="600" height="300" data-w="600" data-h="300">"# : ""
        let body = (1...120).map { "<p>\(id) 第\($0)段：用来占满页面并确认阅读位置可以恢复。国家电网和南方电网的提前批在今年有了明显变化。</p>" + ($0 % 20 == 0 ? image : "") }.joined()
        return ReaderWebContent(id: id, html: body, lead: nil, embed: nil, baseURL: nil, fontSize: 17, theme: .original)
    }

    static func eval(_ host: ReaderWebHost, _ script: String) async -> Double {
        (try? await host.web.evaluateJavaScript(script)) .flatMap { ($0 as? NSNumber)?.doubleValue } ?? -1
    }

    static func waitFor(_ host: ReaderWebHost, _ marker: String) async throws {
        for _ in 0..<100 {
            if let r = try? await host.web.evaluateJavaScript("document.body && document.body.innerText.indexOf('\(marker)') >= 0"), r as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }


    /// Scroll to `target` and wait for the debounced save. A scroll before the reader has taken ownership of the
    /// offset is not saved by design, so on a loaded machine the scroll is repeated until a save lands.
    static func scrollAndWaitForSave(_ host: ReaderWebHost, _ store: ReadingPositionStore, id: String, target: Double) async throws {
        for attempt in 0..<6 {
            _ = try await host.web.evaluateJavaScript("window.scrollTo(0,\(Int(target) + attempt % 2));true")
            try await Task.sleep(for: .milliseconds(1200))
            if (await store.position(for: id)?.fraction ?? 0) > 0.5 { return }
        }
    }

    @Test func fullHeaderFrameFollowsDocumentScrolling() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let content = Self.content("scrolling")
            var headerFrame = CGRect.zero
            let view = ArticleWebView(id: content.id, html: content.html, baseURL: nil) { layout in
                ReaderHeaderView(model: .init(title: "Scrolling full title", meta: "Source · Author", isRead: false,
                                              isStarred: false, canOpen: true), layout: layout, titleSize: 24)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { headerFrame = $0 }
            }.environment(ConnectionModel()).frame(width: 1000, height: 700)
            let hosting = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = hosting
            window.displayIfNeeded()
            defer { window.contentView = nil; host.web.removeFromSuperview() }
            try await Self.waitFor(host, "scrolling 第120段")
            try await Task.sleep(for: .milliseconds(500))
            let initial = headerFrame
            #expect(initial.height > 80)
            let offscreen = host.headHeight.rounded(.up) + 1
            for y in [1600, 1450, 30, 0] {
                let expectedTravel = min(Double(y), offscreen)
                // Offscreen WebKit can throttle its frame callback while other suites are drawing.
                let deadline = ContinuousClock.now + .seconds(3)
                repeat {
                    if await Self.eval(host, "window.scrollY") != Double(y) {
                        _ = try await host.web.evaluateJavaScript("window.scrollTo(0,\(y));true")
                    }
                    hosting.layoutSubtreeIfNeeded()
                    if host.scroll.offset == Double(y), abs(abs(headerFrame.minY - initial.minY) - expectedTravel) < 1 { break }
                    try await Task.sleep(for: .milliseconds(20))
                } while ContinuousClock.now < deadline
                #expect(await Self.eval(host, "window.scrollY") == Double(y))
                #expect(host.scroll.offset == Double(y))
                #expect(abs(abs(headerFrame.minY - initial.minY) - expectedTravel) < 1)
                #expect(headerFrame.height == initial.height)
            }
        }
    }

    @Test func resizeAnchorsOnceAndYieldsToManualScrollAndArticleChanges() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 650, height: 450),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            window.displayIfNeeded()
            defer { host.web.removeFromSuperview() }
            let id = "resize-anchor-\(UUID())"
            host.apply(Self.content(id))
            try await Self.waitFor(host, "\(id) 第120段")
            for _ in 0..<100 where host.web.isHidden { try await Task.sleep(for: .milliseconds(15)) }

            @MainActor func js(_ script: String) async throws -> Any? {
                try await host.web.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
            }
            _ = try await js("""
                window.anchorCalls = [0, 0];
                ['capture', 'restore'].forEach((name, i) => {
                  const original = myrssResizeAnchor[name];
                  myrssResizeAnchor[name] = (...args) => { ++anchorCalls[i]; original(...args); };
                });
                window.paragraph = document.querySelectorAll('#content p')[60];
                window.scrollTo(0, paragraph.getBoundingClientRect().top + scrollY - 12);
                true
                """)
            let originalTop = try #require(try await js("paragraph.getBoundingClientRect().top") as? Double)
            let mutations = host.documentMutationCount
            @MainActor func resize(_ widths: [Int]) {
                for width in widths { host.web.setFrameSize(NSSize(width: width, height: 450)) }
            }
            @MainActor func waitForRestoreCount(_ count: Int) async throws {
                for _ in 0..<100 {
                    if try await js("anchorCalls[1]") as? Int == count { return }
                    try await Task.sleep(for: .milliseconds(15))
                }
                Issue.record("Resize transaction did not settle")
            }
            resize([820, 900, 1100])
            try await waitForRestoreCount(1)
            let resizedTop = try #require(try await js("paragraph.getBoundingClientRect().top") as? Double)
            #expect(abs(resizedTop - originalTop) <= 2)
            #expect(try await js("anchorCalls") as? [Int] == [1, 1])
            #expect(host.documentMutationCount == mutations)

            resize([1000, 870])
            _ = try await js("dispatchEvent(new WheelEvent('wheel')); window.scrollTo(0, 400); true")
            try await waitForRestoreCount(2)
            #expect(try await js("scrollY") as? Double == 400)
            #expect(try await js("anchorCalls") as? [Int] == [2, 2])

            let nextID = "after-resize-\(UUID())"
            resize([1000, 1050])
            host.apply(Self.content(nextID))
            try await Self.waitFor(host, "\(nextID) 第120段")
            try await waitForRestoreCount(3)
            #expect(try await js("scrollY") as? Double == 0)
        }
    }

    @Test func liveAppearancePreservesCaretAndSelection() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let scripts = host.web.configuration.userContentController.userScripts
            #expect(scripts.filter { $0.source == ArticleHTML.selectionScript }.count == 1)
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 850, height: 650),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }
            var content = Self.content("resize")
            host.setHeadHeight(150)
            host.apply(content, paneWidth: 850)
            try await Self.waitFor(host, "resize 第120段")
            try await Task.sleep(for: .milliseconds(500))
            host.readerBeganScrolling()
            let mutations = host.documentMutationCount
            let y = await Self.eval(host, """
                window.scrollTo(0,2200);
                window.anchor = document.caretRangeFromPoint(innerWidth / 2,16);
                const text = anchor.startContainer;
                getSelection().setBaseAndExtent(text, 0, text, text.length);
                window.selectedText = getSelection().toString();
                anchor.getBoundingClientRect().top
                """)
            content.fontSize = 24
            content.theme = .black
            host.apply(content, paneWidth: 850)
            host.setHeadHeight(225)
            let after = await Self.eval(host, "anchor.getBoundingClientRect().top")
            #expect(abs(after - y) <= 1.5)
            #expect(await Self.eval(host, "window.scrollY") > 2000)
            #expect(await Self.eval(host, "Number(selectedText.length > 0 && getSelection().toString() === selectedText)") == 1)
            let painted = "Number(document.documentElement.hasAttribute('data-reader-selection'))"
            for _ in 0..<40 {
                if await Self.eval(host, painted) == 1 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            #expect(await Self.eval(host, painted) == 1)
            #expect(await Self.eval(host, "parseFloat(getComputedStyle(document.body).fontSize)") > 24)
            #expect(await Self.eval(host, "Number(getComputedStyle(document.body).backgroundColor === 'rgb(0, 0, 0)')") == 1)
            #expect(host.documentMutationCount == mutations)
        }
    }

    @Test func sceneTransitionsPreserveLiveDocumentAndHeaderResizePreservesContent() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }
            host.setHeadHeight(180)
            host.apply(Self.content("resume"), paneWidth: 700)
            try await Self.waitFor(host, "resume 第120段")
            try await Task.sleep(for: .milliseconds(600))
            host.readerBeganScrolling()
            _ = try await host.web.evaluateJavaScript("window.scrollTo(0,2000);true")
            let mutations = host.documentMutationCount
            var darkContent = Self.content("resume")
            darkContent.theme = .charcoal
            host.apply(darkContent, paneWidth: 700)
            host.apply(Self.content("resume"), paneWidth: 700)
            let restores = host.restoreApplyCount
            for background in [false, true] {
                host.sceneChanged(active: false, background: background)
                host.sceneChanged(active: true)
                NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
                try await Task.sleep(for: .milliseconds(400))
                #expect(abs(await Self.eval(host, "window.scrollY") - 2000) <= 1)
                #expect(host.documentMutationCount == mutations)
                #expect(host.restoreApplyCount == restores)
            }
            let blockTop = await Self.eval(host, "document.querySelectorAll('p')[20].getBoundingClientRect().top")
            host.setHeadHeight(260)
            try await Task.sleep(for: .milliseconds(200))
            #expect(abs(await Self.eval(host, "document.querySelectorAll('p')[20].getBoundingClientRect().top") - blockTop) <= 1)
            // A dead content process reloads once, restoring before revealing the document.
            await ReaderPositionLifecycle.saveBeforeTermination()
            host.webViewWebContentProcessDidTerminate(host.web)
            #expect(host.web.isHidden)
            try await Self.waitFor(host, "resume 第120段")
            try await Task.sleep(for: .milliseconds(600))
            #expect(!host.web.isHidden)
            #expect(host.documentMutationCount == mutations + 1)
            #expect(host.restoreApplyCount == restores + 1)
            #expect(abs(await Self.eval(host, "window.scrollY") - 2080) <= 1)
        }
    }

    @Test func coldLaunchDetachedViewportRestoresOnFirstOpen() async throws {
        try await withSharedHost {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-cold-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let store = ReadingPositionStore(fileURL: file)
            let host = ReaderWebHost.shared
            host.positions = store
            let content = Self.content("cold-launch")
            let saved = ReadingPosition(fraction: 0.6, blockIndex: 60, blockOffset: 0, blockCount: 120, contentLength: 0, savedAt: Date())
            await store.save(saved, for: content.id)
            host.web.removeFromSuperview()
            host.web.frame = .zero
            host.warmUp(dark: false)
            host.apply(content, paneWidth: 700)
            try await Task.sleep(for: .milliseconds(300))
            #expect(host.web.isHidden)
            #expect(await store.position(for: content.id) == saved)
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            let restoresBeforeResize = host.restoreApplyCount
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            for width in 990...1000 {
                host.web.setFrameSize(NSSize(width: width, height: 700))
            }
            window.displayIfNeeded()
            try await Self.waitFor(host, "cold-launch 第120段")
            for _ in 0..<30 {
                if (await store.position(for: content.id)?.contentLength ?? 0) > 0 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            let maxY = await Self.eval(host, "document.documentElement.scrollHeight - window.innerHeight")
            #expect(await Self.eval(host, "window.scrollY") > maxY * 0.45)
            let durable = try #require(await store.position(for: content.id))
            #expect(durable.fraction > 0.4)
            #expect(durable.contentLength > 0)
            #expect(host.restoreApplyCount == restoresBeforeResize + 1)
            host.web.removeFromSuperview()
        }
    }

    @Test func emptyBodyRestoreUnhidesWithoutOverwritingSavedPosition() async throws {
        try await withSharedHost {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-empty-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let store = ReadingPositionStore(fileURL: file)
            let host = ReaderWebHost.shared
            host.client = nil
            host.positions = store
            let content = ReaderWebContent(id: "empty-body", html: "", lead: nil, embed: nil, baseURL: nil, fontSize: 17, theme: .original)
            let saved = ReadingPosition(fraction: 0.6, blockIndex: 4, blockOffset: 0, blockCount: 8,
                                         contentLength: 1200, savedAt: Date())
            await store.save(saved, for: content.id)
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }
            host.apply(content, paneWidth: 700)
            try await Task.sleep(for: .milliseconds(900))
            #expect(!host.web.isHidden)
            #expect(await store.position(for: content.id) == saved)
        }
    }

    @Test func deferredLayoutRestoreRetriesAfterViewportAppears() async throws {
        try await withSharedHost {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-layout-retry-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let store = ReadingPositionStore(fileURL: file)
            let host = ReaderWebHost.shared
            host.client = nil
            host.positions = store
            let content = Self.content("layout-retry")
            let saved = ReadingPosition(fraction: 0.6, blockIndex: 60, blockOffset: 0, blockCount: 120,
                                         contentLength: 0, savedAt: Date())
            await store.save(saved, for: content.id)
            host.web.removeFromSuperview()
            host.web.frame = .zero
            host.warmUp(dark: false)
            host.apply(content, paneWidth: 700)
            try await Task.sleep(for: .milliseconds(250))
            #expect(host.web.isHidden)
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            window.displayIfNeeded()
            host.viewportDidResize()
            try await Self.waitFor(host, "layout-retry 第120段")
            try await Task.sleep(for: .milliseconds(500))
            #expect(!host.web.isHidden)
            #expect(await Self.eval(host, "window.scrollY") > 0)
            let finalPosition = await store.position(for: content.id)
            #expect(finalPosition == saved || (finalPosition?.fraction ?? 0) > 0.4)
            host.web.removeFromSuperview()
        }
    }

    @Test(arguments: [false, true])
    func bottomPositionSurvivesReopening(warmStore: Bool) async throws {
        try await withSharedHost {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-bottom-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let host = ReaderWebHost.isolatedForTests()
            host.positions = ReadingPositionStore(fileURL: file)
            host.setHeadHeight(180)
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 700),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            let view = try #require(window.contentView)
            host.web.frame = view.bounds
            view.addSubview(host.web)
            window.displayIfNeeded()
            defer { host.web.removeFromSuperview() }

            let content = Self.content("bottom-\(UUID().uuidString)")
            let bottom = "document.documentElement.scrollHeight - window.innerHeight"
            host.apply(content)
            try await Self.waitFor(host, "\(content.id) 第120段")
            for _ in 0..<100 where host.web.isHidden { try await Task.sleep(for: .milliseconds(15)) }
            try #require(!host.web.isHidden)
            let originalBottom = await Self.eval(host, bottom)
            try #require(originalBottom > 2000)
            _ = try await host.web.evaluateJavaScript("window.scrollTo(0, \(bottom)); true")
            try #require(abs(await Self.eval(host, "window.scrollY") - originalBottom) <= 1)
            await withCheckedContinuation { continuation in
                host.flushPosition { continuation.resume() }
            }

            host.apply(Self.content("away-\(UUID().uuidString)"))
            let reopened = ReadingPositionStore(fileURL: file)
            let readerStore = warmStore ? reopened : ReadingPositionStore(fileURL: file)
            let saved = try #require(await reopened.position(for: content.id))
            #expect(saved.fraction == 1)
            host.positions = readerStore
            host.web.frame.size.height = 460
            host.apply(content)
            try await Self.waitFor(host, "\(content.id) 第120段")
            for _ in 0..<100 where host.web.isHidden { try await Task.sleep(for: .milliseconds(15)) }
            #expect(!host.web.isHidden)
            let newBottom = await Self.eval(host, bottom)
            #expect(newBottom > originalBottom + 100)
            let restored = await Self.eval(host, "window.scrollY")
            #expect(abs(restored - newBottom) <= 1)
        }
    }

    @Test func positionSurvivesSwitchingArticles() async throws {
        try await withSharedHost {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let store = ReadingPositionStore(fileURL: file)
            let host = ReaderWebHost.shared
            host.client = nil
            host.positions = store
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }

            host.apply(Self.content("a", images: true), paneWidth: 700)
            try await Self.waitFor(host, "a 第120段")
            try await Task.sleep(for: .milliseconds(600))
            let maxY = await Self.eval(host, "document.documentElement.scrollHeight - window.innerHeight")
            #expect(maxY > 2000)
            let target = (maxY * 0.6).rounded()
            try await Self.scrollAndWaitForSave(host, store, id: "a", target: target)
            let saved = await store.position(for: "a")
            print("RESTORE saved=\(String(describing: saved)) target=\(target)")
            #expect((saved?.fraction ?? 0) > 0.5)

            host.apply(Self.content("b"), paneWidth: 700)
            try await Self.waitFor(host, "b 第120段")
            try await Task.sleep(for: .milliseconds(300))
            #expect(await Self.eval(host, "window.scrollY") == 0)

            host.apply(Self.content("a", images: true), paneWidth: 700)
            try await Self.waitFor(host, "a 第120段")
            try await Task.sleep(for: .milliseconds(2500))   // restore retries and late images
            let y = await Self.eval(host, "window.scrollY")
            let blockHeight = await Self.eval(host, "document.querySelector('p').getBoundingClientRect().height")
            print("RESTORE y=\(y) target=\(target) block=\(blockHeight)")
            #expect(abs(y - target) <= max(blockHeight, 40))
        }
    }

    /// The app opens an article from the disk cache and applies the revalidated body moments later.
    @Test func positionSurvivesCacheThenNetworkRefresh() async throws {
        try await withSharedHost {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let store = ReadingPositionStore(fileURL: file)
            let host = ReaderWebHost.shared
            host.client = nil
            host.positions = store
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }

            host.apply(Self.content("c"), paneWidth: 700)
            try await Self.waitFor(host, "c 第120段")
            try await Task.sleep(for: .milliseconds(600))
            let maxY = await Self.eval(host, "document.documentElement.scrollHeight - window.innerHeight")
            let target = (maxY * 0.6).rounded()
            try await Self.scrollAndWaitForSave(host, store, id: "c", target: target)
            #expect((await store.position(for: "c")?.fraction ?? 0) > 0.5)

            host.apply(Self.content("d"), paneWidth: 700)
            try await Self.waitFor(host, "d 第120段")
            // Reopen c: cached body first, then the same article with a changed body (e.g. a trailing paragraph).
            host.apply(Self.content("c"), paneWidth: 700)
            var refreshed = Self.content("c")
            refreshed.html += "<p>c 更新</p>"
            host.apply(refreshed, paneWidth: 700)
            try await Self.waitFor(host, "c 更新")
            try await Task.sleep(for: .milliseconds(2500))
            let y = await Self.eval(host, "window.scrollY")
            print("REFRESH y=\(y) target=\(target) saved=\(String(describing: await store.position(for: "c")?.fraction))")
            #expect(abs(y - target) <= 70)
            // Leaving the article must not overwrite the saved spot.
            host.flushPosition()
            try await Task.sleep(for: .milliseconds(300))
            #expect((await store.position(for: "c")?.fraction ?? 0) > 0.5)
        }
    }
    @Test func detachedViewportCannotOverwriteVisiblePosition() async throws {
        try await withSharedHost {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let store = ReadingPositionStore(fileURL: file)
            let host = ReaderWebHost.shared
            host.client = nil
            host.positions = store
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }
            host.apply(Self.content("detach-a"), paneWidth: 700)
            try await Self.waitFor(host, "detach-a 第120段")
            try await Task.sleep(for: .milliseconds(600))
            let maxY = await Self.eval(host, "document.documentElement.scrollHeight - window.innerHeight")
            try await Self.scrollAndWaitForSave(host, store, id: "detach-a", target: (maxY * 0.6).rounded())
            let saved = try #require(await store.position(for: "detach-a"))
            for frame in [NSRect.zero, NSRect(x: 0, y: 0, width: 0, height: 700)] {
                host.web.frame = frame
                try await Task.sleep(for: .milliseconds(150))
                #expect(await Self.eval(host, "window.innerHeight == 0 || window.innerWidth == 0 ? 1 : 0") == 1)
                host.flushPosition()
                try await Task.sleep(for: .milliseconds(200))
                let after = try #require(await store.position(for: "detach-a"))
                #expect(after == saved)
            }
            host.web.frame = window.contentView!.bounds
            _ = try await host.web.evaluateJavaScript("window.__testOwner=document.documentElement.getAttribute('data-reader-owner');document.documentElement.setAttribute('data-reader-owner','foreign-generation');true")
            await ReaderPositionLifecycle.saveBeforeTermination()
            #expect(await store.position(for: "detach-a") == saved)
            _ = try await host.web.evaluateJavaScript("document.documentElement.setAttribute('data-reader-owner',window.__testOwner);window.scrollTo(0,1000);true")
            await ReaderPositionLifecycle.saveBeforeTermination()
            let durable = try #require(await ReadingPositionStore(fileURL: file).position(for: "detach-a"))
            #expect(abs(durable.fraction - 1000 / maxY) < 0.002)
        }
    }

    /// A reopened article can first expose a summary/cache body, then receive the full detail.
    /// The full detail is real captured article HTML; only the provisional body is synthetic.
    @Test func provisionalBodyCannotEraseFullArticlePosition() async throws {
        try await withSharedHost {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("positions-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: file) }
            let store = ReadingPositionStore(fileURL: file)
            let host = ReaderWebHost.shared
            host.client = nil
            host.positions = store
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }
            let detail = try ee35Detail()
            var full = Self.content(detail.article.id)
            full.html = try #require(ArticlePresentation.readerHTML(detail: detail))
            host.apply(full, paneWidth: 700)
            try await Self.waitFor(host, "Wow, things have changed.")
            try await Task.sleep(for: .milliseconds(600))
            let maxY = await Self.eval(host, "document.documentElement.scrollHeight - window.innerHeight")
            try await Self.scrollAndWaitForSave(host, store, id: full.id, target: (maxY * 0.6).rounded())
            let saved = try #require(await store.position(for: full.id))
            host.apply(Self.content("other-article"), paneWidth: 700)
            try await Self.waitFor(host, "other-article 第120段")
            var provisional = full
            provisional.html = "<p>暂时显示摘要，等待完整正文加载。</p>"
            host.apply(provisional, paneWidth: 700)
            try await Self.waitFor(host, "暂时显示摘要")
            try await Task.sleep(for: .milliseconds(1800))
            #expect(await store.position(for: full.id)?.contentLength == saved.contentLength)
            #expect(abs((await store.position(for: full.id)?.fraction ?? 0) - saved.fraction) < 0.001)
            host.apply(full, paneWidth: 700)
            try await Self.waitFor(host, "Wow, things have changed.")
            try await Task.sleep(for: .milliseconds(1800))
            let restored = await Self.eval(host, "window.scrollY")
            print("PROVISIONAL id=\(full.id) savedLength=\(saved.contentLength) target=\(maxY * 0.6) restored=\(restored)")
            #expect(abs(restored - maxY * 0.6) < 100)
        }
    }

}
#endif
