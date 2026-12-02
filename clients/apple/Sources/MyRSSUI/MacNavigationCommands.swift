#if os(macOS)
import SwiftUI

struct MacNavigationEntry: Equatable, Sendable {
    let selection: LibrarySelection
    let articleId: String?
}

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

extension FocusedValues {
    @Entry var macNavigationActions: MacNavigationActions?
}

public struct MacNavigationCommands: Commands {
    @FocusedValue(\.macNavigationActions) private var actions

    public init() {}

    public var body: some Commands {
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
#endif
