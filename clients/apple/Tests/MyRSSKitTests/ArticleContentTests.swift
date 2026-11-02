import Testing
@testable import MyRSSKit

@Suite("Summary-only display hint")
struct ArticleContentTests {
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
