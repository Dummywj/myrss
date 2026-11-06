import Foundation
import Testing
@testable import MyRSSKit

@Suite("Reader action row")
struct ReaderActionRowTests {
    private let header = ReaderHeader(title: "D2D China: Fun With Official Statistics", meta: "Digits to Dollars · D2D Newsletter",
                                      actions: ReaderActions(canOpen: true, translationLabel: "查看原文"))

    @Test func rowSitsBetweenMetaAndBody() {
        let html = ArticleHTML.document(body: "<p>正文</p>", fontSize: 17, dark: false, header: header)
        let title = html.range(of: "art-title\">")!.lowerBound
        let meta = html.range(of: "class=\"art-meta\"")!.lowerBound
        let row = html.range(of: "<nav class=\"art-actions\"")!.lowerBound
        let body = html.range(of: "<p>正文</p>")!.lowerBound
        #expect(title < meta && meta < row && row < body)
        for label in ["标记已读", "收藏", "打开原文", "查看原文"] { #expect(html.contains(label)) }
    }

    @Test func documentIgnoresReadAndStarredState() {
        // State is pushed by script, so toggling it must keep the document byte-identical (no reload).
        var gate = DocumentLoadGate()
        let document = ArticleHTML.document(body: "<p>正文</p>", fontSize: 17, dark: false, header: header)
        let first = gate.shouldLoad(document)
        let again = gate.shouldLoad(ArticleHTML.document(body: "<p>正文</p>", fontSize: 17, dark: false, header: header))
        #expect(first)
        #expect(!again)
        #expect(ReaderActionState(isRead: true, isStarred: false).script.contains("dataset.read='1'"))
        #expect(ReaderActionState(isRead: true, isStarred: false).script.contains("dataset.starred='0'"))
    }

    @Test func parsesOnlyKnownActions() {
        #expect(ReaderAction(url: URL(string: "myrss-action://star")) == .star)
        #expect(ReaderAction(url: URL(string: "myrss-action://translate")) == .translate)
        #expect(ReaderAction(url: URL(string: "myrss-action://nope")) == nil)
        #expect(ReaderAction(url: URL(string: "https://star")) == nil)
    }

    @Test func rowIsOmittedWithoutActions() {
        let html = ArticleHTML.document(body: "", fontSize: 17, dark: false, header: ReaderHeader(title: "T", meta: "M"))
        #expect(!html.contains("<nav class=\"art-actions\""))
    }
}
