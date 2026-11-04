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
        let detail = try ee35Detail()
        let html = ArticleHTML.readerBody(html: detail.contentHtml!, blocks: detail.translation!.blocks)
        let loader = SnapshotImages()
        for dark in [false, true] {
            let config = WKWebViewConfiguration()
            config.setURLSchemeHandler(loader, forURLScheme: "myrss-image")
            config.defaultWebpagePreferences.allowsContentJavaScript = false
            config.websiteDataStore = .nonPersistent()
            let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 1400), configuration: config)
            let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            window.contentView = web
            let document = ArticleHTML.document(body: ArticleHTML.proxyImages(in: html), fontSize: 17, dark: dark)
            web.loadHTMLString(document, baseURL: nil)
            var ready = false
            for _ in 0..<200 {
                if let result = try? await web.evaluateJavaScript("document.readyState === 'complete' && document.querySelectorAll('p.tr').length === 128"), result as? Bool == true { ready = true; break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(ready)
            // Force all lazy images to load for deterministic evidence, even below the viewport.
            _ = try await web.evaluateJavaScript("document.querySelectorAll('img').forEach(i => i.loading = 'eager'); true")
            var loaded = 0
            for _ in 0..<300 {
                loaded = (try await web.evaluateJavaScript("Array.from(document.images).filter(i => i.complete && i.naturalWidth > 0).length")) as? Int ?? 0
                if loaded == 18 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(loaded == 18)
            let margin = try await web.evaluateJavaScript("parseFloat(getComputedStyle(document.querySelector('p[data-block-index]')).marginBottom)") as? Double ?? 0
            #expect(margin > 15)
            let footerSize = try await web.evaluateJavaScript("parseFloat(getComputedStyle(document.querySelector('.hn-meta')).fontSize)") as? Double ?? 100
            #expect(footerSize < 14)
            for footer in [false, true] {
                _ = try await web.evaluateJavaScript(footer ? "window.scrollTo(0, document.body.scrollHeight); true" : "window.scrollTo(0, 0); true")
                try await Task.sleep(for: .milliseconds(200))
                let snapshot = WKSnapshotConfiguration()
                snapshot.afterScreenUpdates = false
                let image = try await web.takeSnapshot(configuration: snapshot)
                let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
                let data = bitmap.representation(using: .png, properties: [:])!
                try data.write(to: output.appendingPathComponent("ee35-\(dark ? "dark" : "light")\(footer ? "-footer" : "").png"))
            }
            web.stopLoading()
            window.contentView = nil
        }
    }
}

@MainActor
private final class SnapshotImages: NSObject, WKURLSchemeHandler {
    // All fixture images are public ordinary hosts: this path must not need a credential.
    private let client = APIClient(endpoint: try! ServerEndpoint(parsing: "https://snapshot.invalid"), token: "unused-snapshot-token")
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        let key = ObjectIdentifier(task)
        tasks[key] = Task {
            defer { tasks[key] = nil }
            do {
                let url = task.request.url!
                let source = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.first { $0.name == "url" }!.value!
                let (data, mime) = try await client.imageData(for: source)
                guard !Task.isCancelled else { return }
                task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
            } catch {
                if !Task.isCancelled { task.didFailWithError(error) }
            }
        }
    }
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        tasks.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }
}
#endif
