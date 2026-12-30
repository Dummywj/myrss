import Foundation
import Testing
import MyRSSKit
@testable import MyRSSSharedUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@MainActor
struct ArticleTitleMenuTests {
    @Test func displayedTitlePrefersTranslationAndFallsBackToOriginal() throws {
        let translated = try makeArticle(title: " Original ", translation: "  中文标题\n")
        let untranslated = try makeArticle(title: "\n Original  ", translation: " \t ")
        let untitled = try makeArticle(title: " \n ", translation: nil)

        #expect(ArticleTitleMenu.displayedTitle(for: translated) == "中文标题")
        #expect(ArticleTitleMenu.displayedTitle(for: untranslated) == "Original")
        #expect(ArticleTitleMenu.displayedTitle(for: untitled) == "无标题")
    }

    @Test func copyReplacesPasteboardContentsWithDisplayedTitle() throws {
        let article = try makeArticle(title: "Original", translation: " 中文标题 ")
        #if os(macOS)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        pasteboard.setString("Previous value", forType: .string)
        pasteboard.setString("<p>Previous value</p>", forType: .html)
        ArticleTitleMenu.copyTitle(for: article, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "中文标题")
        #expect(pasteboard.string(forType: .html) == nil)
        #elseif os(iOS)
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        pasteboard.string = "Previous value"
        ArticleTitleMenu.copyTitle(for: article, to: pasteboard)
        #expect(pasteboard.string == "中文标题")
        #endif
    }

    private func makeArticle(title: String, translation: String?) throws -> Article {
        var value = try #require(JSONSerialization.jsonObject(with: Data(articleJSON().utf8)) as? [String: Any])
        value["title"] = title
        value["title_zh"] = translation
        return try JSONCoding.decoder().decode(Article.self, from: JSONSerialization.data(withJSONObject: value))
    }
}
