import SwiftUI
import MyRSSSharedUI

public struct MacNavigationActions {
    public let canGoBack: Bool
    public let canGoForward: Bool
    public let back: () -> Void
    public let forward: () -> Void

    public init(canGoBack: Bool, canGoForward: Bool, back: @escaping () -> Void, forward: @escaping () -> Void) {
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.back = back
        self.forward = forward
    }
}

struct MacArticleSearchAction {
    let perform: () -> Void
}

extension FocusedValues {
    @Entry var macArticleSearch: MacArticleSearchAction?
    @Entry var macNavigationActions: MacNavigationActions?
}

public struct MacNavigationCommands: Commands {
    @FocusedValue(\.macArticleSearch) private var search
    @FocusedValue(\.macNavigationActions) private var actions

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .pasteboard) {
            Button("搜索文章…") { search?.perform() }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(search == nil)
            Button("全局文章搜索…") { search?.perform() }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(search == nil)
        }
        CommandGroup(after: .windowArrangement) {
            Button("后退") { actions?.back() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(actions?.canGoBack != true)
            Button("前进") { actions?.forward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(actions?.canGoForward != true)
        }
    }
}
