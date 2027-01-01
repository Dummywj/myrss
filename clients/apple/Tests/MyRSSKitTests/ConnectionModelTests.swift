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

/// Instruments only fake credentials. The optional gate proves that a slow
/// storage provider does not prevent the main actor from rendering progress.
private final class CredentialProbe: TokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    private var reads = 0
    private var writes = 0
    private var deletes = 0
    private var usedMainThread = false
    let beforeRead: @Sendable () throws -> Void
    let failRead: Bool

    init(token: String?, failRead: Bool = false, beforeRead: @escaping @Sendable () throws -> Void = {}) {
        self.token = token
        self.failRead = failRead
        self.beforeRead = beforeRead
    }

    func readToken() throws -> String? {
        let value = lock.withLock {
            reads += 1
            usedMainThread = usedMainThread || Thread.isMainThread
            return token
        }
        try beforeRead()
        if failRead { throw CocoaError(.fileReadNoPermission) }
        return value
    }
    func saveToken(_ value: String) throws {
        lock.withLock {
            writes += 1; token = value
            usedMainThread = usedMainThread || Thread.isMainThread
        }
    }
    func deleteToken() throws {
        lock.withLock {
            deletes += 1; token = nil
            usedMainThread = usedMainThread || Thread.isMainThread
        }
    }
    var counts: (reads: Int, writes: Int, deletes: Int, usedMainThread: Bool) {
        lock.withLock { (reads, writes, deletes, usedMainThread) }
    }
}

@Suite("Connection settings lifecycle")
@MainActor
struct ConnectionModelTests {
    @Test func slowStartupKeepsMainActorResponsiveAndReusesLoadedCredentials() async {
        let gate = RequestGate()
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let fixture = ConnectionFixture()
        defer { gate.release(); signal.finish(); fixture.close() }
        fixture.defaults.set("https://rss.test", forKey: ConnectionModel.serverURLKey)
        let store = CredentialProbe(token: "fake-startup-token") { signal.yield(()); try gate.wait() }
        let session = fixture.http.session
        let model = ConnectionModel(tokenStore: store, defaults: fixture.defaults, makeSession: { session })
        let load = Task { await model.load() }
        for await _ in started { break }
        #expect(model.isAccessingCredentials)
        #expect(model.endpoint?.displayString == "https://rss.test")
        #expect(!model.isConfigured)
        gate.release()
        await load.value
        await model.recheckNow()
        await model.load()
        #expect(await model.test(serverURL: "rss.test", token: nil)
            == .connected(ConnectionReport(live: true, ready: true, userId: "opaque:user/1")))
        #expect(await model.save(serverURL: "rss.test", token: ""))
        #expect(!model.isAccessingCredentials)
        #expect(store.counts.reads == 1)
        #expect(store.counts.writes == 0)
        #expect(!store.counts.usedMainThread)
    }

    @Test func credentialReadFailureCanRecoverBySavingAndClearingOffMainActor() async {
        let fixture = ConnectionFixture()
        defer { fixture.close() }
        fixture.defaults.set("https://rss.test", forKey: ConnectionModel.serverURLKey)
        let store = CredentialProbe(token: "fake-old-token", failRead: true)
        let session = fixture.http.session
        let model = ConnectionModel(tokenStore: store, defaults: fixture.defaults, makeSession: { session })
        await model.load()
        if case .failed = model.state {} else { Issue.record("Expected a recoverable credential error") }
        #expect(!model.isAccessingCredentials)
        #expect(!model.isConfigured)
        #expect(model.settingsError != nil)
        #expect(await model.save(serverURL: "rss.test", token: "fake-new-token"))
        #expect(model.isConfigured)
        #expect(model.settingsError == nil)
        await model.clearToken()
        #expect(model.state == .unconfigured)
        #expect(model.endpoint?.displayString == "https://rss.test")
        #expect(store.counts.reads == 1)
        #expect(store.counts.writes == 1)
        #expect(store.counts.deletes == 1)
        #expect(!store.counts.usedMainThread)
    }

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
        #expect(!fixture.model.requests.prefersCachedContent)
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
        await fixture.model.clearToken()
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
        await fixture.model.clearToken()
        gate.release()
        _ = await save.value
        #expect(fixture.model.state == .unconfigured)
        #expect(!fixture.model.isConfigured)
    }
}
