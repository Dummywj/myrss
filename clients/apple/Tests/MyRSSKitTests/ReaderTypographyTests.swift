import Foundation
import Testing
import WebKit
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

    @Test func platformImageWidthAndClampedOverrides() {
        #if os(macOS)
        #expect(ArticleHTML.defaultImageMaxWidthPercent == 80)
        #else
        #expect(ArticleHTML.defaultImageMaxWidthPercent == 100)
        #endif
        let standard = ArticleHTML.document(body: "", fontSize: 17, dark: false)
        let minimum = ArticleHTML.document(body: "", fontSize: 17, dark: false, imageMaxWidthPercent: -10)
        let maximum = ArticleHTML.document(body: "", fontSize: 17, dark: false, imageMaxWidthPercent: 110)
        #expect(standard.contains("img { max-width: \(ArticleHTML.defaultImageMaxWidthPercent)% !important"))
        #expect(minimum.contains("img { max-width: 1% !important"))
        #expect(maximum.contains("img { max-width: 100% !important"))
    }

    @Test(arguments: [80, 100])
    @MainActor func laysOutWideImageAndCaptionWithoutStretchingSmallImages(percent: Int) async throws {
        func svg(width: Int, height: Int) -> String {
            let markup = """
            <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)">
              <rect width="100%" height="100%" fill="blue"/>
            </svg>
            """
            return "data:image/svg+xml;base64," + Data(markup.utf8).base64EncodedString()
        }
        let html = """
        <figure><img id="wide" src="\(svg(width: 1200, height: 675))"><figcaption>Caption</figcaption></figure>
        <p><img id="badge" src="\(svg(width: 48, height: 48))"></p>
        """
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 700), configuration: configuration)
        defer { web.stopLoading() }
        web.loadHTMLString(ArticleHTML.document(body: html, fontSize: 17, dark: false, imageMaxWidthPercent: percent), baseURL: nil)
        let measure = """
        (() => {
            const wide = document.querySelector('#wide');
            const badge = document.querySelector('#badge');
            if (wide?.naturalWidth !== 1200 || badge?.naturalWidth !== 48) return [];
            const body = document.body;
            const style = getComputedStyle(body);
            const column = body.clientWidth - parseFloat(style.paddingLeft) - parseFloat(style.paddingRight);
            return [column, wide.getBoundingClientRect().width,
                    document.querySelector('figcaption').getBoundingClientRect().width,
                    badge.getBoundingClientRect().width];
        })()
        """
        var dimensions: [Double] = []
        for _ in 0..<100 {
            if let result = try? await web.evaluateJavaScript(measure) as? [Double], result.count == 4 {
                dimensions = result
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(dimensions.count == 4)
        let expected = dimensions[0] * Double(percent) / 100
        #expect(abs(dimensions[1] - expected) <= 1.5)
        #expect(abs(dimensions[2] - expected) <= 1.5)
        #expect(abs(dimensions[3] - 48) < 0.1)
    }
}
