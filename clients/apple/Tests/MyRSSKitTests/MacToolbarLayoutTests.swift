#if os(macOS)
import AppKit
import SwiftUI
import Testing
@testable import MyRSSKit
@testable import MyRSSMacUI

@MainActor
struct MacToolbarLayoutTests {
    @Test func toolbarStaysWithItsColumnsAcrossArticleAndScopeChanges() async throws {
        try await withSharedHost {
            let previousPositions = ReaderWebHost.shared.positions
            ReaderWebHost.shared.positions = nil
            defer { ReaderWebHost.shared.positions = previousPositions }

            let fixture = ArticleHTTPFixture { request in
                switch request.url?.path {
                case "/api/v1/articles": return json(200, articlePage([articleJSON(read: true, starred: true)]))
                case "/api/v1/articles/search":
                    return json(200, """
                    {"query":"fixture","mode":"lexical","total":2,"has_more":false,"items":[
                    {"article":\(articleJSON(id: "hit-1")),"snippet":"fixture","match_source":"title","highlights":[],"score":2},
                    {"article":\(articleJSON(id: "hit-2")),"snippet":"fixture","match_source":"title","highlights":[],"score":1}]}
                    """)
                case "/api/v1/articles/a1": return json(200, articleDetailJSON(read: true))
                default: return json(404, "{}")
                }
            }
            defer { fixture.close() }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("myrss-toolbar-\(UUID())")
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = OfflineStore(directory: directory)
            let subscription = try JSONCoding.decoder().decode(Subscription.self, from: Data(
                subscriptionJSON(title: "一份关于技术与设计的长标题订阅", group: nil).utf8))
            let group = FeedGroup(id: "group-1", name: "技术", parentId: nil)
            await store.saveLibrarySnapshot(LibrarySnapshot(groups: [group], subscriptions: [subscription]))
            let client = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session,
                                   maxNetworkRetries: 0, offlineStore: store)
            let host = ToolbarWindow(client: client)
            defer { host.close() }
            try await host.wait("fixture article and sidebar rows") {
                host.table(1)?.numberOfRows == 1 && host.table(0)?.numberOfRows == 5
            }
            let initial = try await host.measure("all / empty", hasChat: false)
            try await host.verifyPermanentSearch()

            let articleList = try #require(host.table(1))
            articleList.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
            let selected = try await host.measure("all / selected", hasChat: true)
            selected.expectSamePositions(as: initial)

            host.navigation.goBack()
            let deselected = try await host.measure("all / deselected", hasChat: false)
            deselected.expectSamePositions(as: initial)
            try await host.wait("cleared article row") { host.table(1)?.selectedRow == -1 }

            for (selection, scope) in [(LibrarySelection.starred, URLQueryItem(name: "is_starred", value: "true")),
                                       (.subscription(subscription.id), URLQueryItem(name: "subscription_id", value: subscription.id)),
                                       (.group(group.id), URLQueryItem(name: "group_id", value: group.id))] {
                host.navigation.selectArticle("a1", in: host.navigation.current.selection)
                let beforeScopeChange = try await host.measure("before \(scope.name) / selected", hasChat: true)
                beforeScopeChange.expectSamePositions(as: initial)
                try await host.wait("opened article row") { host.table(1)?.selectedRow == 0 }

                host.navigation.selectScope(selection)
                try await host.wait("scope request for \(scope)") {
                    fixture.requests.contains { request in
                        guard let url = request.url, url.path == "/api/v1/articles" else { return false }
                        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(scope) == true
                    } && host.table(1)?.numberOfRows == 1
                }
                let afterScopeChange = try await host.measure("\(scope.name) / reset", hasChat: false)
                afterScopeChange.expectSamePositions(as: initial)

                host.navigation.goBack()
                _ = try await host.measure("\(scope.name) / back", hasChat: true)
                try await host.wait("restored article row") { host.table(1)?.selectedRow == 0 }
                host.navigation.goForward()
                _ = try await host.measure("\(scope.name) / forward", hasChat: false)
                try await host.wait("reloaded list with no selection after forward") {
                    host.table(1)?.numberOfRows == 1 && host.table(1)?.selectedRow == -1
                }
            }
        }
    }
}

private let listActions = ["后退", "前进", "仅未读"]
private let searchLabel = "搜索文章"
private let detailActions = ["设置", "同步", "任务（0）", "添加与导入"]
private let readerActions = ["查找", "问 AI", "分享图片"]

private struct ToolbarLayout {
    let dividerX: CGFloat
    let frames: [String: NSRect]

    func expectSamePositions(as initial: ToolbarLayout) {
        #expect(abs(dividerX - initial.dividerX) <= 1)
        for label in listActions + [searchLabel] + detailActions {
            if let frame = frames[label], let reference = initial.frames[label] {
                #expect(abs(frame.minX - reference.minX) <= 1, "Toolbar item moved: \(label)")
            }
        }
    }
}

/// Keep the test at 1200 points without restoring the main window's saved frame.
private final class FixedFrameWindow: NSWindow {
    override func setFrameUsingName(_ name: NSWindow.FrameAutosaveName) -> Bool { false }
    override func setFrameAutosaveName(_ name: NSWindow.FrameAutosaveName) -> Bool { false }
}

@MainActor
private final class ToolbarWindow {
    let navigation = MacNavigationState(selection: .all)
    private let window: NSWindow
    private let hosting: NSView
    private let defaults: UserDefaults
    private let defaultsSuiteName: String

    init(client: APIClient) {
        _ = NSApplication.shared
        let connection = ConnectionModel(tokenStore: InMemoryTokenStore())
        let suiteName = "app.myrss.mac-toolbar.\(UUID().uuidString)"
        defaultsSuiteName = suiteName
        defaults = UserDefaults(suiteName: suiteName)!
        let preferences = ClientPreferences(defaults: defaults)
        // NSHostingController installs SwiftUI's toolbar in the window that hosts its NSHostingView.
        let controller = NSHostingController(rootView: MainView(client: client, connection: connection,
                                                                 showSettings: .constant(false), preferences: preferences,
                                                                 macNavigation: navigation)
            .environment(connection))
        hosting = controller.view
        let frame = NSRect(x: -20000, y: -20000, width: 1200, height: 720)
        window = FixedFrameWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(frame.size)
        window.setFrameOrigin(frame.origin)
    }

    func close() {
        window.contentViewController = nil
        window.close()
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }

    private var split: NSSplitView? {
        views(in: hosting).compactMap { $0 as? NSSplitView }.first {
            $0.isVertical && $0.arrangedSubviews.count == 3
        }
    }

    func table(_ column: Int) -> NSTableView? {
        guard let split else { return nil }
        return views(in: split.arrangedSubviews[column]).compactMap { $0 as? NSTableView }.first
    }

    func verifyPermanentSearch() async throws {
        let middle = try #require(split?.arrangedSubviews[1])
        let field = try #require(searchField)
        #expect(!views(in: middle).contains { $0 is MacArticleSearchField.Field })
        let regular = try #require(table(1))
        let rowFrame = regular.convert(regular.rect(ofRow: 0), to: nil)
        let gap = window.contentLayoutRect.maxY - rowFrame.maxY
        print("Mac toolbar to first article row: \(gap) pt")
        #expect((0...16).contains(gap), "Expected the first article immediately below the toolbar")
        let fieldFrame = field.convert(field.bounds, to: nil)
        #expect(field.currentEditor() == nil)

        try sendKey("k", modifiers: .command, keyCode: 40)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText("fixture", replacementRange: NSRange(location: 0, length: 0))
        try await wait("search results displayed") {
            self.views(in: middle).contains { ($0 as? NSTableView)?.numberOfRows == 2 }
        }
        #expect(field.convert(field.bounds, to: nil) == fieldFrame)

        editor.insertText(" ", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await wait("regular articles displayed for whitespace") {
            self.views(in: middle).compactMap { $0 as? NSTableView } == [regular]
        }
        #expect(field.currentEditor() === editor)
        editor.insertText("fixture", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try await wait("search results before Escape") {
            self.views(in: middle).contains { ($0 as? NSTableView)?.numberOfRows == 2 }
        }
        try sendKey("\u{1b}", keyCode: 53)
        try await wait("regular articles after Escape") {
            self.views(in: middle).compactMap { $0 as? NSTableView } == [regular]
        }
        #expect(field.currentEditor() == nil && field.stringValue.isEmpty)
        #expect(field.convert(field.bounds, to: nil) == fieldFrame)

        try sendKey("F", modifiers: [.command, .shift], keyCode: 3)
        let refocusedEditor = try #require(field.currentEditor() as? NSTextView)
        refocusedEditor.insertText("fixture", replacementRange: NSRange(location: 0, length: 0))
        try await wait("search results after refocusing") {
            self.views(in: middle).contains { ($0 as? NSTableView)?.numberOfRows == 2 }
        }
        let cell = try #require(field.cell as? NSSearchFieldCell)
        let clearButton = try #require(cell.cancelButtonCell)
        #expect(field.bounds.insetBy(dx: 0, dy: -1).contains(field.cancelButtonBounds) && !field.cancelButtonBounds.isEmpty)
        clearButton.performClick(field)
        try await wait("regular articles after clearing") {
            self.views(in: middle).compactMap { $0 as? NSTableView } == [regular]
        }
        #expect(field.currentEditor() == nil && field.stringValue.isEmpty)
    }

    private func sendKey(_ key: String, modifiers: NSEvent.ModifierFlags = [], keyCode: UInt16) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode))
        NSApp.sendEvent(event)
    }

    private var searchField: MacArticleSearchField.Field? {
        window.toolbar?.visibleItems?.compactMap { item in
            item.view.flatMap { views(in: $0).compactMap { $0 as? MacArticleSearchField.Field }.first }
        }.first
    }

    private func itemFrame(_ label: String) -> NSRect? {
        if label == searchLabel {
            guard let field = searchField, field.window === window, !field.isHiddenOrHasHiddenAncestor else { return nil }
            return field.convert(field.bounds, to: nil)
        }
        // SwiftUI places the accessory view inside the AppKit toolbar item's rendered view.
        guard let item = window.toolbar?.visibleItems?.first(where: { $0.label == label }),
              let view = item.view?.superview, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
        let frame = view.convert(view.bounds, to: nil)
        return frame.isEmpty ? nil : frame
    }

    func measure(_ state: String, hasChat: Bool) async throws -> ToolbarLayout {
        let detailLabels = [searchLabel] + detailActions + (hasChat ? readerActions : [])
        let labels = listActions + detailLabels
        try await wait("visible toolbar items for \(state)") {
            (self.window.toolbar?.items.contains { $0.label == "问 AI" } == true) == hasChat &&
                labels.allSatisfy { self.itemFrame($0) != nil }
        }
        #expect(window.toolbar?.items.contains { $0.label == "同步文章" } != true)
        #expect(!window.isVisible && !window.isKeyWindow && !window.isMainWindow)
        #expect(window.frame.width == 1200)
        let split = try #require(split)
        let sidebar = split.arrangedSubviews[0]
        let detail = split.arrangedSubviews[2]
        let sidebarEnd = sidebar.convert(sidebar.bounds, to: nil).maxX
        let detailFrame = detail.convert(detail.bounds, to: nil)
        let frames = try Dictionary(uniqueKeysWithValues: labels.map { label in
            (label, try #require(itemFrame(label)))
        })
        let dividerX = detailFrame.minX
        let positions = labels.compactMap { label in frames[label].map { "\(label)=\($0.minX)" } }
        print("Mac toolbar \(state) (detail starts at \(dividerX)): \(positions.joined(separator: ", "))")
        for label in listActions {
            let frame = try #require(frames[label])
            #expect(frame.minX >= sidebarEnd && frame.maxX <= dividerX, "List item outside middle column: \(label)")
            #expect(window.toolbar?.items.filter { $0.label == label }.count == 1)
        }
        for (left, right) in zip(listActions, listActions.dropFirst()) {
            let leftFrame = try #require(frames[left])
            let rightFrame = try #require(frames[right])
            #expect((0...24).contains(rightFrame.minX - leftFrame.maxX), "Expected \(left) directly before \(right)")
        }
        if #available(macOS 26.0, *) {
            let trailingListItem = try #require(listActions.last.flatMap { frames[$0] })
            #expect(dividerX - trailingListItem.maxX <= 24, "List actions should align with the trailing divider")
        }
        let unread = try #require(frames["仅未读"])
        let search = try #require(frames[searchLabel])
        let settings = try #require(frames["设置"])
        #expect(search.minX > unread.maxX && search.maxX < settings.minX)
        #expect((150...170).contains(search.width))
        #expect(abs(search.midY - unread.midY) <= 1 && abs(search.midY - settings.midY) <= 1)
        var nextX = dividerX
        for label in detailLabels {
            let frame = try #require(frames[label])
            #expect(frame.minX >= dividerX && frame.maxX <= detailFrame.maxX, "Detail item outside reader column: \(label)")
            #expect(abs(frame.minX - nextX) <= 24, "Detail item should be beside the divider or previous action: \(label)")
            nextX = frame.maxX
        }
        return ToolbarLayout(dividerX: dividerX, frames: frames)
    }

    func wait(_ description: String, until predicate: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(4)
        repeat {
            hosting.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        } while clock.now < deadline
        try #require(predicate(), Comment(rawValue: description))
    }

    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }
}
#endif
