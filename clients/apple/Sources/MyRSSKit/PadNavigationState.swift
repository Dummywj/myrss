public enum LibrarySelection: Hashable, Sendable {
    case all
    case starred
    case group(String)
    case subscription(String)

    package init(scope: ArticleScope) {
        switch scope {
        case .all: self = .all
        case .starred: self = .starred
        case .group(let id): self = .group(id)
        case .subscription(let id): self = .subscription(id)
        }
    }

    package var articleScope: ArticleScope {
        switch self {
        case .all: return .all
        case .starred: return .starred
        case .group(let id): return .group(id)
        case .subscription(let id): return .subscription(id)
        }
    }
}

public enum MobileRoute: Hashable {
    case scope(LibrarySelection)
    case article(String)
}

/// Keeps the active scope and article when the window switches layouts.
public struct PadNavigationState {
    public private(set) var isLandscape: Bool
    public private(set) var lastScope: LibrarySelection
    public private(set) var portraitPath: [MobileRoute] = []
    public private(set) var landscapeScopePath: [LibrarySelection] = []
    public var articleSelection: String?

    public init(lastScope: LibrarySelection, isLandscape: Bool = false) {
        self.lastScope = lastScope
        self.isLandscape = isLandscape
        if isLandscape { landscapeScopePath = [lastScope] }
    }

    public mutating func transition(toLandscape: Bool) {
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

    public mutating func updatePortraitPath(_ path: [MobileRoute]) {
        guard !isLandscape else { return }
        portraitPath = path
        if case .scope(let scope) = path.first { lastScope = scope }
        if case .article(let id) = path.last {
            articleSelection = id
        } else {
            articleSelection = nil
        }
    }

    public mutating func updateLandscapeScopePath(_ path: [LibrarySelection]) {
        guard isLandscape else { return }
        landscapeScopePath = path
        if let scope = path.last {
            if scope != lastScope { articleSelection = nil }
            lastScope = scope
        }
    }

    public mutating func showScope(_ scope: LibrarySelection) {
        if isLandscape {
            updateLandscapeScopePath([scope])
        } else {
            updatePortraitPath([.scope(scope)])
        }
    }

    public mutating func fallBackToAll() {
        lastScope = .all
        articleSelection = nil
        if isLandscape {
            if !landscapeScopePath.isEmpty { landscapeScopePath = [.all] }
        } else if !portraitPath.isEmpty {
            portraitPath = [.scope(.all)]
        }
    }

    public static func usesLandscapeSplit(isPad: Bool, width: Double, height: Double) -> Bool {
        isPad && width > height && width >= 680
    }
}
