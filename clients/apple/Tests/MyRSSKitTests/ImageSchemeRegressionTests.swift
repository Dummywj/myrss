#if os(macOS)
import AppKit
import WebKit
import Testing
@testable import MyRSSKit
@testable import MyRSSMacUI

/// Regression: after the shared web view was introduced, the `myrss-image` handler was registered on the
/// configuration after the `WKWebView` existed. WebKit copies the configuration at creation, so every
/// article image failed and showed the broken-image placeholder.
@Suite("Reader image scheme")
@MainActor
struct ImageSchemeRegressionTests {
    static func png() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    @Test(arguments: ["", "/myrss"]) func serverImagesLoadThroughTheSharedWebView(prefix: String) async throws {
        try await withSharedHost {
            let png = Self.png()
            let fixture = HTTPFixture { request in
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
                return (200, ["Content-Type": "image/png"], png)
            }
            defer { fixture.close() }
            let host = ReaderWebHost.isolatedForTests()
            host.client = APIClient(endpoint: try ServerEndpoint(parsing: "https://120.26.210.200" + prefix), token: "test-token", session: fixture.session)
            defer { host.client = nil }
            let first = prefix.isEmpty ? "abc123.png" : "abc-prefix.png"
            let html = "<p>x</p><img src='/api/v1/images/\(first)'><img src='\(prefix)/api/v1/images/def456.png'>"
            host.apply(ReaderWebContent(id: "image-scheme", html: html, lead: nil, embed: nil, baseURL: URL(string: "https://article.test/post"), fontSize: 17, theme: .original),
                       paneWidth: 700)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }
            var loaded = 0
            for _ in 0..<100 {
                _ = try? await host.web.evaluateJavaScript("document.querySelectorAll('img').forEach(i => i.loading = 'eager'); true")
                loaded = (try? await host.web.evaluateJavaScript("Array.from(document.images).filter(i => i.complete && i.naturalWidth > 0).length")) as? Int ?? 0
                if loaded == 2 { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(loaded == 2, "images decoded by WebKit")
            #expect(fixture.requests.contains { $0.url?.path == prefix + "/api/v1/images/" + first && $0.url?.query == "w=1440" })
            #expect(!fixture.requests.contains { $0.url?.query == "w=480" })
        }
    }
}
#endif
