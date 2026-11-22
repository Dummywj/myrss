import Foundation
import Network
import Observation

/// System reachability reports only changes; HTTP errors still belong to the feature models.
@MainActor
public final class NetworkMonitor {
    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "app.myrss.network")

    public init() {}
    public func start(onChange: @escaping @MainActor @Sendable (Bool) -> Void) {
        monitor?.cancel()
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { path in
            let online = path.status == .satisfied
            Task { @MainActor in onChange(online) }
        }
        monitor.start(queue: queue)
    }
    public func cancel() { monitor?.cancel(); monitor = nil }
}

/// One recovery task for foreground and network transitions. No writes are replayed offline.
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
        if active { recover() } else { suspend() }
    }

    public func setOnline(_ online: Bool) {
        guard isOnline != online else { return }
        connection.requests.isOnline = online
        if online { recover() } else { suspend() }
    }

    public func recover() {
        guard isActive, isOnline, connection.requests.canRequest,
              connection.client != nil, task == nil else { return }
        let current = UUID()
        revision = current
        isRecovering = true
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.revision == current { self.task = nil; self.isRecovering = false }
            }
            await self.connection.recheckNow()
            guard !Task.isCancelled, self.isActive, self.isOnline,
                  self.connection.requests.canRequest else { return }
            await self.articles.syncPendingReadingPositions()
            if self.offlineCache != nil || self.articles.pendingMutationCount > 0 { _ = await self.articles.syncPendingMutations() }
            self.jobs.setPollingAllowed(true)
            async let subscriptions: Void = self.library.load()
            async let articles: Void = self.articles.refreshIfNeeded()
            _ = await (subscriptions, articles)
            guard !Task.isCancelled else { return }
            await self.jobs.loadPendingResults()
            self.offlineCache?.scheduleAutoSyncIfNeeded()
        }
    }

    public func waitForRecovery() async { await task?.value }

    public func suspend() {
        revision = UUID()
        task?.cancel()
        task = nil
        isRecovering = false
        articles.cancelLoading()
        offlineCache?.cancelSync()
        jobs.setPollingAllowed(false)
    }

    public func stop() { isActive = false; suspend(); monitor?.cancel(); started = false }
}
