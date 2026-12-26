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

    @Test func listCoverVariantsMatchRowSizeAndPreserveExternalSources() throws {
        func decode(_ extras: String) throws -> Article {
            try JSONCoding.decoder().decode(Article.self, from: Data((String(articleJSON().dropLast()) + extras + "}").utf8))
        }
        let regular = try decode(#", "cover_image_url":"/api/v1/images/regular.jpg""#)
        let video = try decode(#", "media_kind":"video", "cover_image_url":"https://rss.test/api/v1/images/video.jpg""#)
        let external = try decode(#", "cover_image_url":"https://cdn.test/cover.jpg?x=1""#)
        #expect(ArticlePresentation.coverThumbnailURL(for: regular) == "/api/v1/images/regular.jpg?w=240")
        #expect(ArticlePresentation.coverThumbnailURL(for: video) == "https://rss.test/api/v1/images/video.jpg?w=480")
        #expect(ArticlePresentation.coverThumbnailURL(for: external) == "https://cdn.test/cover.jpg?x=1")
    }

    @Test func sourceURLPrefersArticleURLAndFallsBackOnlyForGitHubDigests() throws {
        func sourceURL(_ url: String?, contentType: String? = nil) throws -> String? {
            var payload = try #require(JSONSerialization.jsonObject(with: Data(articleJSON().utf8)) as? [String: Any])
            payload["url"] = url
            payload["content_type"] = contentType
            let article = try JSONCoding.decoder().decode(Article.self, from: JSONSerialization.data(withJSONObject: payload))
            return ArticlePresentation.sourceURL(for: article)?.absoluteString
        }
        #expect(try sourceURL("https://article.test/post", contentType: "github-digest") == "https://article.test/post")
        #expect(try sourceURL("http://article.test/post?q=1") == "http://article.test/post?q=1")
        #expect(try sourceURL(nil, contentType: "GITHUB-DIGEST") == "https://github.com/trending?since=weekly")
        #expect(try sourceURL("about:blank", contentType: "github-digest") == "https://github.com/trending?since=weekly")
        for url in [nil, "", "javascript:alert(1)", "file:///tmp/article", "/relative", "https:missing-host"] {
            #expect(try sourceURL(url) == nil)
        }
    }

    @Test func serverImagePathsSurviveProxyingAndCovers() throws {
        let rewritten = ArticleHTML.proxyImages(in: #"<img src="/api/v1/images/ab12.webp"><img src="https://rss.test/api/v1/images/cd.png">"#, baseURL: URL(string: "https://news.test/post"))
        #expect(rewritten.contains("myrss-image://proxy?url=/api/v1/images/ab12.webp"))
        #expect(!rewritten.contains("news.test"))
        #expect(rewritten.contains("https://rss.test/api/v1/images/cd.png"))
        #expect(ArticleHTML.firstImageURL(in: #"<img src="/api/v1/images/ab12.webp">"#) == "/api/v1/images/ab12.webp")
        #expect(!ArticleHTML.isServerImagePath("/api/v1/images/../me"))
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
        // A translated summary is shown, but redundancy is judged on the original summary and body.
        #expect(ArticleContent.lead(try detail(summary: "One line.", html: "<p>Different body.</p>"), summary: "一句话。") == "一句话。")
        #expect(ArticleContent.lead(try detail(summary: "One line.", html: "<p>One line. More.</p>"), summary: "一句话。") == nil)
        #expect(ArticleContent.lead(try detail(summary: "正文开头…", html: "<p>正文开头继续更多内容</p>")) == nil)
        #expect(ArticleContent.lead(try detail(summary: "视频简介\n真实简介", html: "<p>别的内容</p>")) == "真实简介")
        #expect(ArticleContent.lead(try detail(summary: "", html: "<p>正文</p>")) == nil)
        #expect(ArticleContent.lead(try detail(summary: "只有摘要", html: nil)) == nil)
    }
}

@Suite("Reader translations")
struct ReaderTranslationTests {
    @Test(arguments: [
        (#", "model": "qwen3.8-flash""#, "qwen3.8-flash"),
        (#", "model": null"#, nil),
        ("", nil),
    ] as [(String, String?)])
    func decodesOptionalTranslationModel(field: String, expected: String?) throws {
        let json = #"{"lang":"zh-CN","status":"done","blocks":[]\#(field)}"#
        let translation = try JSONCoding.decoder().decode(ArticleTranslation.self, from: Data(json.utf8))
        #expect(translation.model == expected)
    }

    @Test(arguments: [
        (" \tclaude-haiku-5-5\n", "claude-haiku-5-5"),
        (" \t\n", nil),
        ("", nil),
        (nil, nil),
    ] as [(String?, String?)])
    func showsOnlyNonblankModelNamesInTranslationMode(model: String?, expected: String?) {
        let translation = ArticleTranslation(lang: "zh-CN", status: .done, blocks: [], model: model)
        #expect(ArticlePresentation.readerTranslationModel(translation, showingTranslation: true) == expected)
        #expect(ArticlePresentation.readerTranslationModel(translation, showingTranslation: false) == nil)
    }

    @Test func missingTranslationModelProducesNoLabel() {
        let translation = ArticleTranslation(lang: "zh-CN", status: .done, blocks: [])
        #expect(ArticlePresentation.readerTranslationModel(translation, showingTranslation: true) == nil)
        #expect(ArticlePresentation.readerTranslationModel(nil, showingTranslation: true) == nil)
    }

    @Test func readerHeaderModelSupportsTranslationAndGenerationModelFallback() throws {
        func makeDetail(translationModel: String? = nil, generationModel: String? = nil, includeGenerationKey: Bool = true) throws -> ArticleDetail {
            var payload = try #require(JSONSerialization.jsonObject(with: Data(articleDetailJSON().utf8)) as? [String: Any])
            payload["content_html"] = "<p>Original</p>"
            if let translationModel {
                payload["content_html_zh"] = "<p>译文</p>"
                payload["translation"] = ["lang": "zh-CN", "status": "done", "blocks": [], "model": translationModel] as [String: Any]
            }
            if includeGenerationKey {
                payload["generation_model"] = generationModel ?? NSNull()
            }
            return try JSONCoding.decoder().decode(ArticleDetail.self, from: JSONSerialization.data(withJSONObject: payload))
        }

        // Legacy payload without generation_model decodes cleanly as nil.
        let legacy = try makeDetail(includeGenerationKey: false)
        #expect(legacy.generationModel == nil)
        #expect(ArticlePresentation.readerHeaderModel(detail: legacy, showingTranslation: false) == nil)

        // Normal translated article shows translation.model in translation mode, hides it in original mode.
        let translated = try makeDetail(translationModel: "qwen3.8-flash", includeGenerationKey: false)
        #expect(ArticlePresentation.readerHeaderModel(detail: translated, showingTranslation: true) == "qwen3.8-flash")
        #expect(ArticlePresentation.readerHeaderModel(detail: translated, showingTranslation: false) == nil)

        // Native Chinese column-lesson article falls back to generation_model.
        let lesson = try makeDetail(generationModel: " Gemini Helium \n")
        #expect(lesson.generationModel == " Gemini Helium \n")
        #expect(ArticlePresentation.readerHeaderModel(detail: lesson, showingTranslation: false) == "Gemini Helium")
        #expect(ArticlePresentation.readerHeaderModel(detail: lesson, showingTranslation: true) == "Gemini Helium")

        // Blank generation_model produces nil.
        let blank = try makeDetail(generationModel: "  \t\n")
        #expect(ArticlePresentation.readerHeaderModel(detail: blank, showingTranslation: false) == nil)
        #expect(ArticlePresentation.readerHeaderModel(detail: nil, showingTranslation: true) == nil)
    }

    @Test func bothPlatformsWireReaderHeaderModelIntoReaderHeaderView() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let mac = try String(contentsOf: sources.appendingPathComponent("MyRSSMacUI/ArticleReaderView.swift"), encoding: .utf8)
        let ios = try String(contentsOf: sources.appendingPathComponent("MyRSSiOSUI/Reader/ArticleReaderView.swift"), encoding: .utf8)
        #expect(mac.contains("ArticlePresentation.readerHeaderModel("))
        #expect(ios.contains("ArticlePresentation.readerHeaderModel("))
        #expect(ios.contains("translationModel:"))
    }

    @Test(arguments: ["done", "partial", "pending", "failed"])
    func completeHTMLIsExclusiveAndPreferenceCanSelectOriginal(status: String) throws {
        let detail = try chineseDetail(status: status)
        let chinese = try #require(detail.contentHtmlZh)
        #expect(ArticlePresentation.hasDistinctTranslation(detail: detail))
        #expect(ArticlePresentation.readerHTML(detail: detail, showTranslation: true) == chinese)
        #expect(ArticlePresentation.readerHTML(detail: detail, showTranslation: false) == detail.contentHtml)
        #expect(detail.article.title == "A quieter way to read")
        #expect(detail.translation?.status.rawValue == status)
        #expect(chinese.contains("<figure>"))
        #expect(!chinese.contains("Original English paragraph"))
    }

    @Test func optionalOrEmptyChineseFallsBackWithoutInterleaving() throws {
        for value in [nil, NSNull(), "", "  "] as [Any?] {
            var payload = try #require(JSONSerialization.jsonObject(with: Data(articleDetailJSON().utf8)) as? [String: Any])
            payload["content_html"] = "<p>Original</p>"
            payload["content_html_zh"] = value
            let detail = try JSONCoding.decoder().decode(ArticleDetail.self, from: JSONSerialization.data(withJSONObject: payload))
            #expect(detail.availableChineseHTML == nil)
            #expect(!ArticlePresentation.hasDistinctTranslation(detail: detail))
            #expect(ArticlePresentation.readerHTML(detail: detail, showTranslation: true) == "<p>Original</p>")
        }
    }

    @Test func identicalChineseBodyNeedsADistinctTitleForAToggle() throws {
        func digest(titleZh: String?) throws -> ArticleDetail {
            var payload = try #require(JSONSerialization.jsonObject(with: Data(articleDetailJSON().utf8)) as? [String: Any])
            payload["content_type"] = "github-digest"
            payload["title"] = "GitHub 热门"
            payload["title_zh"] = titleZh
            payload["content_html"] = "<p>GitHub 热门</p>"
            payload["content_html_zh"] = " \n<p>GitHub 热门</p>\n"
            return try JSONCoding.decoder().decode(ArticleDetail.self, from: JSONSerialization.data(withJSONObject: payload))
        }
        for title in [nil, "", " GitHub 热门 "] {
            #expect(try !ArticlePresentation.hasDistinctTranslation(detail: digest(titleZh: title)))
        }
        #expect(try ArticlePresentation.hasDistinctTranslation(detail: digest(titleZh: "GitHub 热门项目")))
    }
}

func chineseDetail(status: String = "done") throws -> ArticleDetail {
    let url = Bundle.module.url(forResource: "zh-detail", withExtension: "json", subdirectory: "Fixtures")!
    var payload = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    payload["translation"] = ["lang": "zh-CN", "status": status, "blocks": []] as [String: Any]
    return try JSONCoding.decoder().decode(ArticleDetail.self, from: JSONSerialization.data(withJSONObject: payload))
}
