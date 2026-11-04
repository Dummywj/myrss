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
    private func detail(translation: String?, html: String) throws -> ArticleDetail {
        var json = try #require(JSONSerialization.jsonObject(with: Data(articleDetailJSON().utf8)) as? [String: Any])
        json["content_html"] = html
        if let translation {
            json["translation"] = try JSONSerialization.jsonObject(with: Data(translation.utf8), options: .fragmentsAllowed)
        }
        return try JSONCoding.decoder().decode(ArticleDetail.self, from: JSONSerialization.data(withJSONObject: json))
    }

    @Test func doneTranslationDecodesAndFollowsIndexedBlocks() throws {
        let html = #"<h2 data-block-index="0">Title</h2><p>Unindexed</p><p data-block-index="1">One <b>bold</b></p><ul><li data-block-index="2">Item<ul><li>Nested item</li></ul></li></ul><blockquote data-block-index="3"><p>Quote</p></blockquote><figure><img src='x'><figcaption data-block-index="4">Caption</figcaption></figure>"#
        let detail = try detail(translation: #"{"lang":"zh-CN","status":"done","blocks":[{"index":0,"source_text":"Title","translated_text":"标题"},{"index":1,"source_text":"One bold","translated_text":"一 <&>"},{"index":2,"source_text":"Item Nested item","translated_text":"项目"},{"index":3,"source_text":"Quote","translated_text":"引文"},{"index":4,"source_text":"Caption","translated_text":"图注"}]}"#, html: html)
        let translation = try #require(detail.translation)
        #expect(translation.lang == "zh-CN")
        #expect(translation.status == .done)
        #expect(translation.blocks.map(\.index) == [0, 1, 2, 3, 4])
        #expect(translation.blocks[1].sourceText == "One bold")
        let out = ArticleHTML.interleaveTranslations(in: try #require(detail.contentHtml), blocks: translation.blocks)
        #expect(out == #"<h2 data-block-index="0">Title</h2><p class="tr" lang="zh-CN">标题</p><p>Unindexed</p><p data-block-index="1">One <b>bold</b></p><p class="tr" lang="zh-CN">一 &lt;&amp;&gt;</p><ul><li data-block-index="2">Item<ul><li>Nested item</li></ul></li><p class="tr" lang="zh-CN">项目</p></ul><blockquote data-block-index="3"><p>Quote</p></blockquote><p class="tr" lang="zh-CN">引文</p><figure><img src='x'><figcaption data-block-index="4">Caption</figcaption><p class="tr" lang="zh-CN">图注</p></figure>"#)
    }

    @Test func partialTranslationSkipsNullsAndUsesIndicesRatherThanArrayPositions() throws {
        let html = #"<p data-block-index='0'>😀 One</p><p data-block-index='1'>Two</p><h3 data-block-index='3'>Three</h3>"#
        let detail = try detail(translation: #"{"lang":"zh-CN","status":"partial","blocks":[{"index":3,"source_text":"Three","translated_text":"三"},{"index":0,"source_text":"One","translated_text":null},{"index":1,"source_text":"Two","translated_text":"二"},{"index":99,"source_text":"Absent","translated_text":"缺失"}]}"#, html: html)
        let translation = try #require(detail.translation)
        #expect(translation.status == .partial)
        #expect(translation.blocks[1].translatedText == nil)
        #expect(ArticleHTML.interleaveTranslations(in: html, blocks: translation.blocks) == #"<p data-block-index='0'>😀 One</p><p data-block-index='1'>Two</p><p class="tr" lang="zh-CN">二</p><h3 data-block-index='3'>Three</h3><p class="tr" lang="zh-CN">三</p>"#)
    }

    @Test func nullAndMissingTranslationKeepOriginalContent() throws {
        let html = "<p>Original</p>"
        for value in [nil, "null"] as [String?] {
            let detail = try detail(translation: value, html: html)
            #expect(detail.translation == nil)
            #expect(ArticlePresentation.readerHTML(detail: detail) == html)
        }
        #expect(ArticleHTML.interleaveTranslations(in: html, blocks: []) == html)
        #expect(ArticleHTML.interleaveTranslations(in: html, blocks: [.init(index: 0, sourceText: "Original", translatedText: "原文")]) == html)
    }

    @Test(arguments: ["failed", "pending"])
    func remainingStatusesDecodeWithoutInventingTranslations(status: String) throws {
        let html = #"<p data-block-index="0">Original</p>"#
        let payload = """
        {"lang":"zh-CN","status":"\(status)","blocks":[{"index":0,"source_text":"Original","translated_text":null}]}
        """
        let detail = try detail(translation: payload, html: html)
        let translation = try #require(detail.translation)
        #expect(translation.status.rawValue == status)
        #expect(ArticleHTML.interleaveTranslations(in: html, blocks: translation.blocks) == html)
    }
}
