import Foundation
import Testing
@testable import MyRSSKit

@Suite("Summary-only display hint")
struct ArticleContentTests {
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

    @Test(arguments: [
        (nil, "Python news", "Python news", true),
        (nil, " Python \nnews ", "Python news", true),
        (nil, "Python", "Python news and releases", true),
        ("<p>Python <b>news</b></p>", nil, "Python news", true),
        ("<p>Python &amp; news &#x1F40D;</p>", nil, "Python & news 🐍", true),
        (nil, "This feed excerpt is cut off...", "Different summary", true),
        ("<p>A short excerpt…</p>", nil, "", true),
        (nil, "Summary. The article continues with the full story.", "Summary.", false),
        ("<p>Summary.</p><p>The complete article continues here.</p>", "Summary.", "Summary.", false),
        ("<ul><li><a href='https://news.test'>Article</a></li><li><a href='https://comments.test'>Comments</a></li></ul>", nil, "A linked story", false),
        (nil, nil, "Python news", false),
        ("  ", "\n ", "Python news", false),
        (nil, "", "", false),
        (nil, String(repeating: "Full story. ", count: 60) + "…", "Summary.", false),
    ] as [(String?, String?, String, Bool)])
    func detectsOnlySupportedSummaryEvidence(_ value: (String?, String?, String, Bool)) {
        #expect(ArticleContent.isSummaryOnly(contentHtml: value.0, contentText: value.1, summary: value.2) == value.3)
    }
}
