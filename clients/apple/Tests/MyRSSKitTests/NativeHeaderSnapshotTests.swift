#if os(macOS)
import AppKit
import SwiftUI
import WebKit
import Testing
@testable import MyRSSKit
import MyRSSSharedUI
@testable import MyRSSMacUI

/// Opt in with MYRSS_NATIVE_HEADER_SNAPSHOTS=/absolute/output/directory. Offscreen window, no desktop capture.
/// Hosts the real ArticleWebView; the header region must be pixel-identical before and after the body loads.
@Suite("Native header snapshots")
@MainActor
struct NativeHeaderSnapshotTests {
    private func png(_ view: NSView) -> (Data, NSBitmapImageRep) {
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return (rep.representation(using: .png, properties: [:])!, rep)
    }

    /// Web content via WebKit's own snapshot, header via the hosting view with the web view hidden, composited.
    private func composite(_ hosting: NSView, web: WKWebView, background: NSColor, includeWeb: Bool = true) async throws -> NSBitmapImageRep {
        let webImage = includeWeb ? try await web.takeSnapshot(configuration: WKSnapshotConfiguration()) : nil
        web.isHidden = true
        hosting.layoutSubtreeIfNeeded()
        let headerRep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds)!
        hosting.cacheDisplay(in: hosting.bounds, to: headerRep)
        web.isHidden = false
        let scale = Double(headerRep.pixelsWide) / hosting.bounds.width
        let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: headerRep.pixelsWide, pixelsHigh: headerRep.pixelsHigh, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        out.size = hosting.bounds.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        background.setFill(); NSRect(origin: .zero, size: out.size).fill()
        webImage?.draw(in: NSRect(origin: .zero, size: NSSize(width: Double(headerRep.pixelsWide) / scale, height: Double(headerRep.pixelsHigh) / scale)),
                      from: .zero, operation: .sourceOver, fraction: 1)
        NSImage(cgImage: headerRep.cgImage!, size: out.size).draw(in: NSRect(origin: .zero, size: out.size), from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        return out
    }

    private func crop(_ rep: NSBitmapImageRep, height: Int) -> Data {
        let cg = rep.cgImage!.cropping(to: CGRect(x: 0, y: 0, width: rep.pixelsWide, height: min(height, rep.pixelsHigh)))!
        return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["MYRSS_NATIVE_HEADER_SNAPSHOTS"] != nil))
    func headerIsIdenticalBeforeAndAfterLoad() async throws {
        let output = URL(fileURLWithPath: ProcessInfo.processInfo.environment["MYRSS_NATIVE_HEADER_SNAPSHOTS"]!)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let title = "【电网详解】拿了几个电网提前批的 offer 之后，我对国网和南网的投档逻辑有了新的理解"
        let body = "<p>国家电网和南方电网的提前批在今年有了明显变化，下面按流程逐项说明。</p>" + String(repeating: "<p>正文段落，用来占满页面并确认版心与标题对齐。</p>", count: 30)
        for (name, width, height) in [("mac-1100", 1100.0, 760.0), ("iphone", 390.0, 844.0)] {
            for dark in [false, true] {
                let host = ReaderWebHost.isolatedForTests()
                var headerLeading = -1.0
                let view = ArticleWebView(id: "snap-\(name)-\(dark)", html: body, lead: nil, embed: nil, baseURL: nil) { layout in
                    let _ = { headerLeading = layout.leading }()
                    ReaderHeaderView(model: .init(title: title, meta: "yuweijie · 电网面试", badge: nil, isRead: false, isStarred: false,
                                                  canOpen: true, translationLabel: "查看原文"),
                                     layout: layout, titleSize: 24)
                }
                .environment(ConnectionModel())
                .environment(\.colorScheme, dark ? .dark : .light)
                .frame(width: width, height: height)
                let hosting = NSHostingView(rootView: view)
                hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
                let window = NSWindow(contentRect: hosting.frame, styleMask: [.borderless], backing: .buffered, defer: false)
                window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
                window.contentView = hosting
                window.displayIfNeeded()
                // Before the body has loaded: the native header over an empty page, captured at the first layout.
                hosting.layoutSubtreeIfNeeded()
                let background = NSColor(srgbRed: dark ? 0x1c / 255 : 0xfb / 255, green: dark ? 0x1d / 255 : 0xfa / 255, blue: dark ? 0x21 / 255 : 0xf8 / 255, alpha: 1)
                let beforeRep = try await composite(hosting, web: host.web, background: background, includeWeb: false)
                try beforeRep.representation(using: .png, properties: [:])!
                    .write(to: output.appendingPathComponent("native-header-\(name)-\(dark ? "dark" : "light")-before.png"))
                var loaded = false
                for _ in 0..<150 {
                    if let ready = try? await host.web.evaluateJavaScript("document.body && document.body.innerText.indexOf('版心') >= 0"), ready as? Bool == true { loaded = true; break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                #expect(loaded)
                try await Task.sleep(for: .milliseconds(400))
                hosting.layoutSubtreeIfNeeded()
                let afterRep = try await composite(hosting, web: host.web, background: background)
                try afterRep.representation(using: .png, properties: [:])!
                    .write(to: output.appendingPathComponent("native-header-\(name)-\(dark ? "dark" : "light")-after.png"))
                // The header alone, again, now that the body is on screen.
                let afterHeader = try await composite(hosting, web: host.web, background: background, includeWeb: false)
                // Measure in the page: the body column must start where the native header starts, below it.
                let m = try await host.web.evaluateJavaScript("(function(){var p=document.querySelector('p').getBoundingClientRect();var b=document.body.getBoundingClientRect();var cs=getComputedStyle(document.body);return [p.left, p.top, window.innerWidth, parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--head')), b.left, b.width, parseFloat(cs.fontSize), parseFloat(cs.paddingLeft)]})()") as? [Double] ?? []
                print("MEASURE \(name) dark=\(dark) bodyLeft=\(m)")
                #expect(m.count == 8 && m[3] > 100, "head padding applied")
                if m.count == 8 {
                    let pixels = Int(m[3] * Double(beforeRep.pixelsWide) / width)
                    #expect(crop(beforeRep, height: pixels) == crop(afterHeader, height: pixels), "header region differs before/after load")
                }
                #expect(m.count == 8 && m[1] >= m[3], "body starts below header")
                #expect(m.count == 8 && abs(m[0] - headerLeading) < 0.6, "header and body share a left edge: \(headerLeading) vs \(m.first ?? -1)")
                window.contentView = nil
            }
        }
    }
}
#endif
