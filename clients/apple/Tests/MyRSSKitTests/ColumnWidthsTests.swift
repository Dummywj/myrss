#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import MyRSSKit
@testable import MyRSSMacUI

@Suite("Main window column widths", .serialized)
@MainActor
struct ColumnWidthsTests {
    @Test func firstLaunchUsesDefaults() {
        #expect(ColumnWidths.resolve(saved: nil, total: 1100) == ColumnWidths(sidebar: 220, list: 360))
    }

    @Test func savedWidthsAreClampedToMinimumsAndWindow() {
        #expect(ColumnWidths.resolve(saved: [50, 100], total: 1100) == ColumnWidths(sidebar: 200, list: 320))
        let narrow = ColumnWidths.resolve(saved: [219, 651.5], total: 900)
        #expect(narrow.sidebar == 219)
        #expect(narrow.sidebar + narrow.list <= 900 - ColumnWidths.minimums.reader)
        #expect(ColumnWidths.resolve(saved: [219, 651.5], total: 1400) == ColumnWidths(sidebar: 219, list: 652))
        #expect(ColumnWidths.resolve(saved: [.nan, 10], total: 1100) == ColumnWidths(sidebar: 220, list: 360))
    }

    private func splitWidths(_ window: NSWindow) -> [Double]? {
        func find(_ view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 3 { return split }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(window.contentView!).map { split in
            let frames = split.arrangedSubviews.map(\.frame)
            return [Double(frames[0].width), Double(frames[2].minX - split.dividerThickness - frames[0].width)]
        }
    }

    private func host(_ defaults: UserDefaults) -> NSWindow {
        let view = NavigationSplitView {
            List { Text("sidebar") }.navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 360)
        } content: {
            List { Text("list") }.navigationSplitViewColumnWidth(min: 320, ideal: 400, max: 640)
        } detail: {
            Text("detail")
        }
        .background(SplitViewPersistence(defaults: defaults))
        .frame(width: 1300, height: 700)
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 1300, height: 700)
        let window = NSWindow(contentRect: hosting.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false   // ARC owns it; the default would release it a second time on close()
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.contentView = hosting
        // Layout the hidden window without interrupting the user’s desktop.
        window.displayIfNeeded()
        hosting.layoutSubtreeIfNeeded()
        return window
    }

    @Test func savedWidthsSurviveSwiftUILayoutAndDragsAreRecorded() async throws {
        let suite = "myrss-columns-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set([260.0, 480.0], forKey: ColumnWidths.key)
        let window = host(defaults)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(2500))
        let widths = try #require(splitWidths(window))
        print("COLUMNS restored=\(widths)")
        #expect(abs(widths[0] - 260) <= 2)
        #expect(abs(widths[1] - 480) <= 2)
        // Restoring must not have rewritten the saved value with an intermediate layout.
        #expect(defaults.array(forKey: ColumnWidths.key) as? [Double] == [260, 480])

        // A user drag afterwards is recorded.
        var split: NSSplitView?
        func find(_ view: NSView) { if let s = view as? NSSplitView, s.isVertical, s.arrangedSubviews.count == 3 { split = s }; view.subviews.forEach(find) }
        find(window.contentView!)
        split?.setPosition(300, ofDividerAt: 0)
        try await Task.sleep(for: .milliseconds(500))
        let saved = defaults.array(forKey: ColumnWidths.key) as? [Double]
        print("COLUMNS afterDrag=\(String(describing: saved))")
        #expect(abs((saved?.first ?? 0) - 300) <= 2)
    }
}
#endif
