#if canImport(AppKit)
import MyRSSKit
import MyRSSSharedUI
import Observation

struct MacNavigationEntry: Equatable, Sendable {
    let selection: LibrarySelection
    let articleId: String?
}

@MainActor
@Observable
final class MacNavigationState {
    private(set) var history = NavigationHistory<MacNavigationEntry>()

    init(selection: LibrarySelection) {
        history.visit(MacNavigationEntry(selection: selection, articleId: nil))
    }

    var current: MacNavigationEntry { history.current! }  // Seeded on initialization.

    func selectScope(_ selection: LibrarySelection) {
        guard selection != current.selection else { return }
        history.visit(MacNavigationEntry(selection: selection, articleId: nil))
    }

    func selectArticle(_ id: String?, in selection: LibrarySelection) {
        guard selection == current.selection else { return }
        history.visit(MacNavigationEntry(selection: selection, articleId: id))
    }

    func goBack() { history.goBack() }
    func goForward() { history.goForward() }

    func replaceCurrentWithAll() {
        history.replaceCurrent(with: MacNavigationEntry(selection: .all, articleId: nil))
    }
}
#endif
