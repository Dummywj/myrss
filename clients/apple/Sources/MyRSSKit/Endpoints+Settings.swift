import Foundation

extension APIClient {
    public func settings() async throws -> ScheduleSettings {
        try await send(APIRequest(.get, "/api/v1/settings"))
    }

    public func updateSettings(_ patch: ScheduleSettingsPatch) async throws -> ScheduleSettings {
        try await send(APIRequest.json(.patch, "/api/v1/settings", body: patch))
    }
}
