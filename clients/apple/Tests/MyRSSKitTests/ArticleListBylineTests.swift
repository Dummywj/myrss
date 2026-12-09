import MyRSSKit
import Testing

@Suite("Article list byline")
struct ArticleListBylineTests {
    @Test func joinsTrimmedSourceAndAuthorWithSpacedMiddleDot() {
        #expect(ArticlePresentation.listByline(sourceTitle: " \tSemiAnalysis\n", author: "\nJordan Nanos ")
            == "SemiAnalysis · Jordan Nanos")
    }

    @Test(arguments: ["SemiAnalysis", " \nSEMIANALYSIS\t"])
    func matchingNamesKeepTheSourceSpelling(author: String) {
        #expect(ArticlePresentation.listByline(sourceTitle: " SemiAnalysis ", author: author) == "SemiAnalysis")
    }

    @Test(arguments: [nil, "", " \t\n"] as [String?])
    func missingAuthorShowsOnlySource(author: String?) {
        #expect(ArticlePresentation.listByline(sourceTitle: "\nSemiAnalysis ", author: author) == "SemiAnalysis")
    }

    @Test(arguments: [nil, "", " \t\n"] as [String?])
    func missingSourceShowsOnlyAuthor(sourceTitle: String?) {
        #expect(ArticlePresentation.listByline(sourceTitle: sourceTitle, author: "\nJordan Nanos ") == "Jordan Nanos")
    }

    @Test(arguments: [nil, "", " \t\n"] as [String?], [nil, "", " \t\n"] as [String?])
    func missingSourceAndAuthorReturnNil(sourceTitle: String?, author: String?) {
        #expect(ArticlePresentation.listByline(sourceTitle: sourceTitle, author: author) == nil)
    }

    @Test func readerMetaLineUsesSourceBeforeAuthorAndAppendsPublicationDate() {
        #expect(ArticlePresentation.readerMetaLine(sourceTitle: "SemiAnalysis", author: "Jordan Nanos", publishedAtText: "Dec 9")
            == "SemiAnalysis · Jordan Nanos · Dec 9")
        #expect(ArticlePresentation.readerMetaLine(sourceTitle: "SemiAnalysis", author: "Jordan Nanos")
            == "SemiAnalysis · Jordan Nanos")
    }

    @Test func readerMetaLineDeduplicatesNamesIgnoringCase() {
        #expect(ArticlePresentation.readerMetaLine(sourceTitle: "SemiAnalysis", author: "SEMIANALYSIS", publishedAtText: "Dec 9")
            == "SemiAnalysis · Dec 9")
    }

    @Test func readerMetaLineKeepsEitherAvailableName() {
        #expect(ArticlePresentation.readerMetaLine(sourceTitle: "SemiAnalysis", author: nil) == "SemiAnalysis")
        #expect(ArticlePresentation.readerMetaLine(sourceTitle: nil, author: "Jordan Nanos") == "Jordan Nanos")
    }

    @Test func readerMetaLineShowsDateWhenNamesAreMissingAndEmptyWhenEverythingIsMissing() {
        #expect(ArticlePresentation.readerMetaLine(sourceTitle: nil, author: nil, publishedAtText: "Dec 9") == "Dec 9")
        #expect(ArticlePresentation.readerMetaLine(sourceTitle: nil, author: nil, publishedAtText: nil).isEmpty)
        #expect(ArticlePresentation.readerMetaLine(sourceTitle: "", author: " ", publishedAtText: " ").isEmpty)
    }
}
