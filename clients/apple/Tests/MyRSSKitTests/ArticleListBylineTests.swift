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
}
