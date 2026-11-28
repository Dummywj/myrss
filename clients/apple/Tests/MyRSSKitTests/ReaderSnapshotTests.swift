#if os(macOS)
import AppKit
import WebKit
import Testing
@testable import MyRSSKit

/// Opt in with MYRSS_READER_SNAPSHOTS=/absolute/output/directory. No desktop capture.
@Suite("Offscreen reader snapshots")
@MainActor
struct ReaderSnapshotTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MYRSS_READER_SNAPSHOTS"] != nil))
    func lightAndDark() async throws {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MYRSS_READER_SNAPSHOTS"]!)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let detail = try chineseDetail()
        let html = ArticleHTML.readerBody(html: ArticlePresentation.readerHTML(detail: detail, showTranslation: true)!)
        for dark in [false, true] {
            let config = WKWebViewConfiguration()
            config.defaultWebpagePreferences.allowsContentJavaScript = false
            config.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 1400), configuration: config)
            let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            window.contentView = web
            let document = ArticleHTML.document(body: "<h1>\(ArticleHTML.escape(detail.article.title))</h1>" + html, fontSize: 17, dark: dark)
            web.loadHTMLString(document, baseURL: nil)
            var ready = false
            for _ in 0..<200 {
                if let result = try? await web.evaluateJavaScript("document.readyState === 'complete' && document.querySelectorAll('figure').length === 1"), result as? Bool == true { ready = true; break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(ready)
            // Force all lazy images to load for deterministic evidence, even below the viewport.
            _ = try await web.evaluateJavaScript("document.querySelectorAll('img').forEach(i => i.loading = 'eager'); true")
            var loaded = 0
            for _ in 0..<300 {
                loaded = (try await web.evaluateJavaScript("Array.from(document.images).filter(i => i.complete && i.naturalWidth > 0).length")) as? Int ?? 0
                if loaded == 1 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(loaded == 1)
            let dimensions = try await web.evaluateJavaScript("[document.querySelector('img').getBoundingClientRect().width, document.body.clientWidth - 2 * parseFloat(getComputedStyle(document.body).paddingLeft), document.querySelector('figcaption').getBoundingClientRect().width]") as? [Double] ?? []
            #expect(dimensions.count == 3)
            if dimensions.count == 3 {
                #expect(abs(dimensions[0] / dimensions[1] - 0.80) < 0.01)
                #expect(abs(dimensions[0] - dimensions[2]) < 1)
            }
            let text = try await web.evaluateJavaScript("document.body.innerText") as? String ?? ""
            #expect(text.contains("让阅读更从容"))
            #expect(!text.contains("Original English"))
            let snapshot = WKSnapshotConfiguration()
            snapshot.afterScreenUpdates = false
            let image = try await web.takeSnapshot(configuration: snapshot)
            let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
            let data = bitmap.representation(using: .png, properties: [:])!
            try data.write(to: output.appendingPathComponent("zh-\(dark ? "dark" : "light").png"))
            web.stopLoading()
            window.contentView = nil
        }
    }
}

#endif
