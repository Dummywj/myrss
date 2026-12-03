#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import MyRSSKit
import MyRSSSharedUI
@testable import MyRSSMacUI

@Suite("Reader header selection")
@MainActor
struct ReaderHeaderSelectionTests {
    @Test func titleAndMetadataOfferCopyAndPassWheelInputToWebKit() async throws {
        try await withSharedHost {
            _ = NSApplication.shared
            let host = ReaderWebHost.isolatedForTests()
            let model = ReaderHeaderView.Model(title: "Selectable reader title", meta: "Author · Source", badge: "Fixture",
                                               isRead: false, isStarred: false, canOpen: true, translationLabel: "查看原文")
            let html = String(repeating: "<p>Scrollable body fixture</p>", count: 100)
            let hosting = NSHostingView(rootView: ArticleWebView(id: "header-selection-\(UUID())", html: html, baseURL: nil) { layout in
                ReaderHeaderView(model: model, layout: layout, titleSize: 24)
            }.environment(ConnectionModel()).frame(width: 700, height: 400))
            let window = NSWindow(contentRect: .init(x: -20000, y: -20000, width: 700, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = hosting
            defer { window.contentView = nil }
            window.displayIfNeeded()
            try await waitFor("scrollable fixture loads") {
                (try? await host.web.evaluateJavaScript("document.documentElement.scrollHeight > 1200")) as? Bool == true
                    && !host.web.isHidden && host.headHeight > 0
            }
            hosting.layoutSubtreeIfNeeded()

            let views = descendants(of: hosting)
            let bridge = try #require(views.compactMap { $0 as? ReaderHeaderWheelBridge.WheelView }.first)
            for text in [model.title, model.meta] {
                // Check the actual AppKit hit target and its selection, without depending on
                // SwiftUI's private view class or writing to the system pasteboard.
                let selectable = try #require(views.first { $0.accessibilityValue() as? String == text && $0.acceptsFirstResponder })
                let center = NSPoint(x: selectable.bounds.midX, y: selectable.bounds.midY)
                let point = selectable.convert(center, to: nil)
                let parent = try #require(hosting.superview)
                #expect(hosting.hitTest(parent.convert(point, from: nil)) === selectable)
                #expect(window.makeFirstResponder(selectable))
                selectable.selectAll(nil)
                #expect(selectable.accessibilitySelectedText() == text)

                let rightClick = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                let copy = #selector(NSText.copy(_:))
                #expect(selectable.responds(to: copy))
                let menu = try #require(selectable.menu(for: rightClick))
                #expect(menu.items.contains { $0.action == copy })

                // A CGEvent built in an offscreen test is windowless. Supply its target
                // window explicitly and exercise the same routing used by the local monitor.
                let wheel = try wheelEvent(at: point)
                #expect(bridge.forwardWheel(wheel, in: window))
                // The WebKit process may still be committing its scrollable tree after load.
                // Retry the input only while the window is still at the top.
                for _ in 0..<10 where host.scroll.offset == 0 {
                    try await Task.sleep(for: .milliseconds(100))
                    if host.scroll.offset == 0 { _ = bridge.forwardWheel(wheel, in: window) }
                }
                try await waitFor("wheel over \(text) scrolls the underlying document") {
                    let y = (try? await host.web.evaluateJavaScript("window.scrollY")) as? Double ?? 0
                    return y > host.headHeight && host.scroll.offset > host.headHeight
                }
                try await waitFor("scrolled header leaves the viewport") {
                    hosting.layoutSubtreeIfNeeded()
                    let headerFrame = bridge.convert(bridge.bounds, to: nil)
                    let viewport = host.web.convert(host.web.bounds, to: nil)
                    return !headerFrame.intersects(viewport)
                }

                let intercepted = bridge.forwardWheel(wheel, in: window)
                #expect(!intercepted, "The hidden header yields to normal WebKit hit testing")
                #expect(hosting.hitTest(parent.convert(point, from: nil)) !== selectable)

                _ = try await host.web.evaluateJavaScript("window.scrollTo(0,0); true")
                try await waitFor("reader returns to the top") { host.scroll.offset == 0 }
                try await waitFor("header hit testing returns to the top") {
                    hosting.layoutSubtreeIfNeeded()
                    return hosting.hitTest(parent.convert(point, from: nil)) === selectable
                }
            }
        }
    }

    private func descendants(of view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private func wheelEvent(at point: NSPoint) throws -> NSEvent {
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1,
                                         wheel1: -5, wheel2: 0, wheel3: 0))
        let screenHeight = NSScreen.screens.first?.frame.height ?? 0
        event.location = CGPoint(x: point.x, y: screenHeight - point.y)
        return try #require(NSEvent(cgEvent: event))
    }

    private func waitFor(_ description: String, until predicate: () async -> Bool) async throws {
        for _ in 0..<150 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(await predicate(), Comment(rawValue: description))
    }
}
#endif
