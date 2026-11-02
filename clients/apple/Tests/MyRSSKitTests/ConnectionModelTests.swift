import Foundation
import Testing
@testable import MyRSSKit

@MainActor
private final class ConnectionFixture {
    let suite = "app.myrss.tests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let store: InMemoryTokenStore
    let http: HTTPFixture
    let model: ConnectionModel

    init(token: String? = nil, handler: @escaping StubURLProtocol.Handler = connectionResponse) {
        defaults = UserDefaults(suiteName: suite)!
        store = InMemoryTokenStore(token: token)
        http = HTTPFixture(handler: handler)
        let session = http.session
        model = ConnectionModel(tokenStore: store, defaults: defaults, makeSession: { session })
    }

    func close() {
        http.close()
        defaults.removePersistentDomain(forName: suite)
    }
}

private func connectionResponse(_ request: URLRequest) throws -> (Int, [String: String], Data) {
    switch request.url?.path {
    case "/health/live", "/health/ready": return json(200, #"{"status":"ok"}"#)
    case "/api/v1/me": return json(200, #"{"id":"opaque:user/1"}"#)
    default: throw URLError(.badURL)
    }
}

/// Holds a URLProtocol callback until the main actor changes the connection settings.
/// A deadline prevents a test failure from hanging the runner.
private final class RequestGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false

    func wait() throws {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(5)
        while !released {
            guard condition.wait(until: deadline) else { throw URLError(.timedOut) }
        }
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

@Suite("Connection settings lifecycle")
@MainActor
struct ConnectionModelTests {
    @Test func savePersistsAddressAndTokenSeparately() async throws {
        let fixture = ConnectionFixture()
        defer { fixture.close() }
        #expect(await fixture.model.save(serverURL: "https://rss.test/api/v1/", token: "test-token"))
        #expect(fixture.model.state == .connected(ConnectionReport(live: true, ready: true, userId: "opaque:user/1")))
        #expect(fixture.model.isConfigured)
        #expect(fixture.model.hasToken)
        #expect(fixture.model.settingsError == nil)
        #expect(try fixture.store.readToken() == "test-token")
        #expect(fixture.defaults.persistentDomain(forName: fixture.suite) as? [String: String] == [
            ConnectionModel.serverURLKey: "https://rss.test",
        ])
    }

    @Test func notReadyStillConnectsWithValidToken() async {
        let fixture = ConnectionFixture { request in
            if request.url?.path == "/health/ready" { return json(503, #"{"status":"not_ready"}"#) }
            return try connectionResponse(request)
        }
        defer { fixture.close() }
        #expect(await fixture.model.save(serverURL: "rss.test", token: "test-token"))
        #expect(fixture.model.state == .connected(ConnectionReport(live: true, ready: false, userId: "opaque:user/1")))
    }

    @Test func unauthorizedTokenRequiresAttention() async {
        let fixture = ConnectionFixture { request in
            if request.url?.path == "/api/v1/me" { return json(401, problem(401, code: "invalid_token", detail: "已失效")) }
            return try connectionResponse(request)
        }
        defer { fixture.close() }
        #expect(await fixture.model.save(serverURL: "rss.test", token: "test-token"))
        #expect(fixture.model.state == .unauthorized)
    }

    @Test(arguments: [nil, ""] as [String?])
    func blankTokenReusesStoredToken(_ token: String?) async throws {
        let fixture = ConnectionFixture(token: "test-stored-token")
        defer { fixture.close() }
        #expect(await fixture.model.save(serverURL: "rss.test", token: token))
        #expect(try fixture.store.readToken() == "test-stored-token")
        #expect(fixture.http.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer test-stored-token")
        #expect(fixture.model.state == .connected(ConnectionReport(live: true, ready: true, userId: "opaque:user/1")))
    }

    @Test func clearTokenKeepsAddress() async throws {
        let fixture = ConnectionFixture()
        defer { fixture.close() }
        #expect(await fixture.model.save(serverURL: "rss.test", token: "test-token"))
        fixture.model.clearToken()
        #expect(try fixture.store.readToken() == nil)
        #expect(!fixture.model.hasToken)
        #expect(!fixture.model.isConfigured)
        #expect(fixture.model.client == nil)
        #expect(fixture.model.state == .unconfigured)
        #expect(fixture.model.endpoint?.displayString == "https://rss.test")
        #expect(fixture.defaults.string(forKey: ConnectionModel.serverURLKey) == "https://rss.test")
    }

    @Test func invalidAddressDoesNotPersistOrReplaceToken() async throws {
        let fixture = ConnectionFixture(token: "test-stored-token")
        defer { fixture.close() }
        fixture.defaults.set("https://rss.test", forKey: ConnectionModel.serverURLKey)
        #expect(!(await fixture.model.save(serverURL: "http://external.test", token: "test-new-token")))
        #expect(fixture.defaults.string(forKey: ConnectionModel.serverURLKey) == "https://rss.test")
        #expect(try fixture.store.readToken() == "test-stored-token")
        #expect(fixture.model.settingsError != nil)
        #expect(fixture.http.requests.isEmpty)
    }

    @Test func testConnectionDoesNotPersist() async throws {
        let fixture = ConnectionFixture()
        defer { fixture.close() }
        let result = await fixture.model.test(serverURL: "rss.test", token: "test-token")
        #expect(result == .connected(ConnectionReport(live: true, ready: true, userId: "opaque:user/1")))
        #expect(fixture.model.state == .unconfigured)
        #expect(fixture.defaults.string(forKey: ConnectionModel.serverURLKey) == nil)
        #expect(try fixture.store.readToken() == nil)
    }

    @Test func featureUnauthorizedUpdatesConnectionState() async {
        let fixture = ConnectionFixture()
        defer { fixture.close() }
        #expect(await fixture.model.save(serverURL: "rss.test", token: "test-token"))
        let message = fixture.model.message(for: APIError.unauthorized(nil))
        #expect(fixture.model.state == .unauthorized)
        #expect(!fixture.model.requests.canRequest)
        #expect(!message.isEmpty)
    }

    @Test func clearDuringSaveDoesNotRestoreConnectedState() async {
        let gate = RequestGate()
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let fixture = ConnectionFixture { request in
            if request.url?.path == "/health/ready" {
                signal.yield(())
                try gate.wait()
            }
            return try connectionResponse(request)
        }
        defer { gate.release(); signal.finish(); fixture.close() }
        let save = Task { await fixture.model.save(serverURL: "rss.test", token: "test-token") }
        for await _ in started { break }
        fixture.model.clearToken()
        gate.release()
        _ = await save.value
        #expect(fixture.model.state == .unconfigured)
        #expect(!fixture.model.isConfigured)
    }
}
