#if os(macOS)
import AppKit
import WebKit
import Testing
@testable import MyRSSKit
@testable import MyRSSUI

@Suite("Annotation rendering", .serialized)
@MainActor
struct AnnotationRenderingTests {
    @Test func clientWorldMarksPreserveBodyTextAndDisappearInOriginal() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.shared
            let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
            host.web.frame = window.contentView!.bounds
            window.contentView!.addSubview(host.web)
            defer { host.web.removeFromSuperview() }
            defer { host.annotationEnabled = false; host.annotations = []; host.updateAnnotations() }
            var annotation = try JSONCoding.decoder().decode(Annotation.self, from: Data(AnnotationsTests.item.utf8))
            annotation.anchor = .init(quote: "总结😀", start: 999, end: 1002)
            host.annotationEnabled = true
            host.annotations = [annotation]
            host.apply(.init(id: "annotation-render", html: "<p>中文正文</p><section><h2>Haiku 总结😀</h2><p>结论</p></section>", lead: "不属于正文", baseURL: nil, fontSize: 17, dark: true), paneWidth: 700)
            try await ReadingPositionRestoreTests.waitFor(host, "Haiku 总结😀")
            host.updateAnnotations()
            let before = try await host.web.evaluateJavaScript("document.getElementById('content').textContent", in: nil, contentWorld: .defaultClient) as? String
            #expect(before == "中文正文Haiku 总结😀结论")
            let marks = try await host.web.evaluateJavaScript("document.getElementById('myrss-annotation-layer').children.length", in: nil, contentWorld: .defaultClient) as? Int
            #expect((marks ?? 0) > 0)
            // The reader's body * max-width rule must not collapse the overlay's children.
            let width = try await host.web.evaluateJavaScript("document.getElementById('myrss-annotation-layer').firstElementChild.getBoundingClientRect().width", in: nil, contentWorld: .defaultClient) as? Double
            #expect((width ?? 0) > 0)
            host.annotationEnabled = false; host.updateAnnotations()
            let after = try await host.web.evaluateJavaScript("document.getElementById('content').textContent", in: nil, contentWorld: .defaultClient) as? String
            let hidden = try await host.web.evaluateJavaScript("document.getElementById('myrss-annotation-layer').children.length", in: nil, contentWorld: .defaultClient) as? Int
            #expect(after == before)
            #expect(hidden == 0)
        }
    }
}
#endif
