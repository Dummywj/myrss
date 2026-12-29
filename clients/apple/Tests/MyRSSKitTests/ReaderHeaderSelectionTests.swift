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
    @Test func translatedBylineGrowsAtNarrowWidths() {
        let meta = "B站稍后再看 · 静夜星火 · 2026-12-29 21:01"
        func height(width: Double, translationModel: String?) -> CGFloat {
            let model = ReaderHeaderView.Model(title: "Reader title", meta: meta, badge: "视频",
                                               isRead: false, isStarred: false, canOpen: true)
            let layout = ReaderLayout(viewportWidth: width, fontSize: 17)
            return NSHostingView(rootView: ReaderHeaderView(model: model, layout: layout, titleSize: 24,
                                                            translationModel: translationModel)).fittingSize.height
        }
        let translationModel = "DeepSeek V4.1 Flash with a long model name for narrow reader columns"
        let narrowIncrease = height(width: 300, translationModel: translationModel) - height(width: 300, translationModel: nil)
        let wideIncrease = height(width: 700, translationModel: translationModel) - height(width: 700, translationModel: nil)
        #expect(narrowIncrease > 10)
        #expect(wideIncrease < 1)
    }

    @Test func titleAndMetadataOfferCopyAndPassWheelInputToWebKit() async throws {
        try await withSharedHost {
            _ = NSApplication.shared
            let host = ReaderWebHost.isolatedForTests()
            let model = ReaderHeaderView.Model(title: "Selectable reader title", meta: "Source · Author", badge: "Fixture",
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
#elseif os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import MyRSSKit
import MyRSSSharedUI
@testable import MyRSSiOSUI

@Suite("Reader header selection")
@MainActor
struct ReaderHeaderSelectionTests {
    @Test func titleAndBylineAreSelectableAndShareWebScrollPanRecognizer() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let longTitle = "Selectable iPad reader title that wraps across multiple lines without clipping or truncation in the reading column"
            let meta = "Source Feed · Author Name · 2026-12-25"
            let model = ReaderHeaderView.Model(
                title: longTitle,
                meta: meta,
                badge: "Fixture",
                isRead: false,
                isStarred: false,
                canOpen: true,
                translationLabel: "查看原文"
            )
            let html = String(repeating: "<p>Scrollable body fixture paragraph for iOS header selection tests.</p>", count: 80)
            let rootView = ArticleWebView(id: "ios-header-selection-\(UUID())", html: html, baseURL: nil) { layout in
                ReaderHeaderView(model: model, layout: layout, titleSize: 24)
            }
            .environment(ConnectionModel())
            .readerAppearance(.sepia, size: 17)

            let hosting = UIHostingController(rootView: rootView)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 744, height: 1000))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
            }
            window.layoutIfNeeded()

            try await waitFor("iOS scrollable fixture loads") {
                (try? await host.web.evaluateJavaScript("document.documentElement.scrollHeight > 1200")) as? Bool == true
                    && !host.web.isHidden && host.headHeight > 0
            }
            window.layoutIfNeeded()

            let allViews = descendants(of: window)
            let container = try #require(allViews.compactMap { $0 as? ReaderWebContainerView }.first)
            let textViews = allViews.compactMap { $0 as? SelectableHeaderTextView }
            let titleView = try #require(textViews.first { $0.accessibilityIdentifier == "readerHeaderTitle" })
            let bylineView = try #require(textViews.first { $0.accessibilityIdentifier == "readerHeaderByline" })

            // Verify unified AppThemePalette tokens on the selectable header text views (sepia light theme).
            let sepiaPalette = ReaderTheme.sepia.palette
            let titleColor = try #require(titleView.attributedText?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
            let bylineColor = try #require(bylineView.attributedText?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
            #expect(colorsMatch(titleColor, UIColor(Color(hex: sepiaPalette.primaryText))))
            #expect(colorsMatch(bylineColor, UIColor(Color(hex: sepiaPalette.secondaryText))))
            #expect(colorsMatch(titleView.tintColor, UIColor(Color(hex: sepiaPalette.accent))))
            #expect(colorsMatch(bylineView.tintColor, UIColor(Color(hex: sepiaPalette.accent))))
            #expect(titleView.overrideUserInterfaceStyle == .light)
            #expect(bylineView.overrideUserInterfaceStyle == .light)

            // Both title and byline must be read-only selectable UITextViews without internal scrolling.
            for (view, expectedText) in [(titleView, longTitle), (bylineView, meta)] {
                #expect(!view.isEditable)
                #expect(view.isSelectable)
                #expect(view.isUserInteractionEnabled)
                #expect(!view.isScrollEnabled)
                #expect(view.backgroundColor == .clear)
                #expect(view.textContainerInset == .zero)
                #expect(view.textContainer.lineFragmentPadding == 0)
                #expect(view.dataDetectorTypes.isEmpty)
                #expect(view.text == expectedText)
                #expect(view.accessibilityLabel == expectedText)
                #expect(view.bounds.width > 40 && view.bounds.height > 12)

                // Hit testing over the selectable text must hit the text view, not be swallowed by WKWebView.
                let centerInWindow = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)
                let hit = window.hitTest(centerInWindow, with: nil)
                #expect(hit != nil && (hit === view || hit!.isDescendant(of: view)))

                // Partial selection and standard Copy action must be supported.
                #expect(view.becomeFirstResponder())
                let partialLength = min(10, (expectedText as NSString).length)
                view.selectedRange = NSRange(location: 0, length: partialLength)
                #expect(view.selectedRange == NSRange(location: 0, length: partialLength))
                #expect(view.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
            }

            // Multi-line title must grow vertically beyond a single line height without truncation.
            let singleLineHeight = ceil(UIFont.systemFont(ofSize: 24 * 1.04, weight: .bold).lineHeight)
            #expect(titleView.bounds.height > singleLineHeight * 1.5)

            // The web view's pan gesture recognizer must be hosted on the shared container ancestor so
            // drags starting on title or byline scroll the WKWebView natively.
            let panOwner = try #require(host.web.scrollView.panGestureRecognizer.view)
            #expect(panOwner === container)
            #expect(titleView.isDescendant(of: panOwner))
            #expect(bylineView.isDescendant(of: panOwner))

            // Find bar hit region must still yield touches from the container.
            let findRect = CGRect(x: 400, y: 80, width: 280, height: 44)
            container.findBarHitRegion = findRect
            #expect(!container.point(inside: CGPoint(x: findRect.midX, y: findRect.midY), with: nil))
            container.findBarHitRegion = nil

            // Scrolling past the header moves the header offscreen, resigns selection, and lets body win hit testing.
            #expect(titleView.becomeFirstResponder())
            titleView.selectedRange = NSRange(location: 0, length: 6)
            let scrollPoint = titleView.convert(CGPoint(x: titleView.bounds.midX, y: titleView.bounds.midY), to: window)
            let targetOffsetY = host.headHeight + 240 - host.web.scrollView.adjustedContentInset.top
            host.web.scrollView.setContentOffset(CGPoint(x: 0, y: targetOffsetY), animated: false)
            try await waitFor("header scrolls offscreen and resigns selection") {
                !titleView.isFirstResponder && host.scroll.headerY <= -host.headHeight
            }
            let hitAfterScroll = window.hitTest(scrollPoint, with: nil)
            #expect(hitAfterScroll != nil && hitAfterScroll!.isDescendant(of: host.web))

            // Ending presentation returns the pan gesture recognizer cleanly to the web scroll view.
            container.endPresentation()
            #expect(host.web.scrollView.panGestureRecognizer.view === host.web.scrollView)
        }
    }

    @Test func translatedBylineWrapsAndKeepsAllTextSelectableOnPhone() throws {
        let meta = "B站稍后再看 · 静夜星火 · 2026-12-29 21:01"
        let translationModel = "DeepSeek V4.1 Flash"
        let model = ReaderHeaderView.Model(title: "Reader title", meta: meta, badge: "视频",
                                           isRead: false, isStarred: false, canOpen: true)
        let layout = ReaderLayout(viewportWidth: 320, fontSize: 17)
        let hosting = UIHostingController(rootView: ReaderHeaderView(model: model, layout: layout, titleSize: 24,
                                                                      translationModel: translationModel))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 400))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()

        let byline = try #require(descendants(of: hosting.view).compactMap { $0 as? SelectableHeaderTextView }
            .first { $0.accessibilityIdentifier == "readerHeaderByline" })
        #expect(byline.text == "\(meta) · \(translationModel)")
        #expect(byline.isSelectable)
        #expect(byline.textContainer.maximumNumberOfLines == 0)
        #expect(byline.textContainer.lineBreakMode == .byWordWrapping)
        #expect(byline.bounds.height > UIFont.preferredFont(forTextStyle: .footnote).lineHeight * 1.5)
    }

    @Test func selectableHeaderAppliesDarkPaletteTokens() async throws {
        let model = ReaderHeaderView.Model(
            title: "Dark mode selectable header title",
            meta: "Source · Author",
            isRead: false,
            isStarred: false,
            canOpen: true
        )
        let layout = ReaderLayout(viewportWidth: 744, fontSize: 17)
        let rootView = ReaderHeaderView(model: model, layout: layout, titleSize: 24)
            .readerAppearance(.black, size: 17)

        let hosting = UIHostingController(rootView: rootView)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 744, height: 320))
        window.rootViewController = hosting
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        window.layoutIfNeeded()

        let textViews = descendants(of: window).compactMap { $0 as? SelectableHeaderTextView }
        let titleView = try #require(textViews.first { $0.accessibilityIdentifier == "readerHeaderTitle" })
        let bylineView = try #require(textViews.first { $0.accessibilityIdentifier == "readerHeaderByline" })

        let blackPalette = ReaderTheme.black.palette
        let titleColor = try #require(titleView.attributedText?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
        let bylineColor = try #require(bylineView.attributedText?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor)
        #expect(colorsMatch(titleColor, UIColor(Color(hex: blackPalette.primaryText))))
        #expect(colorsMatch(bylineColor, UIColor(Color(hex: blackPalette.secondaryText))))
        #expect(colorsMatch(titleView.tintColor, UIColor(Color(hex: blackPalette.accent))))
        #expect(colorsMatch(bylineView.tintColor, UIColor(Color(hex: blackPalette.accent))))
        #expect(titleView.overrideUserInterfaceStyle == .dark)
        #expect(bylineView.overrideUserInterfaceStyle == .dark)
        #expect(titleView.backgroundColor == .clear)
        #expect(bylineView.backgroundColor == .clear)
    }

    private func colorsMatch(_ lhs: UIColor, _ rhs: UIColor) -> Bool {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        guard lhs.getRed(&r1, green: &g1, blue: &b1, alpha: &a1),
              rhs.getRed(&r2, green: &g2, blue: &b2, alpha: &a2) else {
            return lhs == rhs
        }
        let eps: CGFloat = 0.01
        return abs(r1 - r2) < eps && abs(g1 - g2) < eps && abs(b1 - b2) < eps && abs(a1 - a2) < eps
    }

    private func descendants(of view: UIView) -> [UIView] {
        [view] + view.subviews.flatMap(descendants)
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

import Foundation
import Testing

@Suite("iOS fallback reader header selection")
struct ReaderFallbackHeaderSelectionTests {
    @Test func nonWebReaderTitleAndMetaLineEnableTextSelection() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let reader = try String(contentsOf: sources.appendingPathComponent("MyRSSiOSUI/Reader/ArticleReaderView.swift"),
                                encoding: .utf8)
        let titlePattern = #"Text\(title\(article\)\)\s*\.font\([^\n]+\)\.lineSpacing\(4\)\.textSelection\(\.enabled\)"#
        #expect(reader.range(of: titlePattern, options: .regularExpression) != nil)
        let pattern = #"Text\(metaLine\(article\)\)\.lineLimit\(2\)\s*\.textSelection\(\.enabled\)"#
        #expect(reader.range(of: pattern, options: .regularExpression) != nil)
    }
}
