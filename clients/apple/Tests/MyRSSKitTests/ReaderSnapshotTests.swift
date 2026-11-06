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
            let dimensions = try await web.evaluateJavaScript("[document.querySelector('img').getBoundingClientRect().width, document.body.clientWidth - 56, document.querySelector('figcaption').getBoundingClientRect().width]") as? [Double] ?? []
            #expect(dimensions.count == 3)
            if dimensions.count == 3 {
                #expect(abs(dimensions[0] / dimensions[1] - 0.75) < 0.01)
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

#if os(macOS)
/// Opt in with MYRSS_ACTION_ROW_SNAPSHOTS=/absolute/output/directory. Offscreen, no desktop capture.
@Suite("Action row snapshots")
@MainActor
struct ActionRowSnapshotTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MYRSS_ACTION_ROW_SNAPSHOTS"] != nil))
    func rowUnderMeta() async throws {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MYRSS_ACTION_ROW_SNAPSHOTS"]!)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let header = ReaderHeader(title: "D2D China: Fun With Official Statistics", meta: "Digits to Dollars · D2D Newsletter",
                                  actions: ReaderActions(canOpen: true, translationLabel: "查看原文"))
        let body = "<p>China's official statistics are a rich source of puzzles, and this week's data release is no exception.</p>"
            + "<p>让阅读更从容：正文紧跟在操作行之后，标题、来源与操作左对齐。</p>"
        for (name, width, height) in [("mac-1100", 1100.0, 420.0), ("iphone", 390.0, 520.0)] {
            for dark in [false, true] {
                let config = WKWebViewConfiguration()
                config.defaultWebpagePreferences.allowsContentJavaScript = false
                config.websiteDataStore = .nonPersistent()
                let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: height), configuration: config)
                let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
                window.contentView = web
                web.loadHTMLString(ArticleHTML.document(body: body, fontSize: 17, dark: dark, header: header), baseURL: nil)
                for _ in 0..<100 {
                    if (try? await web.evaluateJavaScript("document.querySelector('.art-actions') !== null")) as? Bool == true { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                // Read and starred states: second light shot shows the toggled icons.
                let states = dark ? [(0, 0)] : [(0, 0), (1, 1)]
                for (read, star) in states {
                    _ = try await web.evaluateJavaScript(ReaderActionState(isRead: read == 1, isStarred: star == 1).script + " true")
                    try await Task.sleep(for: .milliseconds(150))
                    let image = try await web.takeSnapshot(configuration: WKSnapshotConfiguration())
                    let data = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
                    let suffix = read == 1 ? "-read-starred" : ""
                    try data.write(to: output.appendingPathComponent("action-row-\(name)-\(dark ? "dark" : "light")\(suffix).png"))
                }
                web.stopLoading(); window.contentView = nil
            }
        }
    }
}
#endif
