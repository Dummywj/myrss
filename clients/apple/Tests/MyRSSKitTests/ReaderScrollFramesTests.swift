#if os(macOS)
import AppKit
import SwiftUI
import WebKit
import Testing
@testable import MyRSSKit
@testable import MyRSSMacUI

/// Opt in with MYRSS_FIX_FRAMES=/absolute/output/directory. Offscreen window; renders the real ArticleReaderView.
@Suite("Reader scroll frames")
@MainActor
struct ReaderScrollFramesTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MYRSS_FIX_FRAMES"] != nil))
    func topDownUp() async throws {
        try await withSharedHost { try await captureFrames() }
    }

    private func captureFrames() async throws {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MYRSS_FIX_FRAMES"]!)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let title = "这是一个非常非常长的标题，用来确认紧凑栏只显示单行并在末尾截断，而完整标题只在文章顶部出现"
        let paragraphs = (1...80).map { "<p>第\($0)段：用来占满页面并确认滚动时头部的显示与隐藏。国家电网和南方电网的提前批在今年有了明显变化。</p>" }.joined()
        let detail = articleDetailJSON(id: "frames").replacingOccurrences(of: "\"测试文章\"", with: "\"\(title)\"")
            .replacingOccurrences(of: #""content_html": null"#, with: "\"content_html\": \(String(decoding: try JSONSerialization.data(withJSONObject: [paragraphs], options: .fragmentsAllowed), as: UTF8.self).dropFirst().dropLast())")
            .replacingOccurrences(of: #""content_source": "none""#, with: #""content_source": "feed""#)
        let fixture = HTTPFixture { _ in (200, ["Content-Type": "application/json"], Data(detail.utf8)) }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        let library = LibraryModel(client: fixture.client)
        let only = ProcessInfo.processInfo.environment["MYRSS_FIX_SIZE"]
        for (name, width, height) in [("mac", 1000.0, 760.0), ("iphone-width", 390.0, 844.0)] where only == nil || only == name {
            let host = ReaderWebHost.isolatedForTests()
            let view = ArticleReaderView(id: "frames", articles: articles, library: library)
                .environment(ConnectionModel())
                .frame(width: width, height: height)
            let hosting = NSHostingView(rootView: view)
            hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
            let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            window.contentView = hosting
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(500))
            for _ in 0..<100 {
                if let r = try? await host.web.evaluateJavaScript("document.body && document.body.innerText.indexOf('第80段') >= 0"), r as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            func frame(_ label: String, y: Int) async throws {
                _ = try await host.web.evaluateJavaScript("window.scrollTo(0,\(y));true")
                let deadline = ContinuousClock.now + .seconds(3)
                while abs(host.scroll.offset - Double(y)) >= 1, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(20))
                }
                #expect(abs(host.scroll.offset - Double(y)) < 1)
                hosting.layoutSubtreeIfNeeded()
                let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
                hosting.cacheDisplay(in: hosting.bounds, to: rep)
                try rep.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent("fix-header-\(name)-\(label).png"))
                print("FRAMES \(name) \(label) y=\(y) offset=\(host.scroll.offset)")
            }
            try await frame("1-top", y: 0)
            try await frame("2-scrolled-down", y: 1600)
            try await frame("3-scrolled-up", y: 1450)
            try await frame("4-back-at-top", y: 0)
            window.contentView = nil
            host.web.removeFromSuperview()
            try await Task.sleep(for: .milliseconds(300))
        }
    }
}
#endif
