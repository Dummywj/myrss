#if os(macOS)
import AppKit
import SwiftUI
import WebKit
import Testing
@testable import MyRSSKit
@testable import MyRSSUI

@Suite("Mac reader header direction")
@MainActor
struct MacReaderHeaderDirectionTests {
    @Test func fullHeaderSlidesAndUsesDerivedTint() async throws {
        try await withSharedHost {
            for dark in [false, true] {
                let host = ReaderWebHost.isolatedForTests()
                let marker = "direction fixture \(dark)"
                let body = String(repeating: "<p>Reader lifecycle and \(marker).</p>", count: 120)
                let encoded = String(decoding: try JSONSerialization.data(withJSONObject: [body]), as: UTF8.self).dropFirst().dropLast()
                let raw = articleDetailJSON(id: "header-direction-\(dark)")
                    .replacingOccurrences(of: #""content_html": null"#, with: "\"content_html\": \(encoded)")
                    .replacingOccurrences(of: #""content_source": "none""#, with: #""content_source": "feed""#)
                let fixture = HTTPFixture { _ in (200, ["Content-Type": "application/json"], Data(raw.utf8)) }
                defer { fixture.close() }
                let articles = ArticlesModel(client: fixture.client)
                let library = LibraryModel(client: fixture.client)
                let hover = ReaderHeaderHover()
                let view = ArticleReaderView(id: "header-direction-\(dark)", articles: articles, library: library, headerHover: hover)
                    .environment(ConnectionModel(tokenStore: InMemoryTokenStore()))
                    .environment(\.colorScheme, dark ? .dark : .light)
                    .frame(width: 900, height: 700)
                let hosting = NSHostingView(rootView: view)
                hosting.frame = CGRect(x: 0, y: 0, width: 900, height: 700)
                let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                window.contentView = hosting
                window.displayIfNeeded()
                defer { window.contentView = nil; host.web.removeFromSuperview() }
                for _ in 0..<100 {
                    if (try? await host.web.evaluateJavaScript("document.body.innerText.includes('\(marker)')")) as? Bool == true { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                @MainActor func sample(_ y: Int) async throws -> NSColor {
                    _ = try await host.web.evaluateJavaScript("window.scrollTo(0,\(y));true")
                    try await Task.sleep(for: .milliseconds(450))
                    hosting.layoutSubtreeIfNeeded()
                    let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
                    hosting.cacheDisplay(in: hosting.bounds, to: rep)
                    let scale = Double(rep.pixelsWide) / 900
                    let color = rep.colorAt(x: Int(4 * scale), y: Int(8 * scale))!.usingColorSpace(.sRGB)!
                    print("HEADER_SAMPLE dark=\(dark) scroll=\(y) color=\(color) offset=\(host.scroll.offset)")
                    return color
                }
                @MainActor func matches(_ color: NSColor, hex: String) -> Bool {
                    // AppKit applies the display profile when caching SwiftUI layers. Render
                    // reference swatches through the same path instead of treating pixels as raw CSS RGB.
                    let swatch = NSHostingView(rootView: Color(hex: hex).frame(width: 32, height: 32))
                    swatch.frame = CGRect(x: 0, y: 0, width: 32, height: 32)
                    let referenceWindow = NSWindow(contentRect: swatch.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                    referenceWindow.setFrameOrigin(NSPoint(x: -20000, y: -20000))
                    referenceWindow.appearance = window.appearance
                    referenceWindow.contentView = swatch
                    referenceWindow.displayIfNeeded()
                    swatch.layoutSubtreeIfNeeded()
                    let rep = swatch.bitmapImageRepForCachingDisplay(in: swatch.bounds)!
                    swatch.cacheDisplay(in: swatch.bounds, to: rep)
                    let expected = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)!.usingColorSpace(.sRGB)!
                    referenceWindow.contentView = nil
                    return zip([color.redComponent, color.greenComponent, color.blueComponent],
                               [expected.redComponent, expected.greenComponent, expected.blueComponent]).allSatisfy { abs($0 - $1) < 0.015 }
                }
                let tint = ArticleHTML.readerHeaderBackground(dark: dark)
                let background = ArticleHTML.readerBackground(dark: dark)
                let webBackground = try await host.web.evaluateJavaScript("getComputedStyle(document.documentElement).getPropertyValue('--background').trim()", in: nil, contentWorld: .defaultClient) as? String
                #expect(webBackground == background)
                #expect(tint != background)
                #expect(matches(try await sample(0), hex: tint), "full header at top, dark=\(dark)")
                #expect(!matches(try await sample(1200), hex: tint), "header offscreen after downward scroll, dark=\(dark)")
                hover.update(true)
                #expect(matches(try await sample(1200), hex: tint), "hover reveals full header")
                hover.update(false)
                try await Task.sleep(for: .milliseconds(50))
                #expect(hover.isInside, "exit grace holds reveal")
                hover.update(true)
                try await Task.sleep(for: .milliseconds(180))
                #expect(hover.isInside, "reentry cancels pending exit")
                hover.update(false)
                #expect(!matches(try await sample(1200), hex: tint), "hover-only reveal hides after exit")
                #expect(!hover.isInside)
                #expect(matches(try await sample(1100), hex: tint), "full header after upward scroll, dark=\(dark)")
                print("MAC_HEADER_DIRECTION dark=\(dark) body=\(background) header=\(tint) top/down/up verified offscreen")
            }
        }
    }
}
#endif
