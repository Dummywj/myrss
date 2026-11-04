import MyRSSKit
import SwiftUI

/// Shared layout and color constants for the reading surfaces.
enum Theme {
    /// Header and fallback text share the web view's measure so the title lines up with the body.
    static let readerWidth: CGFloat = 770
    static let readerInset: CGFloat = 28
    static let coverRadius: CGFloat = 8

    static func readerBackground(_ scheme: ColorScheme) -> Color {
        Color(hex: ArticleHTML.readerBackground(dark: scheme == .dark))
    }
}

extension Color {
    init(hex: String) {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt64(digits, radix: 16) ?? 0
        self.init(.sRGB, red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255,
                  blue: Double(value & 0xff) / 255, opacity: 1)
    }
}

/// Small rounded label for content types such as 知乎 回答 / 文章.
struct TypeBadge: View {
    let text: String
    var body: some View {
        Text(text).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            .padding(.horizontal, 6).padding(.vertical, 1.5)
            .background(.quaternary.opacity(0.7), in: Capsule())
    }
}

/// Reader display preferences stored in UserDefaults.
enum ReaderPreferences {
    static let showTranslationKey = "MyRSS.Reader.ShowTranslation"
}
