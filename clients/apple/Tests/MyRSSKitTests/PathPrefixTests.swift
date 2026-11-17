import Foundation
import Testing
@testable import MyRSSKit

@Suite struct PathPrefixTests {
    static let root = "https://120.26.210.200/myrss"

    @Test(arguments: [root, "120.26.210.200/myrss/", root + "/", root + "/api/v1", root + "/api/v1/"])
    func requestsKeepPrefix(_ input: String) async throws {
        let endpoint = try ServerEndpoint(parsing: input)
        #expect(endpoint.displayString == Self.root)
        let (session, id) = StubURLProtocol.session { request in
            #expect(request.url?.host == "120.26.210.200")
            #expect(request.url?.path.hasPrefix("/myrss/") == true)
            #expect(request.value(forHTTPHeaderField: "Authorization") == (request.url!.path.contains("/health/") ? nil : "Bearer test-token"))
            return json(200, "{}")
        }
        defer { session.invalidateAndCancel(); StubURLProtocol.remove(id) }
        let client = APIClient(endpoint: endpoint, token: "test-token", session: session)
        for path in ["/health/live", "/health/ready", "/api/v1/me", "/api/v1/articles", "/api/v1/articles/a", "/api/v1/articles/a/chat", "/api/v1/subscriptions", "/api/v1/groups", "/api/v1/jobs/j", "/api/v1/settings"] {
            let response: APIResponse = try await client.send(APIRequest(.get, path, authenticated: !path.hasPrefix("/health/")))
            #expect(response.http.url?.absoluteString == Self.root + path)
        }
        let opml = try APIRequest.importOPML(data: Data("<opml/>".utf8), filename: "feeds.opml", idempotencyKey: "prefix-test")
        let response: APIResponse = try await client.send(opml)
        #expect(response.http.url?.absoluteString == Self.root + "/api/v1/imports/opml")
        #expect(StubURLProtocol.requests(id).last?.httpBody?.isEmpty == false)
    }

    @Test func connectionChatAndImagesUsePrefix() async throws {
        let (session, id) = StubURLProtocol.session { request in
            let path = request.url!.path
            #expect(path.hasPrefix("/myrss/"))
            if path.contains("/images/") {
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
                if path.hasSuffix("/proxy") {
                    #expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "https://pic.zhimg.com/a.jpg")
                }
                return (200, ["Content-Type": "image/png"], Data([1]))
            }
            if path.hasSuffix("/me") { return json(200, #"{"id":"u"}"#) }
            if path.hasSuffix("/chat") { return json(200, #"{"messages":[]}"#) }
            return json(200, #"{"status":"ok"}"#)
        }
        defer { session.invalidateAndCancel(); StubURLProtocol.remove(id) }
        let client = APIClient(endpoint: try ServerEndpoint(parsing: Self.root), token: "test-token", session: session)
        #expect(try await client.checkConnection().ready)
        #expect(try await client.chatHistory(articleID: "a").isEmpty)
        for source in ["/api/v1/images/a.png?w=480", "/myrss/api/v1/images/a.png", Self.root + "/api/v1/images/a.png", "https://120.26.210.200/api/v1/images/a.png", "https://pic.zhimg.com/a.jpg"] {
            _ = try await client.imageData(for: source)
        }
        let html = ArticleHTML.proxyImages(in: "<img src='/myrss/api/v1/images/a.png'>", baseURL: URL(string: "https://article.test/post"), placeholderWidth: 480, finalWidth: 960)
        #expect(html.contains("myrss-image://proxy"))
        #expect(!html.contains("article.test"))
        #expect(ArticleHTML.firstImageURL(in: "<img src='/myrss/api/v1/images/a.png'>") == "/myrss/api/v1/images/a.png")
        #expect(ImageVariants.url("/myrss/api/v1/images/a.png", width: 480) == "/myrss/api/v1/images/a.png?w=480")
        #expect(StubURLProtocol.requests(id).count == 9)
    }

    @Test(arguments: [
        "https://other.test/api/v1/images/a.png", "https://other.test/myrss/api/v1/images/a.png",
        "https://120.26.210.200.evil.test/myrss/api/v1/images/a.png",
        "https://120.26.210.200/myrss-lookalike/api/v1/images/a.png",
        "https://120.26.210.200:444/myrss/api/v1/images/a.png",
        "https://120.26.210.200/myrss/api/v1/images/%2e%2e/a.png",
        "https://120.26.210.200/myrss/api/v1/images/a%2f..%2fa.png",
    ])
    func unrelatedImagesNeverReceiveCredentials(_ source: String) async throws {
        let (session, id) = StubURLProtocol.session { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (200, ["Content-Type": "image/png"], Data([1]))
        }
        defer { session.invalidateAndCancel(); StubURLProtocol.remove(id) }
        let client = APIClient(endpoint: try ServerEndpoint(parsing: Self.root), token: "test-token", session: session)
        #expect(client.serverImageURL(source) == nil)
        _ = try await client.imageData(for: source)
    }

    @Test(arguments: ["https://other.test/myrss/api/v1/me", "https://120.26.210.200/api/v1/me", "https://120.26.210.200/myrss2/api/v1/me", "http://120.26.210.200/myrss/api/v1/me", "https://120.26.210.200/myrss/../api/v1/me"])
    func redirectAndRequestCredentialBoundary(_ target: String) async throws {
        let endpoint = try ServerEndpoint(parsing: Self.root)
        let url = try #require(URL(string: target))
        #expect(!endpoint.contains(url))
        let guardDelegate = EndpointRedirectGuard(endpoint: endpoint)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        guardDelegate.urlSession(session, task: session.dataTask(with: url), willPerformHTTPRedirection: HTTPURLResponse(url: endpoint.root, statusCode: 302, httpVersion: nil, headerFields: nil)!, newRequest: URLRequest(url: url)) { redirected in
            #expect(redirected == nil)
        }
        let client = APIClient(endpoint: endpoint, token: "test-token")
        #expect(client.urlRequest(for: APIRequest(.get, "/../outside")).value(forHTTPHeaderField: "Authorization") == nil)
    }
}
