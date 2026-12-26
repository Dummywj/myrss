import MyRSSKit
import SwiftUI

/// Shared layout and color constants for the reading surfaces and unified app chrome.
package enum Theme {
    /// Header and fallback text share the web view's measure (38em of the 18pt desktop body, see
    /// docs/reader-typography.md) so the title lines up with the body.
    package static let readerWidth: CGFloat = 684
    #if os(iOS)
    package static let readerInset: CGFloat = 20
    #else
    package static let readerInset: CGFloat = 32
    #endif
    package static let coverRadius: CGFloat = 8

    package static func readerBackground(_ scheme: ColorScheme) -> Color {
        Color(hex: ArticleHTML.readerBackground(dark: scheme == .dark))
    }
}

extension Color {
    package init(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt64(digits, radix: 16) ?? 0
        if digits.count == 8 {
            self.init(.sRGB,
                      red: Double((value >> 24) & 0xff) / 255,
                      green: Double((value >> 16) & 0xff) / 255,
                      blue: Double((value >> 8) & 0xff) / 255,
                      opacity: Double(value & 0xff) / 255)
        } else {
            self.init(.sRGB,
                      red: Double((value >> 16) & 0xff) / 255,
                      green: Double((value >> 8) & 0xff) / 255,
                      blue: Double(value & 0xff) / 255,
                      opacity: 1)
        }
    }
}

package extension ThemeColorScheme {
    var swiftUIColorScheme: ColorScheme {
        switch self {
        case .light: .light
        case .dark: .dark
        }
    }
}

package extension AppThemePalette {
    var windowBackgroundColor: Color { Color(hex: windowBackground) }
    var toolbarBackgroundColor: Color { Color(hex: toolbarBackground) }
    var sidebarBackgroundColor: Color { Color(hex: sidebarBackground) }
    var listBackgroundColor: Color { Color(hex: listBackground) }
    var readerBackgroundColor: Color { Color(hex: readerBackground) }

    var cardBackgroundColor: Color { Color(hex: cardBackground) }
    var cardSubtleBackgroundColor: Color { Color(hex: cardSubtleBackground) }
    var controlBackgroundColor: Color { Color(hex: controlBackground) }

    var primaryTextColor: Color { Color(hex: primaryText) }
    var secondaryTextColor: Color { Color(hex: secondaryText) }
    var tertiaryTextColor: Color { Color(hex: tertiaryText) }

    var accentColor: Color { Color(hex: accent) }
    var starredColor: Color { Color(hex: starred) }
    var separatorColor: Color { Color(hex: separator) }

    var sidebarSelectionColor: Color { Color(hex: sidebarSelection) }
    var sidebarBatchSelectionColor: Color { Color(hex: sidebarBatchSelection) }
    var listSelectionColor: Color { Color(hex: listSelection) }
    var rowHoverColor: Color { Color(hex: rowHover) }
    var searchHighlightColor: Color { Color(hex: searchHighlight) }

    var swiftUIColorScheme: ColorScheme { colorScheme.swiftUIColorScheme }
}

package extension ClientPreferences {
    var preferredColorScheme: ColorScheme? {
        preferredThemeColorScheme?.swiftUIColorScheme
    }
}

/// Hairline divider tinted by the active theme's separator token instead of system gray.
package struct ThemeDivider: View {
    package enum Axis { case horizontal, vertical }

    @Environment(\.readerTheme) private var theme
    private let axis: Axis
    private let opacity: Double

    package init(axis: Axis = .horizontal, opacity: Double = 1) {
        self.axis = axis
        self.opacity = opacity
    }

    package var body: some View {
        let color = theme.palette.separatorColor.opacity(opacity)
        switch axis {
        case .horizontal:
            color.frame(height: 1)
        case .vertical:
            color.frame(width: 1)
        }
    }
}

/// Small rounded label for content types such as 知乎 回答 / 文章.
package struct TypeBadge: View {
    @Environment(\.readerTheme) private var theme
    package init(text: String) { self.text = text }
    package let text: String
    package var body: some View {
        let palette = theme.palette
        Text(text).font(.caption2.weight(.medium)).foregroundStyle(palette.secondaryTextColor)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(palette.controlBackgroundColor, in: Capsule())
    }
}

package extension View {
    /// Applies `.listRowSeparatorTint` on iOS while avoiding a macOS SwiftUI `ListTableRowView`
    /// crash when `setSeparatorColor:` runs before row columns are attached.
    @ViewBuilder
    func themedListRowSeparator(_ color: Color) -> some View {
        #if os(iOS)
        listRowSeparatorTint(color)
        #else
        self
        #endif
    }
}
