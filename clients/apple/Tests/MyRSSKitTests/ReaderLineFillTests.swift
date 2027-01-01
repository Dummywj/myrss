#if os(macOS)
import AppKit
import WebKit
import Testing
@testable import MyRSSKit

/// Regression: on iPhone the Chinese body wrapped at ~75% of the column and left a wide empty strip on the right.
@Suite("Reader line fill")
@MainActor
struct ReaderLineFillTests {
    @Test func chineseLinesFillTheColumn() async throws {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/openai-zh-body", withExtension: "html"))
        let body = ArticleHTML.readerBody(html: try String(contentsOf: url, encoding: .utf8))
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 390, height: 1000), configuration: config)
        let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = web
        // Match the iPhone viewport even when macOS reserves a gutter for always-visible scrollbars.
        let html = ArticleHTML.document(body: body, fontSize: 17, dark: false)
            .replacingOccurrences(of: "</style>", with: "::-webkit-scrollbar { display: none; }</style>")
        web.loadHTMLString(html, baseURL: nil)
        for _ in 0..<100 {
            if (try? await web.evaluateJavaScript("document.querySelector('p') !== null")) as? Bool == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        // For each text block, group its client rects into lines; every line except the last must reach the column's right edge.
        let js = """
        (() => { const out = [];
          for (const block of document.querySelectorAll('p, li, blockquote')) {
            if (block.querySelector('p, li, blockquote, div')) continue;
            const box = block.getBoundingClientRect(), cs = getComputedStyle(block);
            const width = box.width - parseFloat(cs.paddingLeft) - parseFloat(cs.paddingRight);
            const range = document.createRange(); range.selectNodeContents(block);
            const lines = new Map();
            for (const r of range.getClientRects()) { if (r.width < 1) continue; const key = Math.round(r.top / 4);
              const l = lines.get(key) || { a: 1e9, b: -1e9 }; l.a = Math.min(l.a, r.left); l.b = Math.max(l.b, r.right); lines.set(key, l); }
            Array.from(lines.values()).slice(0, -1).forEach(l => out.push(Math.round((l.b - l.a) / width * 100) / 100));
          }
          return JSON.stringify({ bodyW: document.body.clientWidth, ratios: out }); })()
        """
        let raw = try #require(try await web.evaluateJavaScript(js) as? String)
        let result = try #require(try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
        #expect(result["bodyW"] as? Int == 390)
        let ratios = try #require(result["ratios"] as? [Double])
        #expect(ratios.count >= 4, "\(raw)")
        #expect(ratios.allSatisfy { $0 >= 0.95 }, "wrapped lines fall short of the column: \(raw)")
    }
}
#endif
