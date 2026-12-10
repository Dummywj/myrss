#if os(macOS)
import AppKit
import WebKit
import Testing
@testable import MyRSSKit

/// macOS has no public scroll view, so the reader learns the scroll offset from an injected script.
/// It must work with article JavaScript disabled and the document CSP in place.
@Suite("Reader scroll reporting")
@MainActor
struct ReaderScrollReportTests {
    final class Handler: NSObject, WKScriptMessageHandler {
        var reports: [[Double]] = []
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if let values = message.body as? [Double] { reports.append(values) }
        }
    }

    @Test func longArticleReportsOffsetsWithoutReadingLayoutOnScroll() async throws {
        let handler = Handler()
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        let instrument = """
        window.reads = {height: 0, rect: 0, scan: 0};
        const height = Object.getOwnPropertyDescriptor(Element.prototype, 'scrollHeight').get;
        Object.defineProperty(Element.prototype, 'scrollHeight', {
          get() { ++window.reads.height; return height.call(this); }
        });
        const rect = Element.prototype.getBoundingClientRect;
        Element.prototype.getBoundingClientRect = function() { ++window.reads.rect; return rect.call(this); };
        const scan = Document.prototype.querySelectorAll;
        Document.prototype.querySelectorAll = function(...args) { ++window.reads.scan; return scan.apply(this, args); };
        """
        config.userContentController.addUserScript(WKUserScript(source: instrument + "\n" + ReaderChromeTracker.reporterScript,
                                                               injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        config.userContentController.add(handler, contentWorld: .defaultClient, name: "reader")
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 390, height: 600), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = web
        let paragraph = String(repeating: "这是一段用来验证长篇研报滚动与回调频率的模拟正文。", count: 10)
        let body = (0..<240).map { index in
            let image = index < 216 && index.isMultiple(of: 4)
                ? #"<img src="data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7" style="aspect-ratio:1920/1080;width:1920px">"# : ""
            return "<p>\(paragraph)</p>\(image)"
        }.joined()
        web.loadHTMLString(ArticleHTML.document(body: body, fontSize: 17, dark: false), baseURL: nil)
        func run(_ script: String) async throws -> Any? {
            try await web.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
        }
        for _ in 0..<100 {
            if (try? await run("""
                window.reads?.height >= 2 && document.images.length === 54
                && Array.from(document.images).every(image => image.complete && image.naturalWidth > 0)
                """)) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        _ = try await run("window.scrollTo(0, 300); true")
        for _ in 0..<100 where handler.reports.isEmpty { try await Task.sleep(for: .milliseconds(30)) }
        let initial = try #require(handler.reports.last)
        #expect(initial[0] == 300)
        #expect(initial[1] > 30_000)
        let actualMax = try await web.evaluateJavaScript("document.documentElement.scrollHeight - window.innerHeight") as? Double
        #expect(initial[1] == actualMax)
        _ = try await run("window.reads = {height: 0, rect: 0, scan: 0}; true")
        handler.reports.removeAll()

        for offset in [400, 900, 2_500, 15_000, 14_000, 800, 300] {
            _ = try await run("""
                window.scrollTo(0, \(offset));
                for (let i = 0; i < 80; ++i) window.dispatchEvent(new Event('scroll'));
                true
                """)
            for _ in 0..<100 where handler.reports.last?.first != Double(offset) {
                try await Task.sleep(for: .milliseconds(30))
            }
            #expect(handler.reports.last?.first == Double(offset))
        }
        let layoutReads = try await run("[window.reads.height, window.reads.rect, window.reads.scan]") as? [Int]
        #expect(layoutReads == [0, 0, 0])
        #expect(handler.reports.count == 7)

        _ = try await run("document.querySelector('img').style.aspectRatio = '1/8'; true")
        for _ in 0..<100 {
            if (try? await run("window.reads.height > 0")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        _ = try await run("window.scrollTo(0, 301); true")
        for _ in 0..<100 where handler.reports.last?.first != 301 { try await Task.sleep(for: .milliseconds(30)) }
        let grown = try #require(handler.reports.last)
        #expect(grown[0] == 301)
        #expect(grown[1] > initial[1])
        #expect(grown[1] == (try await web.evaluateJavaScript("document.documentElement.scrollHeight - window.innerHeight") as? Double))

        // A body swap can restore an identical offset and document height under a new owner.
        let reportCount = handler.reports.count
        _ = try await run("""
            document.documentElement.setAttribute('data-reader-owner', 'next-article');
            window.dispatchEvent(new Event('scroll'));
            true
            """)
        for _ in 0..<100 where handler.reports.count == reportCount { try await Task.sleep(for: .milliseconds(30)) }
        #expect(handler.reports.count == reportCount + 1)
        #expect(handler.reports.last == grown)
    }
}
#endif
