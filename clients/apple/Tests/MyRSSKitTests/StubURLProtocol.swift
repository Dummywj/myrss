import Foundation
@testable import MyRSSKit

/// Test-only HTTP stub. Each test session gets its own handler, so tests can run in parallel.
final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var recorded: [String: [URLRequest]] = [:]
    static let header = "X-Stub-Session"

    /// A session whose requests are served by `handler`. Returns the session and its id.
    static func session(_ handler: @escaping Handler) -> (URLSession, String) {
        let id = UUID().uuidString
        lock.withLock { handlers[id] = handler; recorded[id] = [] }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        config.httpAdditionalHeaders = [header: id]
        return (URLSession(configuration: config), id)
    }

    static func requests(_ id: String) -> [URLRequest] { lock.withLock { recorded[id] ?? [] } }

    static func remove(_ id: String) {
        lock.withLock {
            handlers[id] = nil
            recorded[id] = nil
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let id = request.value(forHTTPHeaderField: Self.header),
              let handler = Self.lock.withLock({ Self.handlers[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        var captured = request
        if captured.httpBody == nil, let stream = request.httpBodyStream {
            captured.httpBody = Data(reading: stream)
        }
        Self.lock.withLock { Self.recorded[id, default: []].append(captured) }
        do {
            let (status, headers, body) = try handler(captured)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

extension Data {
    init(reading stream: InputStream) {
        self.init()
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            append(buffer, count: n)
        }
    }
}

func json(_ status: Int, _ body: String, headers: [String: String] = [:]) -> (Int, [String: String], Data) {
    var h = ["Content-Type": status >= 400 ? "application/problem+json" : "application/json"]
    h.merge(headers) { $1 }
    return (status, h, Data(body.utf8))
}

func problem(_ status: Int, code: String, detail: String) -> String {
    #"{"type":"about:blank","title":"Error","status":\#(status),"detail":"\#(detail)","instance":"/x","code":"\#(code)","request_id":"req_1"}"#
}

let testEndpoint = try! ServerEndpoint(parsing: "https://rss.test")

struct HTTPFixture {
    let session: URLSession
    let id: String
    let client: APIClient

    init(retryBaseDelay: Duration = .zero, requests: RequestControl = RequestControl(), handler: @escaping StubURLProtocol.Handler) {
        (session, id) = StubURLProtocol.session(handler)
        client = APIClient(endpoint: testEndpoint, token: "test-token", session: session,
                           maxNetworkRetries: 1, retryBaseDelay: retryBaseDelay, requests: requests)
    }

    var requests: [URLRequest] { StubURLProtocol.requests(id) }

    func close() {
        session.invalidateAndCancel()
        StubURLProtocol.remove(id)
    }
}

final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int { lock.withLock { count += 1; return count } }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_000)
    func now() -> Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date.addTimeInterval(seconds) } }
}
