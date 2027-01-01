import Foundation
import Observation

/// Shared by every request for one connection identity, including automatic network retries.
@MainActor
@Observable
public final class RequestControl {
    /// Physical path only. Service outages must never lock out recovery or settings tests.
    public var isOnline = true
    public var prefersCachedContent: Bool { !isOnline || outageID != nil }
    private(set) var outageID: UUID?
    @ObservationIgnored var onUnavailable: (() -> Void)?

    func serviceUnavailable() {
        guard isOnline, isAuthorized else { return }
        outageID = UUID()
        onUnavailable?()
    }

    func serviceRestored(after outage: UUID) {
        // A late health check must not erase a newer failure from another endpoint.
        if outageID == outage { outageID = nil }
    }

    public private(set) var isAuthorized = true
    public private(set) var retryNotBefore: Date?
    @ObservationIgnored var onUnauthorized: (() -> Void)?
    @ObservationIgnored private let now: @Sendable () -> Date

    public nonisolated init(now: @escaping @Sendable () -> Date = Date.init) { self.now = now }

    public var remainingSeconds: Int {
        guard let retryNotBefore else { return 0 }
        return max(0, Int(retryNotBefore.timeIntervalSince(now()).rounded(.up)))
    }

    public var canRequest: Bool { isOnline && isAuthorized && remainingSeconds == 0 }

    func check(authenticated: Bool) throws {
        guard isOnline else { throw APIError.offline }
        if authenticated, !isAuthorized { throw APIError.unauthorized(nil) }
        if remainingSeconds > 0 {
            throw APIError.rateLimited(retryAfter: retryNotBefore?.timeIntervalSince(now()), nil)
        }
    }

    func receive(_ error: APIError) {
        switch error {
        case .unauthorized:
            guard isAuthorized else { return }
            isAuthorized = false
            onUnauthorized?()
        case .rateLimited(let seconds, _):
            let delay = seconds.flatMap { $0.isFinite ? max(0, $0) : nil } ?? 2
            let date = now().addingTimeInterval(delay)
            retryNotBefore = max(retryNotBefore ?? date, date)
        default: break
        }
    }

    func invalidateAuthorization() { isAuthorized = false }
}
