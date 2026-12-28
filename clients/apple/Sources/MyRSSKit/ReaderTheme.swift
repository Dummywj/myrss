import Foundation

public enum ThemeColorScheme: String, Equatable, Sendable {
    case light
    case dark
}

/// Complete semantic color palette for window chrome, navigation columns, lists, dialogs, and reader surfaces.
public struct AppThemePalette: Equatable, Sendable {
    public let windowBackground: String
    public let toolbarBackground: String
    public let sidebarBackground: String
    public let listBackground: String
    public let readerBackground: String

    public let cardBackground: String
    public let cardSubtleBackground: String
    public let controlBackground: String

    public let primaryText: String
    public let secondaryText: String
    public let tertiaryText: String

    public let accent: String
    public let starred: String
    public let separator: String

    public let sidebarSelection: String
    public let sidebarBatchSelection: String
    public let listSelection: String
    public let rowHover: String
    public let searchHighlight: String

    public let colorScheme: ThemeColorScheme

    public var allHexTokens: [String: String] {
        [
            "windowBackground": windowBackground,
            "toolbarBackground": toolbarBackground,
            "sidebarBackground": sidebarBackground,
            "listBackground": listBackground,
            "readerBackground": readerBackground,
            "cardBackground": cardBackground,
            "cardSubtleBackground": cardSubtleBackground,
            "controlBackground": controlBackground,
            "primaryText": primaryText,
            "secondaryText": secondaryText,
            "tertiaryText": tertiaryText,
            "accent": accent,
            "starred": starred,
            "separator": separator,
            "sidebarSelection": sidebarSelection,
            "sidebarBatchSelection": sidebarBatchSelection,
            "listSelection": listSelection,
            "rowHover": rowHover,
            "searchHighlight": searchHighlight,
        ]
    }
}

/// Semantic colors used by the article image viewer. Keeping this mapping beside the reader
/// palette prevents the full-screen viewer from falling back to a platform-white surface when
/// the article is using a paper or dark reading theme.
public struct ReaderImageViewerPalette: Equatable, Sendable {
    public let background: String
    public let controlBackground: String
    public let controlForeground: String
    public let controlBorder: String
    public let feedbackBackground: String
    public let feedbackForeground: String
    public let colorScheme: ThemeColorScheme

    public init(background: String, controlBackground: String, controlForeground: String,
                controlBorder: String, feedbackBackground: String, feedbackForeground: String,
                colorScheme: ThemeColorScheme) {
        self.background = background
        self.controlBackground = controlBackground
        self.controlForeground = controlForeground
        self.controlBorder = controlBorder
        self.feedbackBackground = feedbackBackground
        self.feedbackForeground = feedbackForeground
        self.colorScheme = colorScheme
    }
}

public enum ReaderTheme: String, CaseIterable, Sendable {
    case original, sepia, gray, charcoal, black

    public var isDark: Bool { self == .charcoal || self == .black }

    public var colorScheme: ThemeColorScheme { isDark ? .dark : .light }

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

    public var palette: AppThemePalette {
        switch self {
        case .original:
            AppThemePalette(
                windowBackground: "#f4f2ed",
                toolbarBackground: "#f4f2ed",
                sidebarBackground: "#efece6",
                listBackground: "#f6f4ef",
                readerBackground: "#fbfaf8",
                cardBackground: "#f2efe8",
                cardSubtleBackground: "#f7f5ef",
                controlBackground: "#e8e4dc",
                primaryText: "#202329",
                secondaryText: "#5b616c",
                tertiaryText: "#787e89",
                accent: "#2563c9",
                starred: "#d97706",
                separator: "#dcd8ce",
                sidebarSelection: "#dce6f5",
                sidebarBatchSelection: "#c8daf3",
                listSelection: "#e2eaf6",
                rowHover: "#eae7df",
                searchHighlight: "#d6e4fb",
                colorScheme: .light
            )
        case .sepia:
            AppThemePalette(
                windowBackground: "#ece3d2",
                toolbarBackground: "#ece3d2",
                sidebarBackground: "#e6dbc7",
                listBackground: "#efe7d7",
                readerBackground: "#f5efe2",
                cardBackground: "#eae0ce",
                cardSubtleBackground: "#f1e8d8",
                controlBackground: "#dfd3bc",
                primaryText: "#2c241b",
                secondaryText: "#5e4f3f",
                tertiaryText: "#786957",
                accent: "#87512a",
                starred: "#b86b1b",
                separator: "#d6c8b0",
                sidebarSelection: "#d8c7ac",
                sidebarBatchSelection: "#ccb693",
                listSelection: "#e3d4bc",
                rowHover: "#e6dbc8",
                searchHighlight: "#e7cfa7",
                colorScheme: .light
            )
        case .gray:
            AppThemePalette(
                windowBackground: "#e3e4e7",
                toolbarBackground: "#e3e4e7",
                sidebarBackground: "#dcdee2",
                listBackground: "#e6e7ea",
                readerBackground: "#ededee",
                cardBackground: "#dfe0e4",
                cardSubtleBackground: "#e6e7e9",
                controlBackground: "#d4d6dc",
                primaryText: "#222428",
                secondaryText: "#52565e",
                tertiaryText: "#6d717b",
                accent: "#2d5fb8",
                starred: "#c9730c",
                separator: "#cbcdd4",
                sidebarSelection: "#cbd3e1",
                sidebarBatchSelection: "#b9c5da",
                listSelection: "#d6dce7",
                rowHover: "#dcdde2",
                searchHighlight: "#c8d6ee",
                colorScheme: .light
            )
        case .charcoal:
            AppThemePalette(
                windowBackground: "#181a1e",
                toolbarBackground: "#181a1e",
                sidebarBackground: "#15171b",
                listBackground: "#191b1f",
                readerBackground: "#1c1d21",
                cardBackground: "#24272e",
                cardSubtleBackground: "#202329",
                controlBackground: "#2a2e37",
                primaryText: "#e2e4e9",
                secondaryText: "#a1a7b2",
                tertiaryText: "#787f8c",
                accent: "#82b2ff",
                starred: "#f5a623",
                separator: "#2c3039",
                sidebarSelection: "#263245",
                sidebarBatchSelection: "#2f425f",
                listSelection: "#253042",
                rowHover: "#22252c",
                searchHighlight: "#2d4468",
                colorScheme: .dark
            )
        case .black:
            AppThemePalette(
                windowBackground: "#050608",
                toolbarBackground: "#07080b",
                sidebarBackground: "#090a0d",
                listBackground: "#050608",
                readerBackground: "#000000",
                cardBackground: "#121419",
                cardSubtleBackground: "#0b0c0f",
                controlBackground: "#191c22",
                primaryText: "#dcdee4",
                secondaryText: "#989eaa",
                tertiaryText: "#737a86",
                accent: "#82b2ff",
                starred: "#f5a623",
                separator: "#1e2128",
                sidebarSelection: "#1a2538",
                sidebarBatchSelection: "#233552",
                listSelection: "#172233",
                rowHover: "#13161c",
                searchHighlight: "#23395c",
                colorScheme: .dark
            )
        }
    }

    /// The image viewer uses the same reading surface as the article and semantic chrome colors
    /// for its controls. This keeps close, error, loading and feedback states legible in every
    /// light, paper, gray and dark theme.
    public var imageViewerPalette: ReaderImageViewerPalette {
        let palette = self.palette
        return ReaderImageViewerPalette(
            background: palette.readerBackground,
            controlBackground: palette.cardSubtleBackground,
            controlForeground: palette.primaryText,
            controlBorder: palette.separator,
            feedbackBackground: palette.controlBackground,
            feedbackForeground: palette.primaryText,
            colorScheme: palette.colorScheme
        )
    }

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

public enum ThemeColorMetrics {
    /// Parses a `#RRGGBB` hex string into normalized `(r, g, b)` sRGB components.
    public static func rgbComponents(hex: String) -> (red: Double, green: Double, blue: Double)? {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt64(digits, radix: 16) else { return nil }
        return (
            Double((value >> 16) & 0xff) / 255.0,
            Double((value >> 8) & 0xff) / 255.0,
            Double(value & 0xff) / 255.0
        )
    }

    /// WCAG 2.1 relative luminance in `[0, 1]`.
    public static func relativeLuminance(hex: String) -> Double? {
        guard let (r, g, b) = rgbComponents(hex: hex) else { return nil }
        func linearize(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    /// WCAG 2.1 contrast ratio in `[1, 21]`.
    public static func contrastRatio(foreground: String, background: String) -> Double? {
        guard let fg = relativeLuminance(hex: foreground),
              let bg = relativeLuminance(hex: background) else { return nil }
        return (max(fg, bg) + 0.05) / (min(fg, bg) + 0.05)
    }
}
