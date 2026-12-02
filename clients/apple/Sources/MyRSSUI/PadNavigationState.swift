enum LibrarySelection: Hashable, Sendable {
    case all
    case starred
    case group(String)
    case subscription(String)
}

enum MobileRoute: Hashable {
    case scope(LibrarySelection)
    case article(String)
}

/// Keeps the active scope and article when the window switches layouts.
struct PadNavigationState {
    private(set) var isLandscape: Bool
    private(set) var lastScope: LibrarySelection
    private(set) var portraitPath: [MobileRoute] = []
    private(set) var landscapeScopePath: [LibrarySelection] = []
    var articleSelection: String?

    init(lastScope: LibrarySelection, isLandscape: Bool = false) {
        self.lastScope = lastScope
        self.isLandscape = isLandscape
        if isLandscape { landscapeScopePath = [lastScope] }
    }

    mutating func transition(toLandscape: Bool) {
        guard toLandscape != isLandscape else { return }
        if toLandscape {
            landscapeScopePath = [lastScope]
        } else if let articleSelection {
            portraitPath = [.scope(lastScope), .article(articleSelection)]
        } else {
            portraitPath = landscapeScopePath.isEmpty ? [] : [.scope(lastScope)]
        }
        isLandscape = toLandscape
    }

    mutating func updatePortraitPath(_ path: [MobileRoute]) {
        guard !isLandscape else { return }
        portraitPath = path
        if case .scope(let scope) = path.first { lastScope = scope }
        if case .article(let id) = path.last {
            articleSelection = id
        } else {
            articleSelection = nil
        }
    }

    mutating func updateLandscapeScopePath(_ path: [LibrarySelection]) {
        guard isLandscape else { return }
        landscapeScopePath = path
        if let scope = path.last {
            if scope != lastScope { articleSelection = nil }
            lastScope = scope
        }
    }

    mutating func showScope(_ scope: LibrarySelection) {
        if isLandscape {
            updateLandscapeScopePath([scope])
        } else {
            updatePortraitPath([.scope(scope)])
        }
    }

    mutating func fallBackToAll() {
        lastScope = .all
        articleSelection = nil
        if isLandscape {
            if !landscapeScopePath.isEmpty { landscapeScopePath = [.all] }
        } else if !portraitPath.isEmpty {
            portraitPath = [.scope(.all)]
        }
    }

    static func usesLandscapeSplit(isPad: Bool, width: Double, height: Double) -> Bool {
        isPad && width > height && width >= 680
    }
}
