import Foundation
import Testing
@testable import MyRSSKit

@Suite("Native header separation")
struct ReaderHeaderSeparationTests {
    @Test func documentCarriesNoTitleMetaOrActions() {
        let html = ArticleHTML.document(body: "<p>正文</p>", fontSize: 17, dark: false, lead: nil)
        for marker in ["art-title", "art-meta", "art-actions", "art-head", "myrss-action", "标记已读", "打开原文", "<h1"] {
            #expect(!html.contains(marker), "unexpected \(marker)")
        }
        #expect(html.contains("<p>正文</p>"))
    }

    @Test func headingsAreNotBalancedSoNothingWrapsAtHalfWidth() {
        let html = ArticleHTML.document(body: "<h1>【电网详解】拿了几个电网提前批</h1>", fontSize: 17, dark: false)
        #expect(!html.contains("text-wrap"))
    }

    @Test func swapReplacesOnlyTheBodyAndKeepsTheTemplate() {
        let script = ArticleHTML.swapScript(bodyHTML: "<p>新\"正文\"</p>\n<p>二</p>", lead: "导语", headHeight: 132.4)
        #expect(script.contains("document.body.innerHTML="))
        #expect(script.contains("--head','132px'"))
        #expect(script.contains(#"\"正文\""#))
        #expect(script.contains("导语"))
        #expect(!script.contains("<style"))
        #expect(!script.contains("\n"))
    }

    @Test func refreshingTheSameArticleKeepsTheScrollPosition() {
        #expect(ArticleHTML.swapScript(bodyHTML: "<p>x</p>", lead: nil, headHeight: 0).contains("scrollTo(0,0)"))
        #expect(!ArticleHTML.swapScript(bodyHTML: "<p>x</p>", lead: nil, headHeight: 0, keepScroll: true).contains("scrollTo"))
    }

    @Test func swapScriptEscapesScriptBreakingText() {
        let script = ArticleHTML.swapScript(bodyHTML: "</script><p>\u{2028}x</p>", lead: nil, headHeight: 0)
        #expect(script.contains("\\u2028"))
        #expect(!script.contains("\u{2028}"))
    }

    @Test func appearanceOnlyChangesPaintProperties() {
        let script = ArticleHTML.appearanceScript(dark: true)
        #expect(script.contains("--background"))
        #expect(script.contains("colorScheme='dark'"))
        for mutation in ["innerHTML", "scrollTo", "--head", "--fs", "loadHTML"] {
            #expect(!script.contains(mutation))
        }
    }

    @Test func headHeightIsClamped() {
        #expect(ArticleHTML.headHeightScript(-5).contains("var head=0.0"))
        #expect(ArticleHTML.headHeightScript(.nan).contains("var head=0.0"))
        #expect(ArticleHTML.headHeightScript(99999).contains("var head=2000.0"))
    }
}

@Suite("Reader column layout")
struct ReaderLayoutTests {
    @Test func phoneFillsTheWidthWithTwentyPointMargins() {
        let layout = ReaderLayout(viewportWidth: 390, fontSize: 17)
        #expect(layout.leading == 20 && layout.width == 350)
    }

    @Test func wideWindowCentersAThirtyEightEmColumn() {
        let layout = ReaderLayout(viewportWidth: 1100, fontSize: 17)
        let column = 38 * 17 * 1.0588
        #expect(abs(layout.width - column) < 0.01)
        #expect(abs(layout.leading - (1100 - column) / 2) < 0.01)
    }

    @Test func degenerateInputsStayFinite() {
        let layout = ReaderLayout(viewportWidth: .nan, fontSize: .infinity)
        #expect(layout.leading >= 0 && layout.width >= 0)
    }

    @Test func desktopPaneFillsItsWidthWithBalancedInsets() {
        for (viewport, inset) in [(360.0, 20.0), (600, 27), (1000, 40), (1800, 40)] {
            let layout = ReaderLayout(viewportWidth: viewport, fontSize: 25, fillsPane: true)
            #expect(layout.leading == inset)
            #expect(layout.width == viewport - 2 * inset)
        }
    }
}

@Suite("Progressive image markup")
struct ProgressiveImageMarkupTests {
    @Test func declaredSizeSurvivesNormalizationAndReservesTheRatio() {
        let source = #"<p>x</p><img src="/api/v1/images/ab.webp" width="1200" height="800" style="width:5px">"#
        let body = ArticleHTML.readerBody(html: source)
        let proxied = ArticleHTML.proxyImages(in: body, baseURL: nil, placeholderWidth: 480, finalWidth: 960)
        #expect(proxied.contains("aspect-ratio:1200/800"))
        #expect(!proxied.contains(#" width="1200""#))
    }

    @Test func placeholderFirstThenFullVariant() {
        let proxied = ArticleHTML.proxyImages(in: #"<img src="/api/v1/images/ab.webp" data-w="1200" data-h="800">"#,
                                             placeholderWidth: 480, finalWidth: 960)
        #expect(proxied.contains("w%3D480"))
        #expect(proxied.contains("data-full=") && proxied.contains("w%3D960"))
    }

    @Test func readerImagesUseAsyncLazyLoadingAndOnlyOneSizeWhenDimensionsAreMissing() {
        let source = #"<img src=/api/v1/images/ab.webp loading=eager decoding="sync">"#
        let proxied = ArticleHTML.proxyImages(in: source, placeholderWidth: 480, finalWidth: 960)
        #expect(proxied.contains("w%3D960"))
        #expect(proxied.contains(#"loading="lazy" decoding="async""#))
        for marker in ["eager", "data-full", "w%3D480"] {
            #expect(!proxied.contains(marker))
        }
        #expect(!proxied.contains(#"decoding="sync""#))
        let export = ArticleHTML.proxyImages(in: source, finalWidth: 960, loadEagerly: true)
        #expect(!export.contains("loading="))
        #expect(!export.contains("decoding="))
    }

    @Test func noUpgradeWhenBothVariantsAreTheSame() {
        let proxied = ArticleHTML.proxyImages(in: #"<img src="https://cdn.test/a.jpg">"#, placeholderWidth: 480, finalWidth: 960)
        #expect(!proxied.contains("data-full"))
    }

    @Test func zhihuRawSizeIsUsed() {
        let body = ArticleHTML.readerBody(html: #"<img src="https://pic.test/a.jpg" data-rawwidth="600" data-rawheight="300">"#)
        #expect(ArticleHTML.proxyImages(in: body).contains("aspect-ratio:600/300"))
    }
}
