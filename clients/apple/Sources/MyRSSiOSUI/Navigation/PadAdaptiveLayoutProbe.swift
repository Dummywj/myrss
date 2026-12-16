#if DEBUG
import Combine
import MyRSSSharedUI
import MyRSSKit
import os
import SwiftUI
import UIKit

/// Exercises MainView with a local URLProtocol and a test-only credential store.
public struct PadAdaptiveLayoutProbe: View {
    @State private var connection: ConnectionModel
    @State private var preferences: ClientPreferences
    @State private var readyClient: APIClient?
    @State private var setupError: String?
    @State private var lastOpenedURL = ""
    @State private var openedURLCount = 0
    @State private var lastPatchedState = ""
    @State private var searchRequests = 0
    @State private var markedTextFound = false

    private var verifiesSearch: Bool { ProcessInfo.processInfo.environment["MYRSS_ARTICLE_SEARCH_PROBE"] == "1" }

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
        .environment(\.openURL, OpenURLAction { url in
            lastOpenedURL = url.absoluteString
            openedURLCount += 1
            return .handled
        })
        .overlay(alignment: .bottomTrailing) {
            VStack {
                Text(lastOpenedURL)
                    .accessibilityIdentifier("lastOpenedURL")
                    .accessibilityValue(String(openedURLCount))
                Text(lastPatchedState).accessibilityIdentifier("lastPatchedState")
            }
            .font(.system(size: 6))
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottomLeading) {
            if verifiesSearch {
                HStack {
                    Button("Mark search text") {
                        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                            .flatMap(\.windows)
                        guard let field = windows.lazy.compactMap({ MobileSearchEditor.searchField(in: $0, prompt: MobileSearchEditor.prompt) }).first else { return }
                        field.becomeFirstResponder()
                        field.insertText("Fixture")
                        field.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0))
                        markedTextFound = field.markedTextRange != nil
                    }
                    Button("Commit search text") {
                        let windows = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                            .flatMap(\.windows)
                        guard let field = windows.lazy.compactMap({ MobileSearchEditor.searchField(in: $0, prompt: MobileSearchEditor.prompt) }).first else { return }
                        field.insertText("中文")
                    }
                    Text("\(markedTextFound ? "marked" : "unmarked") \(searchRequests)")
                        .accessibilityIdentifier("searchProbeCount")
                }
                .font(.caption2)
                .padding(5)
                .background(.regularMaterial)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: PadFixtureProtocol.didSearch).receive(on: DispatchQueue.main)) { _ in
            searchRequests += 1
        }
        .onReceive(NotificationCenter.default.publisher(for: PadFixtureProtocol.didPatchState).receive(on: DispatchQueue.main)) {
            if let state = $0.object as? String { lastPatchedState = state }
        }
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
    static let didSearch = Notification.Name("PadFixtureDidSearch")
    static let didPatchState = Notification.Name("PadFixtureDidPatchState")

    private struct State: Sendable {
        var isRead = true
        var isStarred = false
    }
    private static let states = OSAllocatedUnfairLock(initialState: [Int: State]())
    private static var includesDigest: Bool { ProcessInfo.processInfo.environment["MYRSS_PAD_LAYOUT_DIGEST"] == "1" }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let (status, payload) = Self.response(for: url, request: request)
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

    private static func response(for url: URL, request: URLRequest) -> (Int, [String: Any]) {
        let firstFeed = "pad-fixture-feed-1"
        if request.httpMethod == "PATCH" {
            return patchState(at: url, request: request)
        }
        guard request.httpMethod == "GET" else { return (404, [:]) }
        let snapshot = states.withLock { $0 }
        let articles = (1...(includesDigest ? 3 : 2)).map { index in
            let state = snapshot[index] ?? State()
            var article: [String: Any] = [
                "id": "pad-fixture-article-\(index)", "feed_id": firstFeed, "subscription_id": firstFeed,
                "title": "Fixture Article \(index) Original", "title_zh": "Fixture Article \(index) 中文标题",
                "url": "https://pad-layout-fixture.invalid/document/\(index)",
                "first_seen_at": stamp, "summary": "", "is_read": state.isRead, "is_starred": state.isStarred,
            ]
            if index == 3 {
                article["title_zh"] = article["title"]
                article["url"] = nil
                article["platform"] = "github"
                article["content_type"] = "github-digest"
            }
            return article
        }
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
        case "/api/v1/articles/search":
            NotificationCenter.default.post(name: didSearch, object: nil)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first { $0.name == "q" }?.value ?? ""
            let items = articles.map { article in
                ["article": article, "snippet": "Fixture 中文 snippet", "highlights": ["Fixture", "中文"],
                 "match_source": "body", "score": 1.5] as [String: Any]
            }
            return (200, ["query": query, "mode": "lexical", "total": items.count, "has_more": false, "items": items])
        case "/api/v1/articles":
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let empty = query.contains { item in
                item.name == "subscription_id" && item.value != firstFeed
            }
            let matchingArticles = articles.filter { article in
                query.allSatisfy { item in
                    guard ["is_read", "is_starred"].contains(item.name),
                          let value = item.value.flatMap(Bool.init) else { return true }
                    return article[item.name] as? Bool == value
                }
            }
            return (200, ["items": empty ? [] : matchingArticles])
        default:
            for (index, article) in articles.enumerated() where url.path == "/api/v1/articles/pad-fixture-article-\(index + 1)" {
                var detail = article
                detail["content_source"] = "feed"
                let number = index + 1
                func html(language: String) -> String {
                    let paragraphs = (1...85).map { "<p>Article \(number) \(language) paragraph \($0).</p>" }
                    let relatedLink = "<p><a href='https://pad-layout-fixture.invalid/related/\(number)'>Fixture body link</a></p>"
                    return paragraphs[0] + relatedLink + paragraphs.dropFirst().joined()
                }
                let translated = html(language: "body")
                detail["content_html"] = number == 3 ? translated : html(language: "English")
                detail["content_html_zh"] = translated
                return (200, detail)
            }
            return (404, [:])
        }
    }

    private static func patchState(at url: URL, request: URLRequest) -> (Int, [String: Any]) {
        guard let index = (1...(includesDigest ? 3 : 2)).first(where: {
            url.path == "/api/v1/articles/pad-fixture-article-\($0)/state"
        }) else { return (404, [:]) }
        guard let data = requestBody(request),
              let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Bool],
              payload["is_read"] != nil || payload["is_starred"] != nil else { return (400, [:]) }
        let state = states.withLock { states in
            var state = states[index] ?? State()
            if let isRead = payload["is_read"] { state.isRead = isRead }
            if let isStarred = payload["is_starred"] { state.isStarred = isStarred }
            states[index] = state
            return state
        }
        let id = "pad-fixture-article-\(index)"
        NotificationCenter.default.post(name: didPatchState, object: "\(id),\(state.isRead),\(state.isStarred)")
        return (200, ["id": id, "article_id": id, "is_read": state.isRead, "is_starred": state.isStarred, "updated_at": stamp])
    }

    private static func requestBody(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var body = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { return body }
            body.append(contentsOf: buffer.prefix(count))
        }
    }
}
#endif
