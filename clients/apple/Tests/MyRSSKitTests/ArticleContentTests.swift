import Foundation
import Testing
@testable import MyRSSKit

@Suite("Reader content hints")
struct ArticleContentTests {
    @Test func platformPresentationUsesCoversBadgesAndLegacyFallbacks() throws {
        func decode(_ extras: String = "") throws -> Article {
            try JSONCoding.decoder().decode(Article.self, from: Data((String(articleJSON().dropLast()) + extras + "}").utf8))
        }
        let video = try decode(#", "media_kind":"video", "platform":"bilibili", "cover_image_url":"https://img.test/cover.jpg""#)
        #expect(ArticlePresentation.coverURL(for: video) == "https://img.test/cover.jpg")
        let zhihu = try decode(#", "platform":"zhihu", "content_type":"answer", "content_html":"<p>x</p><img src='https://img.test/first.jpg'>""#)
        #expect(ArticlePresentation.typeBadge(for: zhihu) == "回答")
        #expect(ArticlePresentation.coverURL(for: zhihu) == "https://img.test/first.jpg")
        let legacy = try decode()
        #expect(ArticlePresentation.coverURL(for: legacy) == nil)
        #expect(ArticlePresentation.typeBadge(for: legacy) == nil)
        let future = try decode(#", "platform":"zhihu", "content_type":"future_type""#)
        #expect(ArticlePresentation.typeBadge(for: future) == "future_type")
        let unspecified = try decode(#", "platform":"zhihu""#)
        #expect(ArticlePresentation.typeBadge(for: unspecified) == "动态")
        let upvote = try decode(#", "platform":"zhihu", "content_type":"upvote""#)
        #expect(ArticlePresentation.typeBadge(for: upvote) == "赞同")
        let labelled = try decode(#", "platform":"zhihu", "content_type":"upvote", "content_type_label":"赞同了回答""#)
        #expect(ArticlePresentation.typeBadge(for: labelled) == "赞同了回答")
        let text = try decode(#", "platform":"bilibili", "media_kind":"text""#)
        #expect(!ArticlePresentation.isVideo(text))
    }

    @Test func readerImagesUseLazyProxyAndResolveRelativeSources() throws {
        let rewritten = ArticleHTML.proxyImages(in: #"<p>正文</p><img src="/cover.jpg?a=1&amp;b=2" srcset="https://other.test/a 2x"><img data-src='https://img.test/full.png' src='placeholder.png'>"#, baseURL: URL(string: "https://news.test/post"))
        #expect(rewritten.contains("loading=\"lazy\""))
        #expect(!rewritten.contains("srcset="))
        #expect(rewritten.contains("myrss-image://proxy?url="))
        #expect(rewritten.contains("https://news.test/cover.jpg"))
        #expect(!rewritten.contains("placeholder.png"))
        #expect(ArticleHTML.proxyImages(in: "<p>No images</p>") == "<p>No images</p>")
        #expect(ArticleHTML.firstImageURL(in: "<img src='data:image/png,x'><img src='https://img.test/valid?a=1&amp;b=2'>") == "https://img.test/valid?a=1&b=2")
    }

    @Test func introductionKindsUseExactSiteHosts() {
        #expect(ArticleContent.introduction(for: "https://www.bilibili.com/video/BV123")?.title == "视频简介")
        #expect(ArticleContent.introduction(for: "https://zhuanlan.zhihu.com/p/123")?.title == "文章简介")
        #expect(ArticleContent.introduction(for: "https://bilibili.com.evil.test/video/BV123") == nil)
        #expect(ArticleContent.introduction(for: "https://news.test/post") == nil)
    }

    @Test func introductionRemovesOnlyLeadingHeadingAndKeepsEmptyBodyEmpty() throws {
        func detail(_ body: String?, summary: String = "") throws -> ArticleDetail {
            var json = try #require(JSONSerialization.jsonObject(with: Data(articleDetailJSON().utf8)) as? [String: Any])
            json["content_text"] = body ?? NSNull()
            json["summary"] = summary
            return try JSONCoding.decoder().decode(ArticleDetail.self, from: JSONSerialization.data(withJSONObject: json))
        }
        #expect(ArticleContent.introductionText(try detail("页面摘要（非完整正文）\n\n真实简介")) == "真实简介")
        #expect(ArticleContent.introductionText(try detail("视频简介\n\n真实视频介绍")) == "真实视频介绍")
        #expect(ArticleContent.introductionText(try detail("这里讨论文章简介的写法")) == "这里讨论文章简介的写法")
        #expect(ArticleContent.introductionText(try detail("", summary: "列表中的日期不应冒充简介")) == "")
        #expect(ArticleContent.introductionText(try detail(nil)) == "")
    }

    @Test func leadShowsSummaryOnlyWhenItDiffersFromBody() throws {
        func detail(summary: String, html: String?, text: String? = nil) throws -> ArticleDetail {
            var json = try #require(JSONSerialization.jsonObject(with: Data(articleDetailJSON().utf8)) as? [String: Any])
            json["summary"] = summary
            json["content_html"] = html ?? NSNull()
            json["content_text"] = text ?? NSNull()
            return try JSONCoding.decoder().decode(ArticleDetail.self, from: JSONSerialization.data(withJSONObject: json))
        }
        #expect(ArticleContent.lead(try detail(summary: "一句话总结", html: "<p>完全不同的完整正文。</p>")) == "一句话总结")
        #expect(ArticleContent.lead(try detail(summary: "一句话总结", html: nil, text: "完整正文")) == "一句话总结")
        #expect(ArticleContent.lead(try detail(summary: "一句话总结", html: "<h2>文章简介</h2><p>开头 一句话总结 结尾</p>")) == nil)
        #expect(ArticleContent.lead(try detail(summary: "正文开头…", html: "<p>正文开头继续更多内容</p>")) == nil)
        #expect(ArticleContent.lead(try detail(summary: "视频简介\n真实简介", html: "<p>别的内容</p>")) == "真实简介")
        #expect(ArticleContent.lead(try detail(summary: "", html: "<p>正文</p>")) == nil)
        #expect(ArticleContent.lead(try detail(summary: "只有摘要", html: nil)) == nil)
    }
}

@Suite("Reader translations")
struct ReaderTranslationTests {
    @Test func translationsFollowTheirParagraphsAndSkipGaps() {
        let html = "<h2>T</h2><p>One</p><p> </p><p>Two <b>bold</b></p><p><img src='x'></p><p>Three</p>"
        let out = ArticleHTML.interleaveTranslations(in: html, blocks: ["一", nil, "三 <&>"])
        #expect(out == "<h2>T</h2><p>One</p><p class=\"tr\" lang=\"zh-CN\">一</p><p> </p><p>Two <b>bold</b></p><p><img src='x'></p><p>Three</p><p class=\"tr\" lang=\"zh-CN\">三 &lt;&amp;&gt;</p>")
        #expect(ArticleHTML.interleaveTranslations(in: html, blocks: []) == html)
        #expect(ArticleHTML.interleaveTranslations(in: "<p>Solo</p>", blocks: ["甲", "乙"]).hasSuffix("甲</p>"))
    }

    @Test func detailDecodesOptionalTranslationsAndIgnoresMalformedOnes() throws {
        func decode(_ extras: String) throws -> ArticleDetail {
            let base = String(articleJSON().dropLast())
            return try JSONCoding.decoder().decode(ArticleDetail.self, from: Data((base + #", "content_source":"feed""# + extras + "}").utf8))
        }
        #expect(try decode("").translations == nil)
        #expect(try decode(#", "translation_blocks":["一", null, {"text":"三"}, {"translation":"四"}]"#).translations == ["一", nil, "三", "四"])
        #expect(try decode(#", "translation_blocks":"nonsense""#).translations == nil)
    }
}
