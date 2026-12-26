import Foundation
import Testing
@testable import MyRSSKit

func articleJSON(id: String = "a1", read: Bool = false, starred: Bool = false, subscription: String? = "sub-1", published: String? = nil) -> String {
    let value: [String: Any] = [
        "id": id, "feed_id": "feed-1", "subscription_id": subscription as Any? ?? NSNull(),
        "title": "测试文章", "url": "https://article.test/post", "author": NSNull(), "published_at": published as Any? ?? NSNull(),
        "first_seen_at": "2026-11-02T08:00:00Z", "summary": "摘要", "is_read": read, "is_starred": starred,
    ]
    return String(data: try! JSONSerialization.data(withJSONObject: value), encoding: .utf8)!
}

func articlePage(_ items: [String], cursor: String? = nil) -> String {
    "{\"items\":[\(items.joined(separator: ","))],\"next_cursor\":\(cursor.map { "\"\($0)\"" } ?? "null")}"
}

func articleDetailJSON(id: String = "a1", read: Bool = false, subscription: String? = "sub-1") -> String {
    String(articleJSON(id: id, read: read, subscription: subscription).dropLast())
        + #", "content_html": null, "content_text": null, "content_source": "none"}"#
}

func articleStateJSON(read: Bool, starred: Bool = false) -> String {
    #"{"article_id":"a1","is_read":\#(read),"is_starred":\#(starred),"updated_at":"2026-11-02T08:01:00Z"}"#
}

actor ArticleRequestGate {
    private var opened = false
    private var continuations: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuations.append($0) }
    }
    func release() {
        opened = true
        continuations.forEach { $0.resume() }
        continuations = []
    }
}

/// Async URLProtocol lets tests hold a response while exercising UI/model actions.
final class ArticleStubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) async throws -> (Int, [String: String], Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var recorded: [String: [URLRequest]] = [:]
    private let lifecycle = NSLock()
    private var stopped = false

    static func session(_ handler: @escaping Handler) -> (URLSession, String) {
        let id = UUID().uuidString
        lock.withLock { handlers[id] = handler; recorded[id] = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ArticleStubURLProtocol.self]
        config.httpAdditionalHeaders = ["X-Article-Test": id]
        return (URLSession(configuration: config), id)
    }
    static func requests(_ id: String) -> [URLRequest] { lock.withLock { recorded[id] ?? [] } }
    static func remove(_ id: String) { lock.withLock { handlers[id] = nil; recorded[id] = nil } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: "X-Article-Test"),
              let handler = Self.lock.withLock({ Self.handlers[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }
        var captured = request
        if captured.httpBody == nil, let stream = request.httpBodyStream { captured.httpBody = Data(reading: stream) }
        Self.lock.withLock { Self.recorded[id, default: []].append(captured) }
        let input = captured
        Task {
            do {
                let (status, headers, body) = try await handler(input)
                lifecycle.withLock {
                    guard !stopped else { return }
                    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: input.url!, statusCode: status,
                        httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: body)
                    client?.urlProtocolDidFinishLoading(self)
                }
            } catch {
                lifecycle.withLock { if !stopped { client?.urlProtocol(self, didFailWithError: error) } }
            }
        }
    }
    override func stopLoading() { lifecycle.withLock { stopped = true } }
}

struct ArticleHTTPFixture {
    let session: URLSession
    let id: String
    let client: APIClient
    init(handler: @escaping ArticleStubURLProtocol.Handler) {
        (session, id) = ArticleStubURLProtocol.session(handler)
        client = APIClient(endpoint: testEndpoint, token: "test-token", session: session, maxNetworkRetries: 0)
    }
    var requests: [URLRequest] { ArticleStubURLProtocol.requests(id) }
    func close() { session.invalidateAndCancel(); ArticleStubURLProtocol.remove(id) }
}

@MainActor
func waitForArticleRequest(timeout: Duration = .seconds(1), _ predicate: () -> Bool) async {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if predicate() { return }
        try? await Task.sleep(for: .milliseconds(1))
    }
    Issue.record("等待测试请求超时")
}

#if os(macOS)
@testable import MyRSSMacUI
#elseif os(iOS)
@testable import MyRSSiOSUI
#endif

extension ReaderWebHost {
    /// Tests share one host; point it at a throwaway store so they never write the user's reading positions.
    @MainActor static func isolatedForTests() -> ReaderWebHost {
        let host = ReaderWebHost.shared
        host.positions = ReadingPositionStore(fileURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("myrss-test-positions-\(ProcessInfo.processInfo.processIdentifier).json"))
        return host
    }
}

/// Suites run in parallel but `ReaderWebHost.shared` is one web view; tests that drive it take turns.
actor SharedHostGate {
    static let shared = SharedHostGate()
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy { busy = true; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func release() {
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }
}

@MainActor func withSharedHost(_ body: () async throws -> Void) async rethrows {
    await SharedHostGate.shared.acquire()
    ReaderWebHost.shared.setHeadHeight(0)
    ReaderWebHost.shared.client = nil
    defer {
        ReaderWebHost.shared.client = nil
        Task { await SharedHostGate.shared.release() }
    }
    try await body()
}
