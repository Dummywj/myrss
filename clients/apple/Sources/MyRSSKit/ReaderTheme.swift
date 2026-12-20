public enum ReaderTheme: String, CaseIterable, Sendable {
    case original, sepia, gray, charcoal, black

    public var isDark: Bool { self == .charcoal || self == .black }

    public var name: String {
        switch self {
        case .original: "原色"
        case .sepia: "暖纸"
        case .gray: "柔灰"
        case .charcoal: "深灰"
        case .black: "纯黑"
        }
    }

    public var background: String { colors["background"]! }
    public var ink: String { colors["ink"]! }
    public var surface: String { colors["surface"]! }

    var colors: [String: String] {
        var colors = ArticleHTML.baseColors(dark: isDark)
        let overrides: [String: String]
        switch self {
        case .original: overrides = ["selection": "#398afa55"]
        case .charcoal: overrides = ["selection": "#659eff66"]
        case .sepia:
            overrides = ["background": "#f5efe2", "ink": "#2c241b", "ink-strong": "#211911", "muted": "#746656",
                         "surface": "#ebe2d1", "surface-subtle": "#f1e8d8", "hairline": "#54371428",
                         "quote-bg": "#eee5d4", "quote-line": "#ad8252", "code-bg": "#81541b14", "code-ink": "#764521",
                         "accent": "#87512a", "accent-soft": "#87512a14", "accent-border": "#87512a38",
                         "link-line": "#87512a66", "mark": "#ca89352b", "selection": "#d493345e"]
        case .gray:
            overrides = ["background": "#ededee", "ink": "#222428", "ink-strong": "#17181b", "muted": "#606269",
                         "surface": "#e0e1e4", "surface-subtle": "#e6e7e9", "quote-bg": "#e3e4e7",
                         "quote-line": "#838896", "code-bg": "#343a4914", "code-ink": "#354052", "selection": "#4787db55"]
        case .black:
            overrides = ["background": "#000000", "ink": "#d6d8de", "surface": "#111317", "surface-subtle": "#0b0c0f",
                         "hairline": "#ffffff22", "code-bg": "#111317", "quote-bg": "#101216", "selection": "#619aff70"]
        }
        colors.merge(overrides) { _, new in new }
        return colors
    }
}
