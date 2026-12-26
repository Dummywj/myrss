import Foundation
import Observation

@MainActor
@Observable
public final class ClientPreferences {
    private enum Key {
        static let readerLightTheme = "myrss.prefs.readerLightTheme"
        static let readerDarkTheme = "myrss.prefs.readerDarkTheme"
        static let readerTheme = "myrss.prefs.readerTheme"
        static let readerFollowsSystemAppearance = "myrss.prefs.readerFollowsSystemAppearance"
        static let readerFontSize = "myrss.prefs.readerFontSize"
        static let unreadOnly = "myrss.prefs.unreadOnly"
        static let collapsedGroupIDs = "myrss.prefs.collapsedGroupIDs"
        static let lastScope = "myrss.prefs.lastScope"
    }

    @ObservationIgnored private let defaults: UserDefaults

    public private(set) var readerLightTheme: ReaderTheme {
        didSet { defaults.set(readerLightTheme.rawValue, forKey: Key.readerLightTheme) }
    }

    public private(set) var readerDarkTheme: ReaderTheme {
        didSet { defaults.set(readerDarkTheme.rawValue, forKey: Key.readerDarkTheme) }
    }

    public private(set) var readerTheme: ReaderTheme {
        didSet { defaults.set(readerTheme.rawValue, forKey: Key.readerTheme) }
    }

    public var readerFollowsSystemAppearance: Bool {
        didSet { defaults.set(readerFollowsSystemAppearance, forKey: Key.readerFollowsSystemAppearance) }
    }

    public var readerFontSize: Double {
        get { storedSize }
        set { storedSize = ReaderLayout.clamp(newValue) }
    }

    private var storedSize: Double {
        didSet { defaults.set(storedSize, forKey: Key.readerFontSize) }
    }

    public var preferredThemeColorScheme: ThemeColorScheme? {
        readerFollowsSystemAppearance ? nil : readerTheme.colorScheme
    }

    public func effectiveTheme(systemDark: Bool) -> ReaderTheme {
        guard readerFollowsSystemAppearance else { return readerTheme }
        return systemDark ? readerDarkTheme : readerLightTheme
    }

    public func selectTheme(_ theme: ReaderTheme, systemDark: Bool) {
        readerTheme = theme
        if theme.isDark { readerDarkTheme = theme } else { readerLightTheme = theme }
        if theme.isDark != systemDark { readerFollowsSystemAppearance = false }
    }

    public func followSystem(_ enabled: Bool, systemDark: Bool) {
        if !enabled { readerTheme = effectiveTheme(systemDark: systemDark) }
        readerFollowsSystemAppearance = enabled
    }

    public func changeReaderSize(by step: Int) {
        readerFontSize = step == 0
            ? ReaderLayout.defaultFontSize
            : ReaderLayout.clamp(readerFontSize + Double(step) * ReaderLayout.fontSizeStep)
    }

    public var unreadOnly: Bool {
        didSet { defaults.set(unreadOnly, forKey: Key.unreadOnly) }
    }

    public var collapsedGroupIDs: Set<String> {
        didSet { defaults.set(Array(collapsedGroupIDs).sorted(), forKey: Key.collapsedGroupIDs) }
    }

    public var lastScope: ArticleScope {
        didSet { storeLastScope(lastScope) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        readerLightTheme = defaults.string(forKey: Key.readerLightTheme).flatMap(ReaderTheme.init(rawValue:)) ?? .original
        readerDarkTheme = defaults.string(forKey: Key.readerDarkTheme).flatMap(ReaderTheme.init(rawValue:)) ?? .charcoal
        readerTheme = defaults.string(forKey: Key.readerTheme).flatMap(ReaderTheme.init(rawValue:)) ?? .original
        readerFollowsSystemAppearance = defaults.object(forKey: Key.readerFollowsSystemAppearance) as? Bool ?? true
        storedSize = Self.loadFontSize(from: defaults)
        unreadOnly = defaults.object(forKey: Key.unreadOnly) as? Bool ?? false
        collapsedGroupIDs = Set(defaults.stringArray(forKey: Key.collapsedGroupIDs) ?? [])
        lastScope = Self.loadLastScope(from: defaults)
        if readerLightTheme.isDark { readerLightTheme = .original }
        if !readerDarkTheme.isDark { readerDarkTheme = .charcoal }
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

    private static func loadFontSize(from defaults: UserDefaults) -> Double {
        guard let raw = defaults.object(forKey: Key.readerFontSize) else { return ReaderLayout.defaultFontSize }
        if raw is Bool { return ReaderLayout.defaultFontSize }
        if let value = raw as? Double { return ReaderLayout.clamp(value) }
        if let value = raw as? Int { return ReaderLayout.clamp(Double(value)) }
        if let number = raw as? NSNumber { return ReaderLayout.clamp(number.doubleValue) }
        return ReaderLayout.defaultFontSize
    }

    private static func loadLastScope(from defaults: UserDefaults) -> ArticleScope {
        guard let data = defaults.data(forKey: Key.lastScope),
              let scope = try? JSONDecoder().decode(ArticleScope.self, from: data) else {
            return .all
        }
        return scope
    }
}
