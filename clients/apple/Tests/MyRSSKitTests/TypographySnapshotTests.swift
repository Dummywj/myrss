#if os(macOS)
import AppKit
import WebKit
import Testing
@testable import MyRSSKit

/// Opt in with MYRSS_TYPO_SHOTS=/absolute/output/dir and MYRSS_TYPO_DATA=/absolute/dir with `<name>.json` article
/// details (or `<name>.html` bare bodies). Renders offscreen at iPhone and Mac widths in both appearances.
/// Images are fetched directly so the layout matches the app; nothing is captured from the desktop.
@Suite("Typography snapshots")
@MainActor
struct TypographySnapshotTests {
    final class ImageHandler: NSObject, WKURLSchemeHandler {
        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url,
                  let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value,
                  let remote = URL(string: raw) else { task.didFailWithError(URLError(.badURL)); return }
            var request = URLRequest(url: remote, timeoutInterval: 20)
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            nonisolated(unsafe) let task = task
            Task { @MainActor in
                do {
                    let (data, response) = try await URLSession.shared.data(for: request)
                    task.didReceive(URLResponse(url: url, mimeType: response.mimeType, expectedContentLength: data.count, textEncodingName: nil))
                    task.didReceive(data)
                    task.didFinish()
                } catch { task.didFailWithError(error) }
            }
        }
        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MYRSS_TYPO_SHOTS"] != nil))
    func matrix() async throws {
        let env = ProcessInfo.processInfo.environment
        let output = URL(fileURLWithPath: env["MYRSS_TYPO_SHOTS"]!)
        let data = URL(fileURLWithPath: env["MYRSS_TYPO_DATA"]!)
        let prefix = env["MYRSS_TYPO_PREFIX"] ?? "typo"
        let only = env["MYRSS_TYPO_ONLY"].flatMap { $0.isEmpty ? nil : $0.split(separator: ",").map(String.init) }
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let names = try FileManager.default.contentsOfDirectory(atPath: data.path).filter { $0.hasSuffix(".json") || $0.hasSuffix(".html") }.sorted()
        var report = ""
        let handler = ImageHandler()
        for file in names {
            let name = (file as NSString).deletingPathExtension
            if let only, !only.contains(name) { continue }
            let raw = try Data(contentsOf: data.appendingPathComponent(file))
            var title = name
            var body: String
            if file.hasSuffix(".json") {
                let detail = try JSONCoding.decoder().decode(ArticleDetail.self, from: raw)
                title = detail.article.title
                body = ArticleHTML.readerBody(html: ArticlePresentation.readerHTML(detail: detail, showTranslation: true) ?? "")
            } else {
                body = ArticleHTML.readerBody(html: String(decoding: raw, as: UTF8.self))
            }
            for width in [390, 720, 1100] {
                for dark in [false, true] {
                    let config = WKWebViewConfiguration()
                    config.setURLSchemeHandler(handler, forURLScheme: "myrss-image")
                    config.defaultWebpagePreferences.allowsContentJavaScript = false
                    config.websiteDataStore = .nonPersistent()
                    let web = WKWebView(frame: NSRect(x: 0, y: 0, width: width, height: 1000), configuration: config)
                    let window = NSWindow(contentRect: web.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
                    window.contentView = web
                    let doc = ArticleHTML.document(body: "<h1>\(ArticleHTML.escape(title))</h1>" + ArticleHTML.proxyImages(in: body, baseURL: nil), fontSize: 17, dark: dark)
                    web.loadHTMLString(doc, baseURL: nil)
                    for _ in 0..<100 {
                        if (try? await web.evaluateJavaScript("document.readyState === 'complete'")) as? Bool == true { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    _ = try await web.evaluateJavaScript("document.querySelectorAll('img').forEach(i => i.loading = 'eager'); true")
                    for _ in 0..<150 {
                        let pending = (try await web.evaluateJavaScript("Array.from(document.images).filter(i => !i.complete).length")) as? Int ?? 0
                        if pending == 0 { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    let js = """
                    (() => { const d = document.documentElement, b = document.body, r = b.getBoundingClientRect();
                      const bad = Array.from(document.querySelectorAll('body *')).filter(e => e.getBoundingClientRect().right > d.clientWidth + 1 && !e.closest('table,pre')).slice(0, 3).map(e => e.tagName + ':' + Math.round(e.getBoundingClientRect().right));
                      let last = null; for (const e of Array.from(b.querySelectorAll('*')).reverse()) { const q = e.getBoundingClientRect(); if (q.height > 0 && q.width > 0) { last = q; break; } }
                      const p = document.querySelector('p'); const fs = p ? getComputedStyle(p).fontSize : '';
                      return JSON.stringify({sw: d.scrollWidth, cw: d.clientWidth, h: d.scrollHeight, left: Math.round(r.left + parseFloat(getComputedStyle(b).paddingLeft)), right: Math.round(d.clientWidth - r.right + parseFloat(getComputedStyle(b).paddingRight)), tail: last ? Math.round(d.scrollHeight - last.bottom) : -1, fs, bad}); })()
                    """
                    let metrics = (try await web.evaluateJavaScript(js)) as? String ?? "?"
                    report += "\(name) w=\(width) \(dark ? "dark" : "light") \(metrics)\n"
                    let height = (try await web.evaluateJavaScript("document.documentElement.scrollHeight")) as? Double ?? 1000
                    let ch = CGFloat(height)
                    func shot(_ rect: NSRect, _ suffix: String) async throws {
                        web.frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: ch)
                        try await Task.sleep(for: .milliseconds(150))
                        let snapshot = WKSnapshotConfiguration()
                        snapshot.rect = rect
                        snapshot.afterScreenUpdates = true
                        let image = try await web.takeSnapshot(configuration: snapshot)
                        let png = NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!
                        try png.write(to: output.appendingPathComponent("\(prefix)-\(name)-\(width)-\(dark ? "dark" : "light")\(suffix).png"))
                    }
                    let top = min(ch, width < 600 ? 1500 : 1300)
                    try await shot(NSRect(x: 0, y: 0, width: CGFloat(width), height: top), "")
                    if width == 390 { try await shot(NSRect(x: 0, y: max(0, ch - 700), width: CGFloat(width), height: min(700, ch)), "-end") }
                    web.stopLoading()
                    window.contentView = nil
                }
            }
        }
        try report.write(to: output.appendingPathComponent("\(prefix)-metrics.txt"), atomically: true, encoding: .utf8)
        print(report)
    }
}
#endif
