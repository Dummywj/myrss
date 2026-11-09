import Foundation

public struct ConnectionReport: Sendable, Equatable {
    public let live: Bool
    /// False when /health/ready returns 503 (database or migrations not ready).
    public let ready: Bool
    public let userId: String
}

extension APIClient {
    public func healthLive() async throws -> HealthStatus {
        try await send(APIRequest(.get, "/health/live", authenticated: false))
    }

    public func healthReady() async throws -> HealthStatus {
        try await send(APIRequest(.get, "/health/ready", authenticated: false))
    }

    public func me() async throws -> Me {
        try await send(APIRequest(.get, "/api/v1/me"))
    }

    /// Checks reachability, readiness and the token. Throws for unreachable server or bad token;
    /// a not-ready database is reported, not thrown, because the token can still be valid.
    public func checkConnection() async throws -> ConnectionReport {
        _ = try await healthLive()
        var ready = true
        do {
            _ = try await healthReady()
        } catch APIError.server(status: 503, _) {
            ready = false
        }
        let me = try await me()
        return ConnectionReport(live: true, ready: ready, userId: me.id)
    }
}
