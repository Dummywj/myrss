import Foundation
import Observation

@MainActor
@Observable
public final class JobsModel {
    public let poller: JobPoller
    public private(set) var jobIds: [String] = []
    public private(set) var isSubmitting = false
    public private(set) var message: String?
    public var hasPendingSubmission: Bool { pendingRequest != nil }
    public var canRetrySubmission: Bool { pendingRequest != nil && !isSubmitting && client.requests.canRequest }
    public var retryRemainingSeconds: Int { client.requests.remainingSeconds }
    public var trackedJobs: [JobTrackingState] { jobIds.compactMap { poller.states[$0] } }
    public var activeCount: Int { trackedJobs.filter(\.isPolling).count }

    @ObservationIgnored private let client: APIClient
    @ObservationIgnored private let library: LibraryModel
    @ObservationIgnored private let errorMessage: (Error) -> String
    @ObservationIgnored private var pendingRequest: APIRequest?
    @ObservationIgnored private var completed: Set<String> = []
    @ObservationIgnored private var loadedResults: Set<String> = []
    @ObservationIgnored private var pollingAllowed = true
    @ObservationIgnored private var suspendedIds: Set<String> = []

    public init(
        client: APIClient, library: LibraryModel, poller: JobPoller? = nil,
        message: @escaping (Error) -> String = { $0.localizedDescription }
    ) {
        self.client = client
        self.library = library
        self.poller = poller ?? JobPoller(client: client)
        errorMessage = message
    }

    @discardableResult
    public func importOPML(data: Data, filename: String) async -> JobRef? {
        guard !isSubmitting else { return nil }
        do {
            let request = try APIRequest.importOPML(data: data, filename: filename, idempotencyKey: IdempotencyKey.make())
            return await submit(request)
        } catch { message = errorMessage(error); pendingRequest = nil; return nil }
    }

    @discardableResult
    public func retrySubmission() async -> JobRef? {
        guard let pendingRequest, canRetrySubmission else { return nil }
        return await submit(pendingRequest)
    }

    @discardableResult
    public func track(_ reference: JobRef) -> Task<Void, Never> {
        if !jobIds.contains(reference.id) { jobIds.insert(reference.id, at: 0) }
        if !pollingAllowed {
            poller.retain(reference)
            suspendedIds.insert(reference.id)
            return Task {}
        }
        return poller.start(reference, onTerminal: { [weak self] job in
            await self?.finished(job)
        }, onError: { [weak self] error in
            self?.errorMessage(error) ?? error.localizedDescription
        })
    }

    public func trackInitialRefresh(id: String?) {
        guard let id else { return }
        track(JobRef(id: id, type: .refresh))
    }

    public func resume() {
        for state in trackedJobs where !state.isTerminal { track(state.reference) }
    }

    public func setPollingAllowed(_ allowed: Bool) {
        guard pollingAllowed != allowed else { return }
        pollingAllowed = allowed
        if allowed {
            let ids = suspendedIds
            suspendedIds = []
            for state in trackedJobs where ids.contains(state.id) && !state.isTerminal { track(state.reference) }
        } else {
            suspendedIds.formUnion(trackedJobs.filter(\.isPolling).map(\.id))
            poller.cancelAll()
        }
    }

    public func stopTracking(id: String) { suspendedIds.remove(id); poller.cancel(id: id) }
    public func stopAll() { suspendedIds = []; poller.cancelAll() }
    public func clearMessage() { message = nil }

    /// Retry terminal results after closing a panel cancelled its final reads.
    public func loadPendingResults() async {
        let pending = trackedJobs.filter { $0.isTerminal && !loadedResults.contains($0.id) }
        guard !pending.isEmpty else { return }
        await library.load()
        guard !Task.isCancelled else { return }
        for state in pending {
            await loadItems(id: state.id)
            guard !Task.isCancelled else { return }
        }
    }

    public func loadItems(id: String) async {
        guard let state = poller.states[id], !state.isLoadingItems else { return }
        state.isLoadingItems = true
        state.itemsMessage = nil
        defer { state.isLoadingItems = false }
        do {
            let items = try await client.allJobItems(id: id)
            guard !Task.isCancelled else { return }
            state.items = items
            loadedResults.insert(id)
        } catch let failure as PaginationFailure<JobItem> {
            guard !Task.isCancelled else { return }
            if !failure.items.isEmpty { state.items = failure.items }
            guard !failure.underlying.isUnavailable else { return }
            state.itemsMessage = failure.underlying.status == 404
                ? "任务子项不存在或已过期。" : errorMessage(failure.underlying)
        } catch {
            guard !Task.isCancelled else { return }
            if (error as? APIError)?.isUnavailable != true { state.itemsMessage = errorMessage(error) }
        }
    }

    private func submit(_ request: APIRequest) async -> JobRef? {
        guard client.requests.canRequest else { return nil }
        isSubmitting = true
        message = nil
        pendingRequest = request
        defer { isSubmitting = false }
        do {
            let reference: JobRef = try await client.send(request)
            pendingRequest = nil
            track(reference)
            return reference
        } catch {
            message = errorMessage(error)
            let apiError = error as? APIError
            if apiError?.isTransient != true && apiError?.status != 429 { pendingRequest = nil }
            return nil
        }
    }

    private func finished(_ job: Job) async {
        guard completed.insert(job.id).inserted else { return }
        if job.type == .opmlImport, let refreshId = job.result["refresh_job_id"]?.stringValue {
            trackInitialRefresh(id: refreshId)
        }
        await library.load()
        guard !Task.isCancelled else { return }
        await loadItems(id: job.id)
    }
}
