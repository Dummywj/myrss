import Foundation
import Testing
@testable import MyRSSKit

@Suite("Article detail and safe HTML")
@MainActor
struct ArticleDetailTests {
    @Test func nullableDetailFieldsDecodeAndOpeningPreservesUnread() async throws {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true)) }
            return json(200, articleDetailJSON(subscription: nil))
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        let model = ArticleDetailModel(id: "a1", articles: articles)
        await model.load()
        let detail = try #require(model.detail)
        #expect(detail.contentHtml == nil && detail.contentText == nil)
        #expect(detail.article.subscriptionId == nil && detail.article.publishedAt == nil)
        #expect(detail.article.author == nil && detail.contentSource == "none")
        #expect(model.article?.isRead == false)
        #expect(fixture.requests.map { $0.httpMethod! } == ["GET"])
    }

    @Test func notFoundIsExplicitAndDoesNotPatch() async {
        let fixture = HTTPFixture { _ in json(404, problem(404, code: "not_found", detail: "not found")) }
        defer { fixture.close() }
        let model = ArticleDetailModel(id: "missing", articles: ArticlesModel(client: fixture.client))
        await model.load()
        #expect(model.message == "文章不存在或已无权访问")
        #expect(model.detail == nil && !model.isLoading)
        #expect(fixture.requests.count == 1)
    }

    @Test func explicitReadFailureVisibleAndRetryable() async {
        let writes = RequestCounter()
        let fixture = HTTPFixture { request in
            if request.httpMethod == "PATCH" {
                if writes.next() == 1 { return json(403, problem(403, code: "forbidden", detail: "无法标记已读")) }
                return json(200, articleStateJSON(read: true))
            }
            return json(200, articleDetailJSON())
        }
        defer { fixture.close() }
        let model = ArticleDetailModel(id: "a1", articles: ArticlesModel(client: fixture.client))
        await model.load()
        #expect(model.detail != nil && model.article?.isRead == false)
        #expect(model.stateMessage == nil && fixture.requests.count == 1)
        #expect(await model.articles.setRead(id: "a1", isRead: true) == false)
        #expect(model.stateMessage?.contains("无法标记已读") == true)
        #expect(await model.articles.retryState(id: "a1"))
        #expect(model.stateMessage == nil && model.article?.isRead == true)
    }

    @Test func articleReadStartedBeforeWriteCannotOverwriteConfirmedState() async {
        let gate = ArticleRequestGate()
        let reads = RequestCounter()
        let fixture = ArticleHTTPFixture { request in
            if request.httpMethod == "PATCH" { return json(200, articleStateJSON(read: true, starred: true)) }
            if reads.next() > 1 { await gate.wait() }
            return json(200, articlePage([articleJSON()]))
        }
        defer { fixture.close() }
        let articles = ArticlesModel(client: fixture.client)
        await articles.reload()
        let refresh = Task { await articles.reload() }
        await waitForArticleRequest { fixture.requests.count == 2 }
        #expect(await articles.setStarred(id: "a1", isStarred: true))
        await gate.release(); await refresh.value
        #expect(articles.articles[0].isRead && articles.articles[0].isStarred)
    }

    @Test func unauthorizedRoutesToConnectionModel() async {
        let fixture = HTTPFixture { request in
            if request.url!.path.hasPrefix("/health/") { return json(200, #"{"status":"ok"}"#) }
            if request.url!.path == "/api/v1/me" { return json(200, #"{"id":"test-user"}"#) }
            return json(401, problem(401, code: "unauthorized", detail: "invalid"))
        }
        defer { fixture.close() }
        let suite = "ArticleDetailTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let connection = ConnectionModel(tokenStore: InMemoryTokenStore(), defaults: defaults, makeSession: { fixture.session })
        _ = await connection.save(serverURL: "https://rss.test", token: "test-token")
        #expect(connection.state == .connected(ConnectionReport(live: true, ready: true, userId: "test-user")))
        let articles = ArticlesModel(client: fixture.client, message: { connection.message(for: $0) })
        await articles.reload()
        #expect(connection.state == .unauthorized)
        #expect(articles.message?.contains("令牌") == true)
    }

    @Test func htmlHasRestrictivePolicyAndAdaptiveStyle() {
        let body = "<p>正文</p><img src=\"https://images.test/a.png\">"
        let html = ArticleHTML.document(body: body, fontSize: 23, dark: true)
        #expect(html.contains("default-src 'none'; img-src myrss-image: data:; style-src 'unsafe-inline'"))
        #expect(html.range(of: "Content-Security-Policy")!.lowerBound < html.range(of: body)!.lowerBound)
        #expect(html.contains("font-size: 23.0px") && html.contains("color-scheme: dark"))
        #expect(html.contains("max-width: 100%") && html.contains("max-width: 736px"))
        #expect(!html.contains("<base") && !html.contains("<script"))
        #expect(ArticleHTML.document(body: "", fontSize: .infinity, dark: false).contains("font-size: 17.0px"))
    }

    @Test func onlyInitialBlankMainFrameIsAllowed() {
        let blank = URL(string: "about:blank")!
        #expect(ArticleHTML.navigation(url: blank, userActivated: false, initialDocument: true, mainFrame: true) == .allowInitialDocument)
        #expect(ArticleHTML.navigation(url: blank, userActivated: false, initialDocument: false, mainFrame: true) == .cancel)
        #expect(ArticleHTML.navigation(url: blank, userActivated: false, initialDocument: true, mainFrame: false) == .cancel)
        #expect(ArticleHTML.navigation(url: URL(string: "https://article.test"), userActivated: false, initialDocument: true, mainFrame: true) == .cancel)
    }

    @Test(arguments: ["https://example.test/page", "http://example.test/page"])
    func clickedWebLinksOpenInSystemBrowser(raw: String) {
        let url = URL(string: raw)!
        #expect(ArticleHTML.navigation(url: url, userActivated: true, initialDocument: false, mainFrame: false) == .openInBrowser)
        #expect(ArticleHTML.browserURL(raw) == url)
    }

    @Test(arguments: ["javascript:alert(1)", "data:text/html,body", "file:///tmp/file", "mailto:person@example.test", "about:blank"])
    func otherSchemesAlwaysCancelled(raw: String) {
        #expect(ArticleHTML.navigation(url: URL(string: raw), userActivated: true, initialDocument: true, mainFrame: true) == .cancel)
        #expect(ArticleHTML.browserURL(raw) == nil)
    }
}
