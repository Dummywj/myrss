import Foundation
import Observation

@MainActor
@Observable
public final class SettingsModel {
    public private(set) var saved: ScheduleSettings?
    public var refreshEnabled = true { didSet { didEdit() } }
    public var dailyRefreshTime = "03:00" { didSet { didEdit() } }
    public var timezone = TimeZone.current.identifier { didSet { didEdit() } }
    public private(set) var isLoading = false
    public private(set) var isSaving = false
    public private(set) var didSave = false
    public private(set) var message: String?
    public let requests: RequestControl
    @ObservationIgnored private let client: APIClient
    @ObservationIgnored private let errorMessage: (Error) -> String

    public init(client: APIClient, message: @escaping (Error) -> String = { $0.localizedDescription }) {
        self.client = client
        requests = client.requests
        errorMessage = message
    }

    public var changes: ScheduleSettingsPatch {
        guard let saved else { return ScheduleSettingsPatch() }
        return ScheduleSettingsPatch(
            refreshEnabled: refreshEnabled == saved.refreshEnabled ? nil : refreshEnabled,
            dailyRefreshTime: dailyRefreshTime == saved.dailyRefreshTime ? nil : dailyRefreshTime,
            timezone: timezone == saved.timezone ? nil : timezone)
    }
    public var hasChanges: Bool { !changes.isEmpty }
    public var validationMessage: String? {
        if !Self.isValidTime(dailyRefreshTime) { return "每日时间须为 00:00–23:59（HH:mm）。" }
        if TimeZone(identifier: timezone) == nil { return "请选择有效的 IANA 时区。" }
        return nil
    }
    public var canSave: Bool { saved != nil && hasChanges && validationMessage == nil && !isSaving && !isLoading && requests.canRequest }

    public nonisolated static func isValidTime(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 5, bytes[2] == 58,
              [bytes[0], bytes[1], bytes[3], bytes[4]].allSatisfy({ (48...57).contains($0) }) else { return false }
        return (bytes[0] - 48) * 10 + bytes[1] - 48 < 24 && (bytes[3] - 48) * 10 + bytes[4] - 48 < 60
    }

    public nonisolated static func timezones(matching search: String) -> [String] {
        TimeZone.knownTimeZoneIdentifiers.filter { search.isEmpty || $0.localizedCaseInsensitiveContains(search) }
    }

    public func load() async {
        guard !isLoading, !isSaving else { return }
        isLoading = true
        message = nil
        defer { isLoading = false }
        do {
            let value = try await client.settings()
            guard !Task.isCancelled else { return }
            // An explicit reload must not discard an unsaved draft.
            if saved == nil || !hasChanges { apply(value) }
        } catch {
            guard !Task.isCancelled else { return }
            message = errorMessage(error)
        }
    }

    @discardableResult
    public func save() async -> Bool {
        guard !isSaving, !isLoading, saved != nil else { return false }
        guard hasChanges else { return true }
        guard validationMessage == nil else { message = validationMessage; return false }
        guard requests.canRequest else { return false }
        let patch = changes
        isSaving = true
        didSave = false
        message = nil
        defer { isSaving = false }
        do {
            let value = try await client.updateSettings(patch)
            guard !Task.isCancelled else { return false }
            apply(value)
            didSave = true
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            let routed = errorMessage(error)
            message = Self.validationError(error) ?? routed
            return false
        }
    }

    private func didEdit() { didSave = false; message = nil }
    private func apply(_ value: ScheduleSettings) {
        saved = value
        refreshEnabled = value.refreshEnabled
        dailyRefreshTime = value.dailyRefreshTime
        timezone = value.timezone
    }

    private static func validationError(_ error: Error) -> String? {
        guard let error = error as? APIError, error.status == 422 else { return nil }
        switch error.code {
        case "invalid_timezone": return "服务端不接受此 IANA 时区，请重新选择后重试。"
        case "invalid_daily_refresh_time": return "服务端不接受此每日时间，请按 HH:mm 修改后重试。"
        case "validation_error":
            let fields = error.problem?.errors ?? []
            if fields.contains(where: { $0.field?.hasSuffix("timezone") == true }) {
                return "服务端不接受此 IANA 时区，请重新选择后重试。"
            }
            if fields.contains(where: { $0.field?.hasSuffix("daily_refresh_time") == true }) {
                return "每日时间无效，请按 HH:mm 修改后重试。"
            }
            // Some server validators report a body-level value_error for an unknown zone.
            return "服务端校验未通过，请检查每日时间和 IANA 时区后重试。"
        default: return "调度设置无效，请检查每日时间和 IANA 时区后重试。"
        }
    }
}
