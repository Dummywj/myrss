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

    @Test func reportsOffsetWhileArticleScriptsAreBlocked() async throws {
        let handler = Handler()
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: ReaderChromeTracker.reporterScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        config.userContentController.add(handler, contentWorld: .defaultClient, name: "reader")
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 390, height: 600), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = web
        let body = String(repeating: "<p>段落内容，用来撑高页面。</p>", count: 200)
        web.loadHTMLString(ArticleHTML.document(body: body, fontSize: 17, dark: false,
                                                header: ReaderHeader(title: "标题", meta: "作者")), baseURL: nil)
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("document.querySelector('.art-title') !== null")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        _ = try? await web.callAsyncJavaScript("window.scrollTo(0, 300)", contentWorld: .defaultClient)
        for _ in 0..<50 where handler.reports.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        let report = try #require(handler.reports.last)
        #expect(report[0] == 300)
        #expect(report[1] > 300)
    }
}
#endif
