import Testing
@testable import MyRSSKit

@Suite("Reader typography")
struct ReaderTypographyTests {
    @Test func stripsInlineLayoutButKeepsContentAttributes() {
        let html = ArticleHTML.normalizeSource(#"<div style="width:900px"><table width="1200" style="x:y"><tr><td colspan="2" align="left" data-block-index="3">a</td></tr></table><img src="https://a.test/i.png" width="1080" height='720' data-rawwidth="1080" alt="图"></div>"#)
        #expect(!html.contains("style=") && !html.contains("width") && !html.contains("height") && !html.contains("align"))
        #expect(html.contains(#"colspan="2""#) && html.contains(#"data-block-index="3""#) && html.contains(#"src="https://a.test/i.png""#) && html.contains(#"alt="图""#))
    }

    @Test func removesEmptyBlocksAndBreakRuns() {
        let html = ArticleHTML.normalizeSource("<p>甲</p><p><br></p><p>&nbsp;</p><div><p> </p></div><p>乙<br><br><br><br>丙</p>")
        #expect(html == "<p>甲</p><p>乙<br><br>丙</p>")
    }

    @Test func removesTrailingAndLeadingBlanks() {
        let html = ArticleHTML.normalizeSource("<br>\n<p>正文</p><p><br></p><p>&nbsp;</p><div></div><br><br>")
        #expect(html == "<p>正文</p>")
    }

    @Test func keepsHackerNewsFooterAfterNormalizing() {
        let html = ArticleHTML.readerBody(html: "<p>x</p><p style=\"margin:0\"><em>Points: 12 · # Comments: 3 · <a href=\"https://news.ycombinator.com/item?id=1\">Comments</a></em></p>\n<p><br></p>")
        #expect(html.contains("<footer class=\"hn-meta\">") && !html.hasSuffix("</p>"))
    }

    @Test func documentConstrainsWidthForPhoneAndDesktop() {
        let html = ArticleHTML.document(body: "<p>x</p>", fontSize: 17, dark: false)
        #expect(html.contains("--pad: 20px") && html.contains("(min-width: 600px)") && html.contains("(min-width: 1000px)"))
        #expect(html.contains("body * { max-width: 100%") && !html.contains("min-height") && !html.contains("100vh"))
    }
}
