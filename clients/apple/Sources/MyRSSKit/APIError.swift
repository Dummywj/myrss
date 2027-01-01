import Foundation

/// RFC 9457 problem details as returned by the server. All fields are tolerated as missing.
public struct ProblemDetails: Decodable, Sendable, Equatable {
    public let type: String?
    public let title: String?
    public let status: Int?
    public let detail: String?
    public let instance: String?
    public let code: String?
    public let requestId: String?
    public let errors: [FieldError]?
    public let subscriptionId: String?

    public struct FieldError: Decodable, Sendable, Equatable {
        public let field: String?
        public let code: String?
        public let message: String?
    }

    enum CodingKeys: String, CodingKey {
        case type, title, status, detail, instance, code, errors
        case requestId = "request_id"
        case subscriptionId = "subscription_id"
    }

    public init(
        type: String? = nil, title: String? = nil, status: Int? = nil, detail: String? = nil,
        instance: String? = nil,
        code: String? = nil, requestId: String? = nil, errors: [FieldError]? = nil,
        subscriptionId: String? = nil
    ) {
        self.type = type
        self.title = title
        self.status = status
        self.detail = detail
        self.instance = instance
        self.code = code
        self.requestId = requestId
        self.errors = errors
        self.subscriptionId = subscriptionId
    }
}

public enum APIError: Error, Sendable, Equatable {
    /// Base URL or token not configured / invalid locally.
    case notConfigured
    case invalidServerURL(String)
    /// 401: token missing, invalid or revoked.
    case unauthorized(ProblemDetails?)
    /// 429: wait `retryAfter` seconds before retrying.
    case rateLimited(retryAfter: TimeInterval?, ProblemDetails?)
    /// Any other non-2xx response.
    case server(status: Int, ProblemDetails?)
    case timedOut
    case offline
    case transport(String)
    case decoding(String)
    case cancelled

    public var problem: ProblemDetails? {
        switch self {
        case .unauthorized(let p), .rateLimited(_, let p), .server(_, let p): return p
        default: return nil
        }
    }

    public var status: Int? {
        switch self {
        case .unauthorized: return 401
        case .rateLimited: return 429
        case .server(let status, _): return status
        default: return nil
        }
    }

    /// Machine-readable server code; branch on this, never on `detail`.
    public var code: String? { problem?.code }

    /// A reachable Wi-Fi path can still lead to a disconnected proxy. Keep these
    /// narrower than isTransient: server bugs and invalid responses need attention.
    var isUnavailable: Bool {
        switch self {
        case .offline, .timedOut: return true
        case .server(502, _), .server(503, _), .server(504, _):
            return code != "chat_unavailable" && code != "chat_timeout"
        default: return false
        }
    }

    /// Network-level failures where retrying the same request may succeed.
    public var isTransient: Bool {
        switch self {
        case .timedOut, .offline, .transport: return true
        case .server(let status, _): return status >= 500
        default: return false
        }
    }
}

extension APIError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "尚未配置服务地址或令牌。"
        case .invalidServerURL(let reason):
            return "服务地址无效：\(reason)"
        case .unauthorized:
            return "令牌无效或已失效，请在连接设置中更新令牌。"
        case .rateLimited(let retryAfter, _):
            if let retryAfter { return "请求过于频繁，请在 \(Int(retryAfter.rounded(.up))) 秒后重试。" }
            return "请求过于频繁，请稍后重试。"
        case .server(let status, let problem):
            if status >= 500 {
                return status == 503 ? "服务暂时不可用，请稍后重试。" : "服务端出现错误（\(status)），请稍后重试。"
            }
            switch problem?.code {
            case "group_not_empty": return "分组不为空，请先移出订阅和子分组。"
            case "group_cycle": return "不能将分组移到自身或其子分组中。"
            case "groups_too_deep": return "分组层级过深，请选择更上层的分组。"
            case "resource_conflict": return "同一父分组下已有同名分组。"
            case "subscription_exists": return "该订阅已存在，可在订阅列表中查看。"
            case "file_too_large": return "OPML 文件不能超过 5 MiB，请拆分后导入。"
            case "invalid_opml": return "无法识别 OPML 文件，请检查文件格式。"
            case "empty_opml": return "OPML 文件中没有可导入的订阅。"
            case "too_many_feeds": return "OPML 中的订阅过多，请拆分后导入。"
            case "no_subscriptions": return "没有可刷新的订阅，请先添加订阅或恢复已暂停的订阅。"
            default: break
            }
            if let detail = problem?.detail, !detail.isEmpty { return detail }
            switch status {
            case 403: return "没有执行该操作的权限。"
            case 404: return "资源不存在或已被删除。"
            case 409: return "操作与当前状态冲突。"
            case 413: return "文件或请求内容过大。"
            case 503: return "服务暂时不可用，请稍后重试。"
            case 500...: return "服务端出现错误（\(status)）。"
            default: return "请求失败（\(status)）。"
            }
        case .timedOut:
            return "请求超时，请检查网络或服务地址。"
        case .offline:
            return "无法连接服务器，请检查网络或服务地址。"
        case .transport(let message):
            return "网络错误：\(message)"
        case .decoding:
            return "无法解析服务器响应，客户端与服务端版本可能不一致。"
        case .cancelled:
            return "请求已取消。"
        }
    }
}

extension APIError {
    static func from(urlError: URLError) -> APIError {
        switch urlError.code {
        case .cancelled: return .cancelled
        case .timedOut: return .timedOut
        case .notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
            return .offline
        default:
            return .transport(urlError.localizedDescription)
        }
    }

    /// Retry-After as delta-seconds or HTTP-date.
    static func parseRetryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        if let seconds = TimeInterval(value) { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        if let date = formatter.date(from: value) { return max(0, date.timeIntervalSince(now)) }
        return nil
    }
}
