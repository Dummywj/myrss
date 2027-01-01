#if os(macOS)
import AppKit
import ImageIO
import MyRSSSharedUI
import Testing
import UniformTypeIdentifiers
@testable import MyRSSKit
@testable import MyRSSMacUI

@Suite("Standalone Mac image viewer", .serialized)
@MainActor
struct MacImageViewerTests {
    @Test func opensAndReusesStandaloneWindowForDifferentAspectRatios() async throws {
        let wide = try png(width: 1600, height: 900)
        let tall = try png(width: 800, height: 1000)
        let fixture = HTTPFixture { request in
            (200, ["Content-Type": "image/png"], request.url?.lastPathComponent == "wide.png" ? wide : tall)
        }
        defer { fixture.close() }
        _ = NSApplication.shared
        let viewer = MacImageViewer()
        defer { if viewer.window.isVisible { viewer.close() } }

        let sources = ["/api/v1/images/wide.png", "/api/v1/images/tall.png"]
        let gallery = try #require(ReaderImageGallery(message: ["index": 0, "source": sources[0], "sources": sources]))
        viewer.open(source: gallery.source, client: fixture.client, gallery: gallery)
        await viewer.loadTask?.value
        let window = viewer.window
        try #require(window.isVisible)
        #expect(window.sheetParent == nil)
        #expect(window.titleVisibility == .hidden)
        #expect(!window.titlebarAppearsTransparent)
        #expect(window.appearance?.bestMatch(from: [.darkAqua, .aqua]) == .aqua)
        #expect(window.backgroundColor == .white)
        #expect(window.styleMask.contains([.titled, .closable, .miniaturizable, .resizable]))
        expectFit(viewer, ratio: 16.0 / 9.0)
        if let screen = window.screen { #expect(screen.visibleFrame.insetBy(dx: 40, dy: 40).contains(window.frame)) }
        let center = NSPoint(x: window.frame.midX, y: window.frame.midY)

        viewer.step(by: 1)
        await viewer.loadTask?.value
        #expect(viewer.window === window)
        expectFit(viewer, ratio: 0.8)
        #expect(abs(window.frame.midX - center.x) <= 1)
        #expect(abs(window.frame.midY - center.y) <= 1)
        #expect(fixture.requests.count == 2)

        window.setContentSize(NSSize(width: 600, height: 400))
        window.contentView?.layoutSubtreeIfNeeded()
        let image = viewer.imageFrame
        #expect(abs(image.width / image.height - 0.8) < 0.02)
        #expect(abs(image.midX - 300) <= 1)
        #expect(abs(image.midY - 200) <= 1)
        let scrollView = try #require(window.contentView as? NSScrollView)
        #expect(scrollView.backgroundColor == .white)
        #expect(scrollView.horizontalScroller?.isHidden == true)
        #expect(scrollView.verticalScroller?.isHidden == true)

        let zoomPoint = NSPoint(x: image.midX, y: image.midY)
        #expect(viewer.magnification == 1)
        viewer.toggleZoom(at: zoomPoint, animated: false)
        #expect(viewer.magnification == 2.5)
        let canvas = try #require(scrollView.documentView)
        let menu = try #require(canvas.menu(for: mouseEvent(.rightMouseDown, at: zoomPoint, in: window)))
        #expect(menu.items.map(\.title) == ["拷贝图片", "存储图片…", "实际大小", "适应窗口"])
        #expect(menu.items.allSatisfy { $0.target === viewer && $0.action != nil })
        let origin = scrollView.contentView.bounds.origin
        canvas.mouseDown(with: try mouseEvent(.leftMouseDown, at: NSPoint(x: 300, y: 200), in: window))
        canvas.mouseDragged(with: try mouseEvent(.leftMouseDragged, at: NSPoint(x: 360, y: 230), in: window))
        canvas.mouseUp(with: try mouseEvent(.leftMouseUp, at: NSPoint(x: 360, y: 230), in: window))
        #expect(scrollView.contentView.bounds.origin.x < origin.x)
        #expect(scrollView.contentView.bounds.origin.y > origin.y)
        viewer.toggleZoom(at: zoomPoint, animated: false)
        #expect(viewer.magnification == 1)

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        viewer.copyImage(to: pasteboard)
        let copy = try #require(NSImage(pasteboard: pasteboard))
        #expect(copy.isValid)
        #expect(copy.representations.first?.pixelsWide == 800)
        #expect(copy.representations.first?.pixelsHigh == 1000)

        window.cancelOperation(nil)
        #expect(!window.isVisible)
        #expect(viewer.imageFrame.isEmpty)
        #expect(viewer.loadTask == nil)
    }

    @Test func showsWindowBeforeNetworkAndUsesDecodedCacheOnRepeat() async throws {
        let image = try png(width: 1200, height: 700)
        let fixture = HTTPFixture { _ in
            (200, ["Content-Type": "image/png"], image)
        }
        defer { fixture.close() }
        _ = NSApplication.shared
        let viewer = MacImageViewer()
        defer { if viewer.window.isVisible { viewer.close() } }

        _ = try await fixture.client.imageData(for: "/api/v1/images/cached.png")
        let requestsBeforeOpen = fixture.requests.count
        viewer.open(source: "/api/v1/images/cached.png", client: fixture.client)
        #expect(viewer.window.isVisible)
        await viewer.loadTask?.value
        #expect(fixture.requests.count == requestsBeforeOpen)
        #expect(!viewer.imageFrame.isEmpty)

        viewer.close()
        viewer.open(source: "/api/v1/images/cached.png", client: fixture.client)
        #expect(viewer.window.isVisible)
        #expect(!viewer.imageFrame.isEmpty)
        await viewer.loadTask?.value
        #expect(fixture.requests.count == requestsBeforeOpen)
    }

    private func expectFit(_ viewer: MacImageViewer, ratio: CGFloat) {
        viewer.window.contentView?.layoutSubtreeIfNeeded()
        let size = viewer.window.contentLayoutRect.size
        let image = viewer.imageFrame
        #expect(abs(size.width / size.height - ratio) < 0.02)
        #expect(abs(image.width - size.width) <= 1)
        #expect(abs(image.height - size.height) <= 1)
    }

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                        clickCount: 1, pressure: 1))
    }

    private func png(width: Int, height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(NSColor.systemBlue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(bytes, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return bytes as Data
    }
}
#endif
