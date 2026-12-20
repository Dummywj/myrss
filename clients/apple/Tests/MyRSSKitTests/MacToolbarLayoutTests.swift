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
            let group = FeedGroup(id: "group-1", name: String(repeating: "技术与设计", count: 12), parentId: nil)
            await store.saveLibrarySnapshot(LibrarySnapshot(groups: [group], subscriptions: [subscription]))
            let client = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session,
                                   maxNetworkRetries: 0, offlineStore: store)
            let host = ToolbarWindow(client: client)
            defer { host.close() }
            try await host.wait("fixture article and sidebar rows") {
                host.table(1)?.numberOfRows == 1 && host.table(0)?.numberOfRows == 5
            }
            let initial = try await host.measure("all / empty", hasChat: false, listTitle: "全部订阅")
            #expect(host.searchField == nil)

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

            try await host.verifyExpandableSearch()
            try await host.verifyNarrowLayout(scopes: [(.subscription(subscription.id), subscription.displayTitle),
                                                       (.group(group.id), group.name)])
        }
    }
}

private let searchLabel = "搜索文章"
private let listActions = ["后退", "前进", "仅未读", searchLabel]
private let detailActions = ["设置", "同步", "任务（0）", "添加与导入"]
private let readerActions = ["显示设置", "查找", "问 AI", "分享图片"]

private struct ToolbarLayout {
    let dividerX: CGFloat
    let frames: [String: NSRect]

    func expectSamePositions(as initial: ToolbarLayout) {
        #expect(abs(dividerX - initial.dividerX) <= 1)
        for label in listActions + detailActions {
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
        // Enable SwiftUI's virtual accessibility nodes in the offscreen test runner.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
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

    func verifyExpandableSearch() async throws {
        let middle = try #require(split?.arrangedSubviews[1])
        let regular = try #require(table(1))
        let rowFrame = regular.convert(regular.rect(ofRow: 0), to: nil)
        let gap = window.contentLayoutRect.maxY - rowFrame.maxY
        #expect((0...16).contains(gap), "Expected the first article immediately below the toolbar")
        #expect(searchField == nil)

        func tables() -> [NSTableView] {
            views(in: middle).compactMap { $0 as? NSTableView }
        }
        func focusedSearch() async throws -> MacArticleSearchField.Field {
            try await wait("expanded search field exists") { self.searchField != nil }
            let field = try #require(searchField)
            try await wait("expanded search has keyboard focus") { field.currentEditor() != nil }
            #expect(tables() == [regular])
            let frame = field.convert(field.bounds, to: nil)
            let expandedRow = regular.convert(regular.rect(ofRow: 0), to: nil)
            #expect(field.inputText.isEmpty)
            #expect(frame.maxY <= window.contentLayoutRect.maxY && frame.minY >= expandedRow.maxY)
            return field
        }
        func showResults(_ field: MacArticleSearchField.Field) async throws {
            let editor = try #require(field.currentEditor() as? NSTextView)
            editor.insertText("fixture", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            try await wait("two search results displayed") { tables().contains { $0.numberOfRows == 2 } }
        }
        func expectCollapsed(_ field: MacArticleSearchField.Field) async throws {
            try await wait("search collapsed and regular list restored") {
                self.searchField == nil && tables() == [regular] && field.currentEditor() == nil
            }
        }

        try pressToolbarSearch()
        let field = try await focusedSearch()
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.insertText(" ", replacementRange: NSRange(location: 0, length: 0))
        try await wait("whitespace leaves the regular list onscreen") {
            field.inputText == " " && tables() == [regular]
        }
        try await showResults(field)
        let cell = try #require(field.cell as? NSSearchFieldCell)
        let clearButton = try #require(cell.cancelButtonCell)
        #expect(field.bounds.insetBy(dx: 0, dy: -1).contains(field.cancelButtonBounds) && !field.cancelButtonBounds.isEmpty)
        clearButton.performClick(field)
        try await wait("clearing restores regular articles and keeps search focused") {
            self.searchField === field && field.currentEditor() != nil && field.inputText.isEmpty && tables() == [regular]
        }
        try await showResults(field)
        try sendKey("\u{1b}", keyCode: 53)
        try await expectCollapsed(field)

        try sendKey("k", modifiers: .command, keyCode: 40)
        let reopened = try await focusedSearch()
        try await showResults(reopened)
        try pressToolbarSearch()
        try await expectCollapsed(reopened)

        try sendKey("F", modifiers: [.command, .shift], keyCode: 3)
        let refocused = try await focusedSearch()
        try await showResults(refocused)
        let starredRow = try #require(table(0)?.rowView(atRow: 1, makeIfNecessary: false))
        let starred = try #require(views(in: starredRow).lazy.flatMap(accessibilityNodes(in:)).first {
            accessibilityValue("accessibilityRole", of: $0) as? String == "AXButton"
                && accessibilityValue("accessibilityLabel", of: $0) as? String == "收藏"
        })
        try press(starred)
        try await expectCollapsed(refocused)
        #expect(navigation.current.selection == .starred)
        try sendKey("k", modifiers: .command, keyCode: 40)
        let inNewScope = try await focusedSearch()
        #expect(window.makeFirstResponder(regular))
        try sendKey("\u{1b}", keyCode: 53)
        try await expectCollapsed(inNewScope)
    }

    private func pressToolbarSearch() throws {
        let item = try #require(window.toolbar?.visibleItems?.first { $0.label == searchLabel })
        let view = try #require(item.view)
        let toggle = try #require(accessibilityNodes(in: view).first {
            accessibilityValue("accessibilityLabel", of: $0) as? String == searchLabel
        })
        try press(toggle)
    }

    private func accessibilityValue(_ property: String, of object: NSObject) -> Any? {
        guard object.responds(to: NSSelectorFromString(property)) else { return nil }
        return object.value(forKey: property)
    }

    private func accessibilityNodes(in object: NSObject) -> [NSObject] {
        let children = accessibilityValue("accessibilityChildren", of: object) as? [NSObject] ?? []
        return [object] + children.flatMap(accessibilityNodes(in:))
    }

    private func press(_ button: NSObject) throws {
        // SwiftUI's accessibility nodes expose the selector without protocol conformance.
        let selector = NSSelectorFromString("accessibilityPerformPress")
        try #require(button.responds(to: selector))
        typealias Action = @convention(c) (AnyObject, Selector) -> Bool
        let action = unsafeBitCast(button.method(for: selector), to: Action.self)
        try #require(action(button, selector))
    }

    func verifyNarrowLayout(scopes: [(LibrarySelection, String)]) async throws {
        let split = try #require(split)
        let sidebarEnd = split.arrangedSubviews[0].frame.maxX
        split.setPosition(sidebarEnd + 320, ofDividerAt: 1)
        try await wait("middle column is at its minimum width") {
            // The middle subview extends underneath the sidebar. Measure between the dividers.
            let left = split.arrangedSubviews[0].frame.maxX
            let right = split.arrangedSubviews[2].frame.minX - split.dividerThickness
            return abs(right - left - 320) < 0.5
        }
        for (selection, title) in scopes {
            navigation.selectScope(selection)
            let layout = try await measure("narrow column / \(selection)", hasChat: false, listTitle: title)
            let search = try #require(layout.frames[searchLabel])
            #expect(search.maxX <= layout.dividerX - split.dividerThickness,
                    "All four actions should fit before the trailing divider at 320 pt in \(selection)")
        }
    }

    private func sendKey(_ key: String, modifiers: NSEvent.ModifierFlags = [], keyCode: UInt16) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: key,
            charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode))
        NSApp.sendEvent(event)
    }

    var searchField: MacArticleSearchField.Field? {
        guard let middle = split?.arrangedSubviews[1] else { return nil }
        return views(in: middle).compactMap { $0 as? MacArticleSearchField.Field }.first
    }

    private func itemFrame(_ label: String) -> NSRect? {
        // SwiftUI places the accessory view inside the AppKit toolbar item's rendered view.
        guard let item = window.toolbar?.visibleItems?.first(where: { $0.label == label }),
              let view = item.view?.superview, view.window === window, !view.isHiddenOrHasHiddenAncestor else { return nil }
        let frame = view.convert(view.bounds, to: nil)
        return frame.isEmpty ? nil : frame
    }

    private func titleFrame(_ title: String) -> NSRect? {
        // The heading's accessibility frame tracks the text inside the padded toolbar item.
        let item = window.toolbar?.visibleItems?.first { $0.itemIdentifier.rawValue == "article-list-title" }
        guard let item,
              let view = item.view, view.window === window, !view.isHiddenOrHasHiddenAncestor,
              let heading = accessibilityNodes(in: view).first(where: {
                  accessibilityValue("accessibilityRole", of: $0) as? String == "AXHeading"
                      && accessibilityValue("accessibilityLabel", of: $0) as? String == title
              }), let screenFrame = accessibilityValue("accessibilityFrame", of: heading) as? NSRect,
              !screenFrame.isEmpty else { return nil }
        return window.convertFromScreen(screenFrame)
    }

    func measure(_ state: String, hasChat: Bool, listTitle: String? = nil) async throws -> ToolbarLayout {
        let detailLabels = detailActions + (hasChat ? readerActions : [])
        let labels = listActions + detailLabels
        try await wait("visible toolbar items for \(state)") {
            if #available(macOS 26.0, *), let listTitle, self.titleFrame(listTitle) == nil { return false }
            return (self.window.toolbar?.items.contains { $0.label == "问 AI" } == true) == hasChat &&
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
        for label in listActions {
            let frame = try #require(frames[label])
            #expect(frame.minX >= sidebarEnd && frame.maxX <= dividerX,
                    "\(label) at \(frame) outside middle column \(sidebarEnd)...\(dividerX) in \(state)")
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
            if let listTitle {
                let title = try #require(titleFrame(listTitle))
                let firstAction = try #require(frames["后退"])
                let leadingOffset = title.minX - sidebarEnd
                #expect((16...20).contains(leadingOffset), "Title inset from the sidebar divider in \(state)")
                #expect(firstAction.minX - title.maxX >= 8, "Title should leave space before the first action in \(state)")
            }
        }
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
