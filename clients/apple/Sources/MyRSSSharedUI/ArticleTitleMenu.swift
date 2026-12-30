import MyRSSKit
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@MainActor
public enum ArticleTitleMenu {
    public static func displayedTitle(for article: Article) -> String {
        let title = ArticlePresentation.displayTitle(for: article, showTranslation: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "无标题" : title
    }

    public static func copyButton(for article: Article) -> some View {
        Button {
            copyTitle(for: article)
        } label: {
            Label("复制标题", systemImage: "doc.on.doc")
        }
    }

    #if os(macOS)
    static func copyTitle(for article: Article, to pasteboard: NSPasteboard = .general) {
        pasteboard.clearContents()
        pasteboard.setString(displayedTitle(for: article), forType: .string)
    }
    #elseif os(iOS)
    static func copyTitle(for article: Article, to pasteboard: UIPasteboard = .general) {
        pasteboard.string = displayedTitle(for: article)
    }
    #endif
}
