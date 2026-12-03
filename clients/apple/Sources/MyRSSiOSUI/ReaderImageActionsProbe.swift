#if canImport(UIKit)
#if DEBUG
import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import UIKit

/// Exercises the production article and full-screen viewer with an in-process API fixture.
public struct ReaderImageActionsProbe: View {
    @State private var connection: ConnectionModel
    @State private var articles: ArticlesModel?
    @State private var library: LibraryModel?

    public init() {
        let defaults = UserDefaults(suiteName: "myrss-image-actions-probe")!
        defaults.set("https://reader-image-fixture.invalid", forKey: "myrss.serverURL")
        _connection = State(initialValue: ConnectionModel(tokenStore: InMemoryTokenStore(token: "fixture"), defaults: defaults) {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [ReaderImageFixtureProtocol.self]
            return URLSession(configuration: configuration)
        })
    }

    public var body: some View {
        NavigationStack {
            if let articles, let library {
                ArticleReaderView(id: "image-actions-fixture", articles: articles, library: library)
            }
        }
        .environment(connection)
        .task {
            await connection.load()
            guard let client = connection.client else { return }
            ReaderWebHost.shared.positions = nil
            library = LibraryModel(client: client)
            articles = ArticlesModel(client: client)
        }
    }
}

private final class ReaderImageFixtureProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let payload: Data
        let mime: String
        let status: Int
        switch url.path {
        case "/api/v1/articles/image-actions-fixture":
            let html = """
            <p>Image actions fixture</p>
            <img src='/api/v1/images/unlinked.png' width='480' height='240' alt='Fixture unlinked image'>
            <a href='https://example.com/linked-image'><img src='/api/v1/images/linked.png' width='480' height='240' alt='Fixture linked image'></a>
            <p><a href='https://example.com/source'>Fixture ordinary link</a></p>
            """
            payload = (try? JSONSerialization.data(withJSONObject: [
                "id": "image-actions-fixture", "feed_id": "fixture", "title": "Image actions fixture",
                "url": "https://reader-image-fixture.invalid/article", "first_seen_at": "2026-01-01T00:00:00Z",
                "summary": "", "is_read": true, "is_starred": false, "content_extent": "full",
                "content_html": html, "content_source": "web"
            ])) ?? Data()
            mime = "application/json"
            status = 200
        case "/api/v1/images/unlinked.png", "/api/v1/images/linked.png":
            payload = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 240)).pngData { context in
                context.cgContext.setFillColor(CGColor(red: 0.15, green: 0.40, blue: 0.75, alpha: 1))
                context.cgContext.fill(CGRect(x: 0, y: 0, width: 480, height: 240))
            }
            mime = "image/png"
            status = 200
        case "/api/v1/me":
            payload = Data(#"{"id":"fixture"}"#.utf8)
            mime = "application/json"
            status = 200
        case "/health/live", "/health/ready":
            payload = Data(#"{"status":"ok"}"#.utf8)
            mime = "application/json"
            status = 200
        default:
            payload = Data()
            mime = "application/json"
            status = 404
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": mime])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
#endif
