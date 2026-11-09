import Foundation
import Testing
@testable import MyRSSKit

@Suite("Article title translation")
struct ArticleTitleTranslationTests {
    @Test(arguments: ["\"title_zh\":\"中文标题\",", "\"title_zh\":null,", ""])
    func articleDecodesOptionalChineseTitle(field: String) throws {
        let json = #"{"id":"a1","feed_id":"f1","subscription_id":null,"title":"English title",\#(field)"url":null,"author":null,"published_at":null,"first_seen_at":"2026-11-02T08:00:00Z","summary":"","is_read":false,"is_starred":false}"#
        let article = try JSONCoding.decoder().decode(Article.self, from: Data(json.utf8))
        #expect(article.titleZh == (field.contains("中文标题") ? "中文标题" : nil))
        #expect(ArticlePresentation.displayTitle(for: article, showTranslation: true) == (field.contains("中文标题") ? "中文标题" : "English title"))
        #expect(ArticlePresentation.displayTitle(for: article, showTranslation: false) == "English title")
    }

    @Test(arguments: ["\"summary_zh\":\"中文摘要\",", "\"summary_zh\":null,", ""])
    func articleDecodesOptionalChineseSummary(field: String) throws {
        let json = #"{"id":"a1","feed_id":"f1","subscription_id":null,"title":"English title","url":null,"author":null,"published_at":null,"first_seen_at":"2026-11-02T08:00:00Z","summary":"Original summary",\#(field)"is_read":false,"is_starred":false}"#
        let article = try JSONCoding.decoder().decode(Article.self, from: Data(json.utf8))
        let translated = field.contains("中文摘要")
        #expect(article.summaryZh == (translated ? "中文摘要" : nil))
        #expect(ArticlePresentation.displaySummary(for: article, showTranslation: true) == (translated ? "中文摘要" : "Original summary"))
        #expect(ArticlePresentation.displaySummary(for: article, showTranslation: false) == "Original summary")
    }

    @Test func ignoresBlankChineseTitle() throws {
        let json = #"{"id":"a1","feed_id":"f1","subscription_id":null,"title":"English title","title_zh":"  \n ","url":null,"author":null,"published_at":null,"first_seen_at":"2026-11-02T08:00:00Z","summary":"","is_read":false,"is_starred":false}"#
        let article = try JSONCoding.decoder().decode(Article.self, from: Data(json.utf8))
        #expect(ArticlePresentation.displayTitle(for: article, showTranslation: true) == "English title")
    }

    @Test func detailDecodesTitleTranslation() throws {
        let json = #"{"id":"a1","feed_id":"f1","subscription_id":null,"title":"English title","title_zh":"中文标题","url":null,"author":null,"published_at":null,"first_seen_at":"2026-11-02T08:00:00Z","summary":"","is_read":false,"is_starred":false,"content_html":null,"content_text":null,"content_source":"none"}"#
        let detail = try JSONCoding.decoder().decode(ArticleDetail.self, from: Data(json.utf8))
        #expect(detail.article.titleZh == "中文标题")
    }
}
