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
        #expect(html.contains("--fs: 23.0px") && html.contains("color-scheme: dark"))
        #expect(html.contains("max-width: 100%") && html.contains("max-width: calc(38em"))
        #expect(!html.contains("<base") && !html.contains("<script"))
        #expect(ArticleHTML.document(body: "", fontSize: .infinity, dark: false).contains("--fs: 17.0px"))
    }

    @Test func onlyInitialBlankMainFrameIsAllowed() {
        let blank = URL(string: "about:blank")!
        #expect(ArticleHTML.navigation(url: blank, userActivated: false, initialDocument: true, mainFrame: true) == .allowInitialDocument)
        #expect(ArticleHTML.navigation(url: blank, userActivated: false, initialDocument: false, mainFrame: true) == .cancel)
        #expect(ArticleHTML.navigation(url: blank, userActivated: false, initialDocument: true, mainFrame: false) == .cancel)
        #expect(ArticleHTML.navigation(url: URL(string: "https://article.test"), userActivated: false, initialDocument: true, mainFrame: true) == .cancel)
    }

    @Test func videoEmbedsCoverBilibiliAndYouTubeOnly() {
        let bilibili = ArticleHTML.videoEmbed(for: "https://www.bilibili.com/video/BV1xx411c7mD?p=2&spm=x")
        #expect(bilibili?.url.host == "player.bilibili.com")
        #expect(bilibili?.url.query?.contains("bvid=BV1xx411c7mD") == true)
        #expect(bilibili?.url.query?.contains("p=2") == true)
        #expect(bilibili?.url.query?.contains("autoplay=false") == true)
        #expect(ArticleHTML.videoEmbed(for: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")?.url.absoluteString.hasPrefix("https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ") == true)
        #expect(ArticleHTML.videoEmbed(for: "https://youtu.be/dQw4w9WgXcQ")?.url.path == "/embed/dQw4w9WgXcQ")
        #expect(ArticleHTML.videoEmbed(for: "https://bilibili.com.evil.test/video/BV1xx411c7mD") == nil)
        #expect(ArticleHTML.videoEmbed(for: "https://www.bilibili.com/read/cv123") == nil)
        #expect(ArticleHTML.videoEmbed(for: "https://www.youtube.com/watch?v=a%22%3E") == nil)
        #expect(ArticleHTML.videoEmbed(for: "https://news.test/post") == nil)
    }

    @Test func mobileBilibiliEmbedUsesCoverFirstAndKeepsBrowserLinks() throws {
        let source = "https://www.bilibili.com/video/BV1vKSNz7EG8/?p=2"
        let embed = try #require(ArticleHTML.videoEmbed(for: source, bilibiliMobilePlayer: true))
        #expect(embed.url.absoluteString == "https://www.bilibili.com/blackboard/html5mobileplayer.html?bvid=BV1vKSNz7EG8&posterFirst=1&p=2")
        #expect(embed.sourceURL.absoluteString == source)
        let html = ArticleHTML.document(body: "", fontSize: 17, dark: false, embed: embed)
        #expect(html.contains("frame-src https://www.bilibili.com/blackboard/html5mobileplayer.html"))
        #expect(html.contains("<iframe src=\"https://www.bilibili.com/blackboard/html5mobileplayer.html?"))
        #expect(html.contains("href=\"\(source)\""))
        #expect(ArticleHTML.navigation(url: embed.url, userActivated: false, initialDocument: false,
                                       mainFrame: false, embedding: true, embed: embed) == .allowEmbed)
        #expect(ArticleHTML.navigation(url: embed.sourceURL, userActivated: true, initialDocument: false,
                                       mainFrame: true, embedding: true, embed: embed) == .openVideoExternally(embed.sourceURL))
        let deepLink = try #require(URL(string: "bilibili://video/BV1vKSNz7EG8?p=2"))
        #expect(ArticleHTML.videoPopupURL(deepLink, userActivated: false, playerFrameURL: embed.url, embed: embed)
            == embed.sourceURL)
        #expect(ArticleHTML.videoPopupURL(deepLink, userActivated: false, playerFrameURL: embed.sourceURL, embed: embed)
            == nil)
        let playerLink = try #require(URL(string: "https://www.bilibili.com/blackboard/html5mobileplayer.html?bvid=BV1vKSNz7EG8&p=2"))
        #expect(ArticleHTML.videoPopupURL(playerLink, userActivated: false, playerFrameURL: embed.url, embed: embed)
            == embed.sourceURL)
        let youtube = "https://youtu.be/abc"
        #expect(ArticleHTML.videoEmbed(for: youtube, bilibiliMobilePlayer: true) == ArticleHTML.videoEmbed(for: youtube))
    }

    @Test func embedDocumentFramesOnlyThePlayerOrigin() throws {
        let embed = try #require(ArticleHTML.videoEmbed(for: "https://www.bilibili.com/video/BV1xx411c7mD/?p=2&t=393"))
        let html = ArticleHTML.document(body: "<p>x</p>", fontSize: 17, dark: false, embed: embed)
        #expect(html.contains("frame-src https://player.bilibili.com"))
        #expect(html.contains("<iframe src=\"https://player.bilibili.com/player.html?"))
        #expect(html.contains("href=\"https://www.bilibili.com/video/BV1xx411c7mD/?p=2&amp;t=393\""))
        let plain = ArticleHTML.document(body: "<p>x</p>", fontSize: 17, dark: false)
        #expect(!plain.contains("frame-src"))
        #expect(!plain.contains("<iframe"))
    }

    @Test func embeddedFramesLoadOnlyPlayerHostsAndOnlyWhileEmbedding() {
        func decide(_ raw: String, embedding: Bool, userActivated: Bool = false, mainFrame: Bool = false) -> ArticleNavigationDecision {
            ArticleHTML.navigation(url: URL(string: raw), userActivated: userActivated, initialDocument: false, mainFrame: mainFrame, embedding: embedding)
        }
        #expect(decide("https://player.bilibili.com/player.html?bvid=BV1", embedding: true) == .allowEmbed)
        #expect(decide("https://www.youtube-nocookie.com/embed/x", embedding: true) == .allowEmbed)
        #expect(decide("about:blank", embedding: true) == .allowEmbed)
        #expect(decide("https://player.bilibili.com/player.html", embedding: false) == .cancel)
        #expect(decide("https://tracker.test/x", embedding: true) == .cancel)
        #expect(decide("http://player.bilibili.com/x", embedding: true) == .cancel)
        #expect(decide("https://player.bilibili.com/x", embedding: true, mainFrame: true) == .cancel)
        #expect(decide("https://player.bilibili.com/x", embedding: true, userActivated: true) == .openVideoExternally(URL(string: "https://player.bilibili.com/x")!))
    }

    @Test(arguments: ["https://example.test/page", "http://example.test/page"])
    func clickedWebLinksOpenInSystemBrowser(raw: String) {
        let url = URL(string: raw)!
        #expect(ArticleHTML.navigation(url: url, userActivated: true, initialDocument: false, mainFrame: false) == .openInBrowser)
        #expect(ArticleHTML.browserURL(raw) == url)
    }

    @Test(arguments: [
        "https://bilibili.com/video/BV123/",
        "https://www.bilibili.com/video/BV123/?t=393",
        "https://m.bilibili.com/video/BV123/?p=2&t=120",
        "https://b23.tv/abc?t=393",
        "https://youtube.com/watch?v=abc&t=84s",
        "https://www.youtube.com/watch?v=abc",
        "https://m.youtube.com/watch?v=abc",
        "http://youtu.be/abc?t=84s&ref=a%2Bb",
        "https://WWW.BILIBILI.COM/video/BV123/?t=393#player",
    ])
    func clickedVideoLinksKeepTheirFullURL(raw: String) throws {
        let url = try #require(URL(string: raw))
        for mainFrame in [true, false] {
            let decision = ArticleHTML.navigation(url: url, userActivated: true, initialDocument: false,
                                                  mainFrame: mainFrame, embedding: true)
            guard case .openVideoExternally(let destination) = decision else {
                Issue.record("Expected system opening for \(raw), got \(decision)")
                continue
            }
            #expect(destination.absoluteString == raw)
        }
    }

    @Test(arguments: [
        "https://notbilibili.com/video/BV123/",
        "https://evil-bilibili.com/video/BV123/",
        "https://evil-youtube.com/watch?v=abc",
        "https://youtube.com.example.test/watch?v=abc",
        "https://b23.tv.example.test/abc",
        "https://preview.bilibili.com/cover.JPG?size=large",
        "https://i.ytimg.com/vi/abc/default.jpg",
    ])
    func otherWebLinksUseTheirExistingHandler(raw: String) {
        #expect(ArticleHTML.navigation(url: URL(string: raw), userActivated: true,
                                       initialDocument: false, mainFrame: true) == .openInBrowser)
    }

    @Test(arguments: ["#anchor", "about:blank#anchor", "ftp://bilibili.com/video/BV123/"])
    func anchorAndUnsupportedSchemeDoNotOpenExternally(raw: String) {
        #expect(ArticleHTML.navigation(url: URL(string: raw), userActivated: true,
                                       initialDocument: false, mainFrame: true) == .cancel)
    }

    @Test(arguments: [
        ("https://www.bilibili.com/video/BV123/?p=2&t=120", "https://www.bilibili.com/video/BV123/?p=2&t=120"),
        ("//www.bilibili.com/video/BV456/?t=393", "https://www.bilibili.com/video/BV456/?t=393"),
        ("bilibili://video/BV456?p=2&t=40", "https://www.bilibili.com/video/BV456/?p=2&t=40"),
        ("bilibili://video/123?t=40", "https://www.bilibili.com/video/av123/?t=40"),
        ("bilibili://home", "https://www.bilibili.com/video/BV123/?t=393&from=reader"),
        ("https://player.bilibili.com/player.html?bvid=BV456&t=120", "https://www.bilibili.com/video/BV456/?t=120"),
    ])
    func playerLinksAndScriptPopupsUseWebDestinations(raw: String, expected: String) throws {
        let embed = try #require(ArticleHTML.videoEmbed(for: "https://www.bilibili.com/video/BV123/?t=393&from=reader"))
        let url = try #require(URL(string: raw))
        let destination = try #require(URL(string: expected))
        #expect(ArticleHTML.navigation(url: url, userActivated: true, initialDocument: false,
                                       mainFrame: false, embedding: true, playerFrameURL: embed.url,
                                       embed: embed) == .openVideoExternally(destination))
        #expect(ArticleHTML.navigation(url: url, userActivated: false, initialDocument: false,
                                       mainFrame: false, embedding: true, newWindow: true,
                                       playerFrameURL: embed.url, embed: embed) == .allowVideoPopup)
        #expect(ArticleHTML.videoPopupURL(url, userActivated: false, playerFrameURL: embed.url,
                                         embed: embed)?.absoluteString == expected)
    }

    @Test func youtubePlayerPopupsKeepTheirWatchParameters() throws {
        let embed = try #require(ArticleHTML.videoEmbed(for: "https://www.youtube.com/watch?v=abc&t=84s"))
        let url = try #require(URL(string: "https://www.youtube-nocookie.com/embed/xyz?start=84"))
        #expect(ArticleHTML.videoPopupURL(url, userActivated: false, playerFrameURL: embed.url, embed: embed)?
            .absoluteString == "https://www.youtube.com/watch?v=xyz&start=84")
        let share = try #require(URL(string: "https://youtu.be/xyz?t=84s"))
        #expect(ArticleHTML.videoPopupURL(share, userActivated: false, playerFrameURL: embed.url, embed: embed) == share)
    }

    @Test func onlyPlayerFramesCanRequestScriptPopupsAndBilibiliDeepLinks() throws {
        let embed = try #require(ArticleHTML.videoEmbed(for: "https://www.bilibili.com/video/BV123/"))
        let wrongFrame = URL(string: "https://player.bilibili.com.example.test")
        let video = try #require(URL(string: "https://www.bilibili.com/video/BV456/"))
        let deepLink = try #require(URL(string: "bilibili://video/BV456"))
        #expect(ArticleHTML.videoPopupURL(video, userActivated: false, playerFrameURL: wrongFrame, embed: embed) == nil)
        #expect(ArticleHTML.videoPopupURL(video, userActivated: false, playerFrameURL: nil, embed: embed) == nil)
        #expect(ArticleHTML.videoPopupURL(deepLink, userActivated: true, playerFrameURL: nil, embed: embed) == nil)
        for raw in ["https://evil-bilibili.com/video/BV456/", "about:blank", "javascript:alert(1)"] {
            let url = try #require(URL(string: raw))
            #expect(ArticleHTML.videoPopupURL(url, userActivated: false, playerFrameURL: embed.url, embed: embed) == nil)
        }
    }

    @Test(arguments: ["javascript:alert(1)", "data:text/html,body", "file:///tmp/file", "mailto:person@example.test", "about:blank"])
    func otherSchemesAlwaysCancelled(raw: String) {
        #expect(ArticleHTML.navigation(url: URL(string: raw), userActivated: true, initialDocument: true, mainFrame: true) == .cancel)
        #expect(ArticleHTML.browserURL(raw) == nil)
    }
}
