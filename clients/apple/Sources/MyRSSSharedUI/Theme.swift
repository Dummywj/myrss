import MyRSSKit
import SwiftUI

/// Shared layout and color constants for the reading surfaces.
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
        self.init(.sRGB, red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255,
                  blue: Double(value & 0xff) / 255, opacity: 1)
    }
}

/// Small rounded label for content types such as 知乎 回答 / 文章.
package struct TypeBadge: View {
    package init(text: String) { self.text = text }
    package let text: String
    package var body: some View {
        Text(text).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(.quaternary.opacity(0.7), in: Capsule())
    }
}
