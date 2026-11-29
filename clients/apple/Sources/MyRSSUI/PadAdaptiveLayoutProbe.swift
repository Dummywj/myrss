#if DEBUG && os(iOS)
import MyRSSKit
import SwiftUI

/// Exercises MainView with a local URLProtocol and a test-only credential store.
public struct PadAdaptiveLayoutProbe: View {
    @State private var connection: ConnectionModel
    @State private var preferences: ClientPreferences
    @State private var readyClient: APIClient?
    @State private var setupError: String?

    public init() {
        let defaults = UserDefaults(suiteName: "myrss.pad-layout-probe")!
        _connection = State(initialValue: ConnectionModel(tokenStore: InMemoryTokenStore(), defaults: defaults) {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [PadFixtureProtocol.self]
            return URLSession(configuration: config)
        })
        _preferences = State(initialValue: ClientPreferences(defaults: defaults))
    }

    public var body: some View {
        Group {
            if let readyClient {
                MainView(client: readyClient, connection: connection, showSettings: .constant(false), preferences: preferences)
            } else if let setupError {
                Text(setupError)
            } else {
                ProgressView()
            }
        }
        .environment(connection)
        .task {
            guard connection.client == nil else { return }
            preferences.unreadOnly = false
            preferences.lastScope = .subscription("pad-fixture-feed-1")
            ReaderWebHost.shared.positions = ReadingPositionStore(
                fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("pad-layout-\(UUID()).json"))
            guard await connection.save(serverURL: "https://pad-layout-fixture.invalid", token: "pad-layout-probe"),
                  let client = connection.client else {
                setupError = "Fixture connection setup failed"
                return
            }
            do {
                let subscriptions = try await client.allSubscriptions()
                await client.offlineStore?.saveLibrarySnapshot(LibrarySnapshot(groups: [], subscriptions: subscriptions))
                readyClient = client
            } catch {
                setupError = "Fixture subscriptions failed: \(error.localizedDescription)"
            }
        }
    }
}

private final class PadFixtureProtocol: URLProtocol, @unchecked Sendable {
    private static let stamp = "2026-11-02T08:00:00Z"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let (status, payload) = Self.response(for: url, method: request.httpMethod)
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func response(for url: URL, method: String?) -> (Int, [String: Any]) {
        let firstFeed = "pad-fixture-feed-1"
        let articles = (1...2).map { index in
            ["id": "pad-fixture-article-\(index)", "feed_id": firstFeed, "subscription_id": firstFeed,
             "title": "Fixture Article \(index)", "url": "https://pad-layout-fixture.invalid/document/\(index)",
             "first_seen_at": stamp, "summary": "", "is_read": true, "is_starred": false] as [String: Any]
        }
        guard method == "GET" else { return (404, [:]) }
        switch url.path {
        case "/health/live", "/health/ready": return (200, ["status": "ok"])
        case "/api/v1/me": return (200, ["id": "pad-layout-fixture"])
        case "/api/v1/groups": return (200, ["items": []])
        case "/api/v1/subscriptions":
            return (200, ["items": (1...2).map { index in
                let id = "pad-fixture-feed-\(index)"
                return ["id": id, "feed_id": id, "feed_url": "https://pad-layout-fixture.invalid/feed/\(index)",
                        "display_title": "Fixture Feed \(index)", "paused": false, "unread_count": 0,
                        "refresh_status": "ok", "next_refresh_at": stamp] as [String: Any]
            }])
        case "/api/v1/articles":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let empty = query.contains { item in
                (item.name == "subscription_id" && item.value != firstFeed) ||
                (item.name == "is_read" && item.value == "false")
            }
            return (200, ["items": empty ? [] : articles])
        default:
            for (index, article) in articles.enumerated() where url.path == "/api/v1/articles/pad-fixture-article-\(index + 1)" {
                var detail = article
                detail["content_source"] = "full"
                detail["content_html"] = (1...85).map { "<p>Article \(index + 1) body paragraph \($0).</p>" }.joined()
                return (200, detail)
            }
            return (404, [:])
        }
    }
}
#endif
