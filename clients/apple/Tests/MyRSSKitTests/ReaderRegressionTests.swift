import Foundation
import Testing
@testable import MyRSSKit

func ee35Detail() throws -> ArticleDetail {
    let url = Bundle.module.url(forResource: "ee35-detail", withExtension: "json", subdirectory: "Fixtures")!
    return try JSONCoding.decoder().decode(ArticleDetail.self, from: Data(contentsOf: url))
}

@Suite("Live reader regression")
@MainActor
struct ReaderRegressionTests {
    @Test func legacyDetailPreservesOriginalAndImagesWithoutInterleaving() throws {
        let detail = try ee35Detail()
        #expect(detail.translation?.status == .done)
        #expect(detail.translation?.blocks.count == 129)
        let source = try #require(ArticlePresentation.readerHTML(detail: detail))
        let body = ArticleHTML.readerBody(html: source)
        #expect(!body.contains("class=\"tr\""))
        #expect(body.contains("Wow, things have changed."))
        #expect(body.contains("HN</a> · 5 points"))
        #expect(!body.contains("Points: 5"))
        let proxied = ArticleHTML.proxyImages(in: body, baseURL: ArticleHTML.browserURL(detail.article.url))
        #expect(proxied.components(separatedBy: "src=\"myrss-image:").count - 1 == 18)
        #expect(!proxied.contains("src=\"https://"))
        #expect(ArticlePresentation.readerHTML(detail: detail, showTranslation: true) == source)
    }

    @Test func legacyFooterIsSmallLinkedMetadataAndUnrelatedProseSurvives() {
        let source = "<p>My story mentions Points: 5</p><p>Article URL: <a href=\"https://example.test/a\">article</a></p><p>Comments URL: <a href=\"https://news.ycombinator.com/item?id=123\">comments</a></p><p>Points: 5</p><p># Comments: 2</p>"
        let body = ArticleHTML.readerBody(html: source)
        #expect(body.hasPrefix("<p>My story mentions Points: 5</p>"))
        #expect(body.contains("<footer class=\"hn-meta\""))
        #expect(!body.contains("Article URL:"))
        #expect(ArticleHTML.readerBody(html: "<p>Points: 5</p>") == "<p>Points: 5</p>")
    }

    @Test func refreshInvalidatesDetailEvenWithoutListContentRevision() async throws {
        let counter = RequestCounter()
        let live = String(data: try Data(contentsOf: Bundle.module.url(forResource: "ee35-detail", withExtension: "json", subdirectory: "Fixtures")!), encoding: .utf8)!.replacingOccurrences(of: "ee351749cd1c4fd6a24ee04f0930d26d", with: "a1")
        let fixture = HTTPFixture { request in
            if request.url!.path == "/api/v1/articles/a1" {
                return json(200, counter.next() == 1 ? articleDetailJSON() : live)
            }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        let reader = ArticleDetailModel(id: "a1", articles: articles)
        await reader.load()
        await reader.load()
        #expect(fixture.requests.count == 1)
        let revision = articles.detailRevision
        await articles.reload()
        #expect(articles.detailRevision != revision)
        #expect(reader.detail == nil)
        await reader.load()
        #expect(fixture.requests.count == 3)
        #expect(reader.detail?.translation?.blocks.count == 129)
    }

    @Test func oldDetailRequestCannotRepopulateAfterRefresh() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if request.url!.path == "/api/v1/articles/a1" {
                await gate.wait()
                return json(200, articleDetailJSON())
            }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        let reader = ArticleDetailModel(id: "a1", articles: articles)
        let load = Task { await reader.load() }
        await waitForArticleRequest { fixture.requests.count == 1 }
        await articles.reload()
        await gate.release()
        await load.value
        #expect(reader.detail == nil)
    }

    @Test func refreshingDetailsDoesNotInvalidatePendingStateWrites() async {
        let gate = ArticleRequestGate()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" {
                await gate.wait()
                return json(200, articleStateJSON(read: false, starred: true))
            }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        await articles.reload()
        let write = Task { await articles.setStarred(id: "a1", isStarred: true) }
        await waitForArticleRequest { fixture.requests.count == 2 }
        await articles.reload()
        await gate.release()
        #expect(await write.value)
        #expect(articles.knownArticles["a1"]?.isStarred == true)
    }
}
