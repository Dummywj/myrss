import Foundation
import Testing
@testable import MyRSSKit
#if os(macOS)
import AppKit
import WebKit
@testable import MyRSSMacUI
#endif

@Suite("Reader selection and TOC")
struct ReaderSelectionAndTOCTests {
    @Test func documentSelectionOverlayUsesDocumentCoordinates() {
        let html = ArticleHTML.document(body: "<p>测试文本</p>", fontSize: 17, theme: .sepia, fillsPane: true)
        #expect(html.contains("html[data-reader-selection] body { position: relative; }"))
        #expect(html.contains("position: absolute; top: var(--sel-top); left: var(--sel-left);"))
        #expect(html.contains("width: var(--sel-w); height: var(--sel-h);"))
        #expect(!html.contains("position: fixed;"))
    }

    @Test func tocActiveIndexTracksScrollAndBottomSnap() {
        let single = [ReaderTOCItem(index: 0, text: "唯一标题", top: 200)]
        #expect(ReaderTOC.activeIndex(items: [], scrollOffset: 0) == nil)
        #expect(ReaderTOC.activeIndex(items: single, scrollOffset: 0) == nil)

        let items = [
            ReaderTOCItem(index: 0, text: "引言", top: 220),
            ReaderTOCItem(index: 1, text: "核心架构", top: 900),
            ReaderTOCItem(index: 2, text: "AI 总结", top: 1850),
        ]
        // Above the first heading stays on the first section.
        #expect(ReaderTOC.activeIndex(items: items, scrollOffset: 0, maxScrollOffset: 1600) == 0)
        // Crossing second heading activates it.
        #expect(ReaderTOC.activeIndex(items: items, scrollOffset: 840, maxScrollOffset: 1600) == 1)
        // Scrolling to the bottom highlights the final section even if its top is below probe.
        #expect(ReaderTOC.activeIndex(items: items, scrollOffset: 1585, maxScrollOffset: 1600) == 2)
        // Non-scrollable document (maxScrollOffset == 0) stays on the first section rather than snapping to bottom.
        #expect(ReaderTOC.activeIndex(items: items, scrollOffset: 0, maxScrollOffset: 0) == 0)
    }

    @Test func tocParseEnforcesOwnerAndFiltersInvalidItems() {
        let message: [String: Any] = [
            "owner": "doc-1",
            "items": [
                ["index": 0, "text": "  第一章  ", "top": 120.5],
                ["index": 1, "text": "   ", "top": 300.0],
                ["index": 2, "text": "AI 总结", "top": 980.0],
            ],
        ]
        #expect(ReaderTOC.parse(message: message, expectedOwner: "doc-2") == nil)
        let parsed = ReaderTOC.parse(message: message, expectedOwner: "doc-1")
        #expect(parsed == [
            ReaderTOCItem(index: 0, text: "第一章", top: 120.5),
            ReaderTOCItem(index: 2, text: "AI 总结", top: 980.0),
        ])
    }

    @Test func tocRailItemsCapPreservesEndpointsAndActiveItem() {
        let many = (0..<90).map { ReaderTOCItem(index: $0, text: "节 \($0)", top: Double($0) * 100) }
        let capped = ReaderTOC.railItems(from: many, activeIndex: 43, maxTicks: 20)
        #expect(capped.count <= 21)
        #expect(capped.first?.index == 0)
        #expect(capped.last?.index == 89)
        #expect(capped.contains { $0.index == 43 })
    }

    #if os(macOS)
    @Test @MainActor func selectionUsesDocumentCoordinatesSkipsVerticalScrollAndFallsBackOnHugeSelection() async throws {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(
            source: ArticleHTML.selectionScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .defaultClient
        ))
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 500), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = web
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        let longCode = String(repeating: "const segment = 'horizontal_overflow_token'; ", count: 20)
        let paragraphs = (0..<140).map { "<p id=\"p\($0)\">第\($0)段正文内容，用于验证文档坐标系选区绘制与垂直滚动零重绘。</p>" }.joined()
        let body = "<pre id=\"code\"><code>\(longCode)</code></pre>" + paragraphs
        web.loadHTMLString(ArticleHTML.document(body: body, fontSize: 17, theme: .sepia, topInset: 80, fillsPane: true), baseURL: nil)

        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("document.getElementById('p139') !== null", in: nil, contentWorld: .defaultClient)) as? Bool == true {
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }

        // 1. Select p5 and wait for async selectionchange to paint document coordinates.
        _ = try await web.evaluateJavaScript("""
        (() => {
          const p = document.getElementById('p5');
          const text = p.firstChild;
          getSelection().setBaseAndExtent(text, 0, text, text.length);
          return true;
        })()
        """, in: nil, contentWorld: .defaultClient)
        for _ in 0..<60 {
            if (try? await web.evaluateJavaScript("document.documentElement.hasAttribute('data-reader-selection')", in: nil, contentWorld: .defaultClient)) as? Bool == true {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let initial = try #require(try await web.evaluateJavaScript("""
        (() => {
          const p = document.getElementById('p5');
          const root = document.documentElement;
          const bodyTop = document.body.getBoundingClientRect().top;
          const range = document.createRange();
          range.selectNodeContents(p.firstChild);
          const firstRectTop = range.getClientRects()[0].top - bodyTop;
          return [
            Number(root.hasAttribute('data-reader-selection')),
            parseFloat(root.style.getPropertyValue('--sel-top')),
            firstRectTop,
            parseFloat(root.style.getPropertyValue('--sel-h')),
            Number(getComputedStyle(document.body).position === 'relative'),
          ];
        })()
        """, in: nil, contentWorld: .defaultClient) as? [Double])
        #expect(initial[0] == 1)
        #expect(abs(initial[1] - initial[2]) <= 1)
        #expect(initial[3] > 10)
        #expect(initial[4] == 1)

        // 2. Vertical scrolling must NOT trigger repaint and must NOT drop data-reader-selection offscreen.
        let scrollCheck = try #require(try await web.callAsyncJavaScript("""
        const root = document.documentElement;
        let paints = 0;
        const origSet = CSSStyleDeclaration.prototype.setProperty;
        CSSStyleDeclaration.prototype.setProperty = function(name, value, priority) {
          if (this === root.style && name === '--reader-rects') paints++;
          return origSet.call(this, name, value, priority);
        };
        try {
          const beforeTop = root.style.getPropertyValue('--sel-top');
          window.scrollTo(0, 2600);
          document.dispatchEvent(new Event('scroll'));
          await new Promise((r) => setTimeout(r, 120));
          const offscreenHasAttr = Number(root.hasAttribute('data-reader-selection'));
          const offscreenTop = root.style.getPropertyValue('--sel-top');
          window.scrollTo(0, 0);
          document.dispatchEvent(new Event('scroll'));
          await new Promise((r) => setTimeout(r, 120));
          return [paints, offscreenHasAttr, Number(beforeTop === offscreenTop)];
        } finally {
          CSSStyleDeclaration.prototype.setProperty = origSet;
        }
        """, arguments: [:], in: nil, contentWorld: .defaultClient) as? [Int])
        #expect(scrollCheck[0] == 0, "Vertical scroll should not repaint selection")
        #expect(scrollCheck[1] == 1, "Selection attribute must persist when scrolled offscreen")
        #expect(scrollCheck[2] == 1, "Document-coordinate --sel-top must stay fixed across vertical scroll")

        // 3. Updating --head shifts document coordinates via border-box ResizeObserver.
        let beforeHead = try #require(try await web.evaluateJavaScript(
            "parseFloat(document.documentElement.style.getPropertyValue('--sel-top'))",
            in: nil, contentWorld: .defaultClient) as? Double)
        _ = try await web.evaluateJavaScript("document.documentElement.style.setProperty('--head', '200px'); true",
                                             in: nil, contentWorld: .defaultClient)
        var afterHead = beforeHead
        for _ in 0..<60 {
            if let current = try? await web.evaluateJavaScript(
                "parseFloat(document.documentElement.style.getPropertyValue('--sel-top'))",
                in: nil, contentWorld: .defaultClient) as? Double, abs(current - beforeHead) > 10 {
                afterHead = current
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(abs((afterHead - beforeHead) - 120) <= 2)

        // 4. Horizontal scroll inside <pre> DOES trigger selection repaint.
        _ = try await web.evaluateJavaScript("""
        (() => {
          const pre = document.getElementById('code');
          const text = pre.firstChild.firstChild;
          getSelection().setBaseAndExtent(text, 0, text, 60);
          return true;
        })()
        """, in: nil, contentWorld: .defaultClient)
        for _ in 0..<60 {
            if (try? await web.evaluateJavaScript(
                "document.documentElement.hasAttribute('data-reader-selection') && parseFloat(document.documentElement.style.getPropertyValue('--sel-top')) < \(afterHead)",
                in: nil, contentWorld: .defaultClient)) as? Bool == true {
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let codeScroll = try #require(try await web.callAsyncJavaScript("""
        const root = document.documentElement;
        const pre = document.getElementById('code');
        let paints = 0;
        const origSet = CSSStyleDeclaration.prototype.setProperty;
        CSSStyleDeclaration.prototype.setProperty = function(name, value, priority) {
          if (this === root.style && name === '--reader-rects') paints++;
          return origSet.call(this, name, value, priority);
        };
        try {
          pre.scrollLeft = 100;
          pre.dispatchEvent(new Event('scroll'));
          await new Promise((r) => setTimeout(r, 150));
          return paints;
        } finally {
          CSSStyleDeclaration.prototype.setProperty = origSet;
        }
        """, arguments: [:], in: nil, contentWorld: .defaultClient) as? Int)
        #expect(codeScroll > 0, "Horizontal scroll inside <pre> should repaint selection")

        // 5. Huge selection (>200 rects / >4000px) smoothly falls back to native ::selection.
        _ = try await web.evaluateJavaScript("getSelection().selectAllChildren(document.getElementById('content')); true",
                                             in: nil, contentWorld: .defaultClient)
        var fallbackCleared = false
        for _ in 0..<60 {
            if (try? await web.evaluateJavaScript("document.documentElement.hasAttribute('data-reader-selection')", in: nil, contentWorld: .defaultClient)) as? Bool == false {
                fallbackCleared = true
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(fallbackCleared)
    }

    @Test @MainActor func tocExtractsTopLevelHeadingsWithAISummaryAndNoDOMPollution() async throws {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(
            source: ReaderTOC.installScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true,
            in: .defaultClient
        ))
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 720, height: 500), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = web
        defer { window.contentView = nil }

        // Case 1: h2 + h3 + blank h2 + AI summary section.
        let htmlH2 = """
        <h2>第一节 背景</h2><p>内容一</p><h3>子标题不应入选</h3>
        <h2>   </h2>
        <h2>第二节 方案</h2><p>内容二</p>
        <section data-ai-summary="1"><h2>AI 总结</h2><h3>摘要小节</h3><p>总结内容</p></section>
        """
        let docH2 = ArticleHTML.document(body: htmlH2, fontSize: 17, theme: .original, topInset: 140, fillsPane: true)
            .replacingOccurrences(of: "<html ", with: "<html data-reader-owner=\"owner-h2\" ")
        web.loadHTMLString(docH2, baseURL: nil)
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("typeof window.myrssTOC?.collect === 'function'", in: nil, contentWorld: .defaultClient)) as? Bool == true {
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        let beforeDOM = try #require(try await web.evaluateJavaScript("document.body.innerHTML", in: nil, contentWorld: .defaultClient) as? String)
        let payloadH2 = try #require(try await web.evaluateJavaScript("window.myrssTOC.collect()", in: nil, contentWorld: .defaultClient))
        let afterDOM = try #require(try await web.evaluateJavaScript("document.body.innerHTML", in: nil, contentWorld: .defaultClient) as? String)
        #expect(beforeDOM == afterDOM, "TOC extraction must never mutate article DOM")

        let itemsH2 = try #require(ReaderTOC.parse(message: payloadH2, expectedOwner: "owner-h2"))
        #expect(itemsH2.map(\.text) == ["第一节 背景", "第二节 方案", "AI 总结"])
        #expect(itemsH2[0].top >= 140)
        #expect(itemsH2[0].top < itemsH2[1].top && itemsH2[1].top < itemsH2[2].top)

        // Case 2: Main body has only h1 (no h2), while AI summary has h2 -> must fall back to h1 for main body AND keep AI summary.
        let htmlH1 = """
        <h1>开篇</h1><p>正文一</p>
        <h1>结尾</h1><p>正文二</p>
        <section data-ai-summary="1"><h2>AI 总结</h2><p>总结</p></section>
        """
        _ = try await web.evaluateJavaScript(
            "document.documentElement.setAttribute('data-reader-owner','owner-h1');"
            + ArticleHTML.swapScript(bodyHTML: htmlH1, lead: nil, headHeight: 120),
            in: nil, contentWorld: .defaultClient
        )
        let payloadH1 = try #require(try await web.evaluateJavaScript("window.myrssTOC.collect()", in: nil, contentWorld: .defaultClient))
        let itemsH1 = try #require(ReaderTOC.parse(message: payloadH1, expectedOwner: "owner-h1"))
        #expect(itemsH1.map(\.text) == ["开篇", "结尾", "AI 总结"])
    }

    @Test @MainActor func hostTOCSyncsScrollJumpAndClearsAcrossArticles() async throws {
        try await withSharedHost {
            _ = NSApplication.shared
            let host = ReaderWebHost.isolatedForTests()
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 760, height: 500),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }

            let filler = String(repeating: "<p>用于拉长章节高度的测试段落文本内容。</p>", count: 25)
            let richHTML = """
            <h2>第一章 起步</h2>\(filler)
            <h2>第二章 深入</h2>\(filler)
            <h2>第三章 总结</h2>\(filler)
            """
            host.setHeadHeight(120)
            host.apply(ReaderWebContent(id: "toc-rich-\(UUID())", html: richHTML, lead: nil, embed: nil,
                                        baseURL: nil, fontSize: 17, theme: .original), paneWidth: 760)
            for _ in 0..<150 {
                if host.toc.items.count == 3 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(host.toc.isVisible)
            #expect(host.toc.items.map(\.text) == ["第一章 起步", "第二章 深入", "第三章 总结"])
            #expect(host.toc.activeIndex == 0)

            // Click jump to section 2 with 56pt clearance.
            let target = host.toc.items[1]
            host.scrollToTOCItem(target, clearance: 56, animated: false)
            for _ in 0..<150 {
                if host.toc.activeIndex == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let scrollY = (try? await host.web.evaluateJavaScript("window.scrollY")) as? Double ?? 0
            #expect(host.toc.activeIndex == 1, "scrollY=\(scrollY) hostOffset=\(host.scroll.offset) items=\(host.toc.items) target=\(target)")
            #expect(abs(scrollY - max(0, target.top - 56)) <= 4)

            // Switching to a short article (<2 headings) immediately clears TOC and stays hidden.
            host.apply(ReaderWebContent(id: "toc-short-\(UUID())", html: "<h2>唯一标题</h2><p>短文</p>",
                                        lead: nil, embed: nil, baseURL: nil, fontSize: 17, theme: .original), paneWidth: 760)
            #expect(host.toc.items.isEmpty)
            #expect(!host.toc.isVisible)
            for _ in 0..<100 {
                if host.toc.items.count == 1 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!host.toc.isVisible)
        }
    }

    @Test @MainActor func tocWheelGuardPreventsHeaderBridgeFromStealingWheelEvents() throws {
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 700, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        window.contentView = container
        defer { window.contentView = nil }

        let web = WKWebView(frame: container.bounds)
        let wheelView = ReaderHeaderWheelBridge.WheelView(frame: NSRect(x: 0, y: 200, width: 700, height: 200))
        wheelView.web = web
        let tocCard = NSView(frame: NSRect(x: 8, y: 120, width: 260, height: 260))
        container.addSubview(web)
        container.addSubview(wheelView)
        container.addSubview(tocCard)

        ReaderTOCWheelGuard.register(tocCard)
        defer { ReaderTOCWheelGuard.unregister(tocCard) }

        let pointInCard = NSPoint(x: 100, y: 260)
        #expect(ReaderTOCWheelGuard.contains(windowPoint: pointInCard, in: window))
        let cgEvent = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        cgEvent.location = CGPoint(x: pointInCard.x, y: screenHeight - pointInCard.y)
        let event = try #require(NSEvent(cgEvent: cgEvent))
        #expect(!wheelView.forwardWheel(event, in: window))
    }
    #endif
}
