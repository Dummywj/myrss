import Foundation
import Observation

@MainActor
@Observable
public final class JobTrackingState: Identifiable {
    public nonisolated let reference: JobRef
    public nonisolated var id: String { reference.id }
    public fileprivate(set) var job: Job?
    public fileprivate(set) var isPolling = false
    public fileprivate(set) var message: String?
    public internal(set) var items: [JobItem] = []
    public internal(set) var itemsMessage: String?
    public internal(set) var isLoadingItems = false
    public private(set) var retryNotBefore: Date?
    public var isTerminal: Bool { job?.status.isTerminal == true }
    public var failedItems: [JobItem] { items.filter { $0.error != nil || $0.status == .failed || $0.outcome == "invalid" } }

    init(reference: JobRef) { self.reference = reference }

    fileprivate func rateLimited(until date: Date) { retryNotBefore = date }
}

/// One cancellable polling task per job id, retaining the last snapshot through errors and retries.
@MainActor
@Observable
public final class JobPoller {
    public typealias Sleep = @Sendable (TimeInterval) async throws -> Void
    public private(set) var states: [String: JobTrackingState] = [:]
    @ObservationIgnored private let fetch: @Sendable (String) async throws -> Job
    @ObservationIgnored private let sleep: Sleep
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var revisions: [String: UUID] = [:]

    public init(client: APIClient, sleep: @escaping Sleep = JobPoller.sleep) {
        fetch = { try await client.job(id: $0) }
        self.sleep = sleep
    }

    public init(fetch: @escaping @Sendable (String) async throws -> Job, sleep: @escaping Sleep) {
        self.fetch = fetch
        self.sleep = sleep
    }

    public nonisolated static func sleep(_ seconds: TimeInterval) async throws {
        try await Task.sleep(for: .seconds(seconds))
    }

    @discardableResult
    public func retain(_ reference: JobRef) -> JobTrackingState {
        let state = states[reference.id] ?? JobTrackingState(reference: reference)
        states[reference.id] = state
        return state
    }

    @discardableResult
    public func start(
        _ reference: JobRef,
        onTerminal: @escaping @MainActor (Job) async -> Void = { _ in },
        onError: @escaping @MainActor (APIError) -> String = { $0.localizedDescription }
    ) -> Task<Void, Never> {
        if let task = tasks[reference.id] { return task }
        let state = retain(reference)
        if state.isTerminal { return Task {} }
        state.isPolling = true
        state.message = nil
        let revision = UUID()
        revisions[reference.id] = revision
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(state, revision: revision, onTerminal: onTerminal, onError: onError)
        }
        tasks[reference.id] = task
        return task
    }

    public func cancel(id: String) {
        revisions[id] = nil
        tasks.removeValue(forKey: id)?.cancel()
        states[id]?.isPolling = false
    }

    public func cancelAll() { for id in Array(tasks.keys) { cancel(id: id) } }

    private func run(
        _ state: JobTrackingState, revision: UUID,
        onTerminal: @MainActor (Job) async -> Void, onError: @MainActor (APIError) -> String
    ) async {
        let id = state.id
        defer {
            if revisions[id] == revision {
                tasks[id] = nil
                revisions[id] = nil
                state.isPolling = false
            }
        }
        var delay = state.job.map { interval($0.pollAfterSeconds) } ?? interval(state.reference.pollAfterSeconds)
        delay = max(delay, state.retryNotBefore?.timeIntervalSinceNow ?? 0)
        var backoff: TimeInterval = 2
        while !Task.isCancelled, revisions[id] == revision {
            do {
                try await sleep(delay)
                try Task.checkCancellation()
                let job = try await fetch(id)
                guard !Task.isCancelled, revisions[id] == revision else { return }
                state.job = job
                state.message = nil
                backoff = 2
                if job.status.isTerminal {
                    await onTerminal(job)
                    return
                }
                delay = interval(job.pollAfterSeconds)
            } catch {
                guard !Task.isCancelled, revisions[id] == revision else { return }
                let mapped = error is CancellationError ? APIError.cancelled
                    : (error as? APIError ?? .transport(error.localizedDescription))
                if mapped == .cancelled { return }
                if mapped.isUnavailable {
                    state.message = nil
                } else {
                    let routed = onError(mapped)
                    state.message = mapped.status == 404 ? "任务不存在或已过期，请重新发起操作。" : routed
                }
                if case .rateLimited(let retryAfter, _) = mapped {
                    delay = retryAfter.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 2
                    state.rateLimited(until: Date().addingTimeInterval(delay))
                } else if mapped.isTransient {
                    delay = backoff
                    backoff = min(backoff * 2, 30)
                } else {
                    return
                }
            }
        }
    }

    private func interval(_ seconds: Int?) -> TimeInterval {
        guard let seconds, seconds > 0 else { return 2 }
        return TimeInterval(seconds)
    }
}
