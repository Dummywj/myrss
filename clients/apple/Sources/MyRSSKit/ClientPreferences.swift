import Foundation
import Observation

public enum ReaderReadingMode: String, Codable, CaseIterable, Sendable {
    case scroll, paged
}

@MainActor
@Observable
public final class ClientPreferences {
    private enum Key {
        static let unreadOnly = "myrss.prefs.unreadOnly"
        static let collapsedGroupIDs = "myrss.prefs.collapsedGroupIDs"
        static let lastScope = "myrss.prefs.lastScope"
        static let readingMode = "myrss.prefs.readingMode"
    }

    @ObservationIgnored private let defaults: UserDefaults

    public var unreadOnly: Bool {
        didSet { defaults.set(unreadOnly, forKey: Key.unreadOnly) }
    }

    public var collapsedGroupIDs: Set<String> {
        didSet { defaults.set(Array(collapsedGroupIDs).sorted(), forKey: Key.collapsedGroupIDs) }
    }

    public var lastScope: ArticleScope {
        didSet { storeLastScope(lastScope) }
    }

    public var readingMode: ReaderReadingMode {
        didSet { defaults.set(readingMode.rawValue, forKey: Key.readingMode) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        unreadOnly = defaults.object(forKey: Key.unreadOnly) as? Bool ?? false
        collapsedGroupIDs = Set(defaults.stringArray(forKey: Key.collapsedGroupIDs) ?? [])
        lastScope = Self.loadLastScope(from: defaults)
        readingMode = defaults.string(forKey: Key.readingMode).flatMap(ReaderReadingMode.init(rawValue:)) ?? .scroll
    }

    public func isGroupExpanded(_ id: String) -> Bool {
        !collapsedGroupIDs.contains(id)
    }

    public func setGroupExpanded(_ id: String, _ expanded: Bool) {
        if expanded {
            collapsedGroupIDs.remove(id)
        } else {
            collapsedGroupIDs.insert(id)
        }
    }

    private func storeLastScope(_ scope: ArticleScope) {
        if let data = try? JSONEncoder().encode(scope) {
            defaults.set(data, forKey: Key.lastScope)
        }
    }

    private static func loadLastScope(from defaults: UserDefaults) -> ArticleScope {
        guard let data = defaults.data(forKey: Key.lastScope),
              let scope = try? JSONDecoder().decode(ArticleScope.self, from: data) else {
            return .all
        }
        return scope
    }
}
