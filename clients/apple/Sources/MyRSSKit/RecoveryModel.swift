import Foundation
import Network
import Observation

/// The system path can stay satisfied throughout a proxy or gateway outage.
@MainActor
public final class NetworkMonitor {
    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "app.myrss.network")

    public init() {}
    public func start(onChange: @escaping @MainActor @Sendable (Bool) -> Void) {
        monitor?.cancel()
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self, weak monitor] in
                guard let monitor, self?.monitor === monitor else { return }
                onChange(online)
            }
        }
        monitor.start(queue: queue)
    }
    public func cancel() { monitor?.cancel(); monitor = nil }
}

/// Coalesce foreground, path and service recovery. Replay queued writes before refreshing.
@MainActor
@Observable
public final class RecoveryModel {
    public private(set) var isActive = false
    public private(set) var isRecovering = false
    public var isOnline: Bool { connection.requests.isOnline }
    @ObservationIgnored private let connection: ConnectionModel
    @ObservationIgnored private let library: LibraryModel
    @ObservationIgnored private let articles: ArticlesModel
    @ObservationIgnored private let jobs: JobsModel
    @ObservationIgnored private let monitor: NetworkMonitor?
    @ObservationIgnored private let offlineCache: OfflineCacheManager?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var revision = UUID()
    @ObservationIgnored private var started = false
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var retryDelay: Duration = .seconds(5)
    @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    public init(connection: ConnectionModel, library: LibraryModel, articles: ArticlesModel,
                jobs: JobsModel, monitor: NetworkMonitor? = NetworkMonitor(), offlineCache: OfflineCacheManager? = nil) {
        self.connection = connection
        self.library = library
        self.articles = articles
        self.jobs = jobs
        self.monitor = monitor
        self.offlineCache = offlineCache
        jobs.setPollingAllowed(false)
    }

    public func start() {
        guard !started else { return }
        started = true
        monitor?.start { [weak self] online in self?.setOnline(online) }
    }

    public func setActive(_ active: Bool) {
        guard isActive != active else { return }
        isActive = active
        if active {
            articles.client.requests.onUnavailable = { [weak self] in
                self?.jobs.setPollingAllowed(false)
                self?.scheduleRetry()
            }
            recover()
        } else { suspend() }
    }

    public func setOnline(_ online: Bool) {
        guard connection.client === articles.client, isOnline != online else { return }
        connection.requests.isOnline = online
        if online { recover() } else { suspend() }
    }

    private func scheduleRetry() {
        let requests = articles.client.requests
        guard isActive, requests.isOnline, requests.isAuthorized, requests.outageID != nil,
              connection.client === articles.client, task == nil, retryTask == nil else { return }
        let delay = max(retryDelay, .seconds(requests.remainingSeconds))
        retryDelay = min(retryDelay * 2, .seconds(60))
        retryTask = Task { [weak self, sleep] in
            do { try await sleep(delay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            self.recover()
        }
    }

    public func recover() {
        guard isActive, isOnline, connection.requests.isAuthorized,
              let client = connection.client, client === articles.client, task == nil else { return }
        retryTask?.cancel()
        retryTask = nil
        let outage = client.requests.outageID
        let current = UUID()
        revision = current
        isRecovering = true
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.revision == current {
                    self.task = nil
                    self.isRecovering = false
                    self.scheduleRetry()
                }
            }
            guard !Task.isCancelled else { return }
            // The diagnostic check can run independently of the visible content.
            async let check: Void = self.connection.recheckNow()
            // During a known outage only probe the connection until it responds.
            if let outage {
                await check
                guard !Task.isCancelled, self.connection.client === client, client.requests.canRequest,
                      self.connection.state != .unavailable else { return }
                client.requests.serviceRestored(after: outage)
                guard !client.requests.prefersCachedContent else { return }
            }
            if self.offlineCache != nil || self.articles.pendingMutationCount > 0 {
                await self.articles.waitForPendingMutationSync()
            }
            guard !Task.isCancelled, self.connection.client === client, self.connection.requests.isAuthorized else { return }
            async let subscriptions: Void = self.library.load()
            async let articles: Void = self.articles.refreshIfNeeded()
            _ = await (subscriptions, articles)
            guard !Task.isCancelled, self.isActive, self.isOnline,
                  self.connection.client === client, self.connection.requests.canRequest else { return }
            await self.articles.syncPendingReadingPositions()
            guard !Task.isCancelled, self.connection.client === client, self.connection.requests.canRequest else { return }
            await check
            guard !Task.isCancelled, self.connection.client === client, client.requests.canRequest else { return }
            guard !client.requests.prefersCachedContent else { return }
            self.retryDelay = .seconds(5)
            self.jobs.setPollingAllowed(true)
            await self.jobs.loadPendingResults()
            self.offlineCache?.scheduleAutoSyncIfNeeded()
        }
    }

    public func waitForRecovery() async { await task?.value }

    public func suspend() {
        revision = UUID()
        retryTask?.cancel()
        retryTask = nil
        retryDelay = .seconds(5)
        task?.cancel()
        task = nil
        isRecovering = false
        articles.cancelLoading()
        articles.cancelDetailWarmup()
        articles.cancelPendingMutationSync()
        offlineCache?.cancelSync()
        jobs.setPollingAllowed(false)
    }

    public func stop() { isActive = false; suspend(); monitor?.cancel(); started = false }
}
