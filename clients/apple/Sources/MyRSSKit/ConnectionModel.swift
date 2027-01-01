import Foundation
import Observation

public enum ConnectionState: Equatable, Sendable {
    case unconfigured
    case checking
    case connected(ConnectionReport)
    /// Server rejected the token (401); user must update it.
    case unauthorized
    case unavailable
    case failed(String)
}

/// Owns connection settings: server root in UserDefaults, token in the platform TokenStore.
@MainActor
@Observable
public final class ConnectionModel {
    public private(set) var endpoint: ServerEndpoint?
    public private(set) var hasToken = false
    public private(set) var state: ConnectionState = .unconfigured {
        didSet { if state == .unauthorized { invalidateArticleCaches() } }
    }
    public private(set) var client: APIClient?
    public private(set) var offlineCache: OfflineCacheManager?
    public private(set) var requests = RequestControl()
    /// Last settings or credential storage error, shown inline in the settings form.
    public private(set) var settingsError: String?
    public private(set) var isAccessingCredentials = false

    @ObservationIgnored private let tokenStore: TokenStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let makeSession: @Sendable () -> URLSession
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var checkRevision = UUID()
    @ObservationIgnored private var credentialRevision = UUID()
    @ObservationIgnored private var didLoad = false
    // Kept only in process memory. Testing/saving an unchanged connection must not
    // repeatedly read the credential store for the same secret.
    @ObservationIgnored private var cachedToken: String?

    private struct ArticleObserver {
        weak var model: ArticlesModel?
    }
    @ObservationIgnored private var articleObservers: [ArticleObserver] = []

    func registerArticles(_ model: ArticlesModel) {
        articleObservers.removeAll { $0.model == nil }
        articleObservers.append(ArticleObserver(model: model))
    }

    public func registerOfflineCache(_ manager: OfflineCacheManager) { offlineCache = manager }

    private func invalidateArticleCaches() {
        articleObservers.removeAll { $0.model == nil }
        for observer in articleObservers { observer.model?.clearCaches() }
        offlineCache?.cancelSync()
        offlineCache = nil
    }

    static let serverURLKey = "myrss.serverURL"

    public init(
        tokenStore: TokenStore = PlatformTokenStore(),
        defaults: UserDefaults = .standard,
        makeSession: @escaping @Sendable () -> URLSession = { APIClient.defaultSession() }
    ) {
        self.tokenStore = tokenStore
        self.defaults = defaults
        self.makeSession = makeSession
    }

    public var isConfigured: Bool { client != nil }

    /// Loads persisted settings and checks the connection in the background.
    public func load() async {
        guard !didLoad else { return }
        didLoad = true
        invalidateCheck()
        settingsError = nil
        #if os(macOS)
        if defaults === UserDefaults.standard { Self.restoreLegacyServerURLIfNeeded(into: defaults) }
        #endif
        endpoint = defaults.string(forKey: Self.serverURLKey).flatMap { try? ServerEndpoint(parsing: $0) }
        await readCredentials()
    }

    #if os(macOS)
    private static func restoreLegacyServerURLIfNeeded(into defaults: UserDefaults) {
        guard defaults.string(forKey: serverURLKey) == nil else { return }
        let manager = FileManager.default
        let currentSupport = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        guard !currentSupport.path.contains("/Library/Containers/app.myrss.client/") else { return }
        let oldPreferences = manager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/app.myrss.client/Data/Library/Preferences/app.myrss.client.plist")
        guard let data = try? Data(contentsOf: oldPreferences),
              let serverURL = legacyServerURL(from: data) else { return }
        defaults.set(serverURL, forKey: serverURLKey)
    }

    static func legacyServerURL(from data: Data) -> String? {
        guard let propertyList = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let values = propertyList as? [String: Any],
              let raw = values[serverURLKey] as? String,
              let endpoint = try? ServerEndpoint(parsing: raw) else { return nil }
        return endpoint.displayString
    }
    #endif

    private func readCredentials() async {
        let revision = UUID()
        credentialRevision = revision
        isAccessingCredentials = true
        settingsError = nil
        let store = tokenStore
        do {
            let token = try await Task.detached(priority: .userInitiated) {
                try store.readToken()
            }.value
            guard credentialRevision == revision else { return }
            cachedToken = token
            hasToken = token != nil
            rebuildClient(token: token)
            if isConfigured { recheck() }
        } catch {
            guard credentialRevision == revision else { return }
            cachedToken = nil
            hasToken = false
            rebuildClient(token: nil)
            settingsError = error.localizedDescription
            state = .failed(error.localizedDescription)
        }
        isAccessingCredentials = false
    }

    /// Validates input without persisting it. `token` nil or empty reuses the stored token.
    public func test(serverURL: String, token: String?) async -> ConnectionState {
        do { try requests.check(authenticated: false) }
        catch { return .failed(error.localizedDescription) }
        let endpoint: ServerEndpoint
        let resolvedToken: String
        do {
            endpoint = try ServerEndpoint(parsing: serverURL)
            resolvedToken = try await resolveToken(token)
        } catch {
            return .failed(error.localizedDescription)
        }
        let candidate = APIClient(endpoint: endpoint, token: resolvedToken, session: makeSession())
        let result = await Self.check(candidate)
        if let deadline = candidate.requests.retryNotBefore {
            requests.receive(.rateLimited(retryAfter: deadline.timeIntervalSinceNow, nil))
        }
        return result
    }

    /// Validates and persists settings, then checks the connection. Returns false if the input
    /// was invalid or could not be stored; a failed connection check still keeps the settings.
    @discardableResult
    public func save(serverURL: String, token: String?) async -> Bool {
        guard !isAccessingCredentials else { return false }
        do { try requests.check(authenticated: false) }
        catch { settingsError = error.localizedDescription; return false }
        settingsError = nil
        let newEndpoint: ServerEndpoint
        let resolvedToken: String
        do {
            newEndpoint = try ServerEndpoint(parsing: serverURL)
            resolvedToken = try await resolveToken(token)
        } catch {
            settingsError = error.localizedDescription
            return false
        }
        do {
            if let token, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let store = tokenStore
                isAccessingCredentials = true
                defer { isAccessingCredentials = false }
                try await Task.detached(priority: .userInitiated) { try store.saveToken(resolvedToken) }.value
            }
        } catch {
            settingsError = error.localizedDescription
            return false
        }
        defaults.set(newEndpoint.displayString, forKey: Self.serverURLKey)
        endpoint = newEndpoint
        hasToken = true
        cachedToken = resolvedToken
        invalidateCheck()
        rebuildClient(token: resolvedToken)
        let revision = checkRevision
        state = .checking
        if let client {
            let task = Task { [weak self] in
                let result = await Self.check(client)
                guard !Task.isCancelled, self?.checkRevision == revision else { return }
                self?.state = result
                self?.checkTask = nil
            }
            checkTask = task
            await task.value
        }
        return true
    }

    /// Removes the token from the platform credential store. The server address is kept.
    public func clearToken() async {
        guard !isAccessingCredentials else { return }
        settingsError = nil
        isAccessingCredentials = true
        defer { isAccessingCredentials = false }
        do {
            let store = tokenStore
            try await Task.detached(priority: .userInitiated) { try store.deleteToken() }.value
        } catch {
            settingsError = error.localizedDescription
            return
        }
        hasToken = false
        cachedToken = nil
        credentialRevision = UUID()
        invalidateCheck()
        rebuildClient(token: nil)
    }

    public func recheck() {
        guard let client, requests.canRequest, checkTask == nil else { return }
        invalidateCheck()
        let revision = checkRevision
        state = .checking
        checkTask = Task { [weak self] in
            let result = await Self.check(client)
            guard !Task.isCancelled, self?.checkRevision == revision else { return }
            self?.state = result
            self?.checkTask = nil
        }
    }

    /// Joins an in-flight startup check, avoiding duplicate foreground/network recovery checks.
    public func recheckNow() async {
        recheck()
        await checkTask?.value
    }

    /// Called by feature models when any request returns 401.
    public func reportUnauthorized() {
        if client != nil {
            requests.invalidateAuthorization()
            invalidateCheck()
            state = .unauthorized
        }
    }

    /// Routes an error from a feature request; returns a user-facing message.
    public func message(for error: Error) -> String {
        if case APIError.unauthorized = error { reportUnauthorized() }
        return error.localizedDescription
    }

    private func resolveToken(_ input: String?) async throws -> String {
        if let input, !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return try TokenValidation.validate(input)
        }
        if let cachedToken { return cachedToken }
        let store = tokenStore
        if let stored = try await Task.detached(priority: .userInitiated, operation: { try store.readToken() }).value {
            return stored
        }
        throw TokenValidation.TokenError.empty
    }

    private func invalidateCheck() {
        checkTask?.cancel()
        checkTask = nil
        checkRevision = UUID()
    }

    private func rebuildClient(token: String?) {
        invalidateArticleCaches()
        let control = RequestControl()
        control.isOnline = requests.isOnline
        requests = control
        control.onUnauthorized = { [weak self, weak control] in
            guard let self, self.requests === control else { return }
            self.reportUnauthorized()
        }
        if let endpoint, let token {
            let cacheRoot = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("MyRSS/cache", isDirectory: true)
            let offlineStore = OfflineStore.standard(for: endpoint)
            client = APIClient(endpoint: endpoint, token: token, session: makeSession(), requests: control,
                               articleCache: ArticleDiskCache.standard(for: endpoint),
                               imageCacheDirectory: cacheRoot.map { $0.appendingPathComponent("images-\(ArticleDiskCache.serverKey(endpoint))", isDirectory: true) },
                               offlineStore: offlineStore)
            if state == .unconfigured { state = .checking }
        } else {
            client = nil
            state = .unconfigured
        }
    }

    private static func check(_ client: APIClient) async -> ConnectionState {
        do {
            return .connected(try await client.checkConnection())
        } catch APIError.unauthorized {
            return .unauthorized
        } catch let error as APIError where error.isUnavailable {
            return .unavailable
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
