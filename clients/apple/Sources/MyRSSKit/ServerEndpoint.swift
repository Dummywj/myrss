import Foundation

/// A normalized server root. Users may enter `host`, `https://host/`, or `https://host/api/v1`;
/// all normalize to the same root so `/api/v1` is never doubled.
public struct ServerEndpoint: Sendable, Equatable, Hashable {
    /// Root without trailing slash and without `/api/v1`, e.g. `https://rss.example.com` or
    /// `https://example.com/myrss` behind a path-prefixed reverse proxy.
    public let root: URL

    public init(root: URL) throws {
        try self.init(parsing: root.absoluteString)
    }

    public init(parsing input: String) throws {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw APIError.invalidServerURL("请输入服务地址") }
        if !text.contains("://") { text = "https://" + text }
        guard var components = URLComponents(string: text) else {
            throw APIError.invalidServerURL("无法识别的地址")
        }
        guard let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw APIError.invalidServerURL("只支持 http 或 https")
        }
        guard let host = components.host, !host.isEmpty else {
            throw APIError.invalidServerURL("缺少主机名")
        }
        guard components.user == nil, components.password == nil else {
            throw APIError.invalidServerURL("地址中不能包含用户名或密码")
        }
        if let port = components.port, !(1...65535).contains(port) {
            throw APIError.invalidServerURL("端口必须介于 1 和 65535 之间")
        }
        if scheme == "http" && !Self.isLoopback(host) {
            throw APIError.invalidServerURL("非本机地址必须使用 HTTPS")
        }
        components.scheme = scheme
        components.host = host.lowercased()
        components.query = nil
        components.fragment = nil

        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/api/v1") {
            path.removeLast("/api/v1".count)
        }
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path

        guard let url = components.url else { throw APIError.invalidServerURL("无法识别的地址") }
        root = url
    }

    /// Plain HTTP is only accepted for the local machine (e.g. an SSH tunnel to 127.0.0.1).
    public static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h == "::1" { return true }
        let octets = h.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets[0] == "127" && octets.allSatisfy {
            !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } && UInt8($0) != nil
        }
    }

    public var isSecure: Bool { root.scheme == "https" }

    public var displayString: String { root.absoluteString }

    /// Credential boundary: exact origin and a complete base-path segment, without traversal.
    func contains(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let base = URLComponents(url: root, resolvingAgainstBaseURL: false),
              c.scheme?.lowercased() == base.scheme, c.host?.lowercased() == base.host,
              (c.port ?? (c.scheme == "https" ? 443 : 80)) == (base.port ?? (base.scheme == "https" ? 443 : 80)),
              c.user == nil, c.password == nil, Self.safePath(c.percentEncodedPath) else { return false }
        return base.path.isEmpty || c.path == base.path || c.path.hasPrefix(base.path + "/")
    }

    static func safePath(_ path: String) -> Bool {
        // Reject encoded separators and repeated decoding as well as literal dot segments.
        let lower = path.lowercased()
        guard !lower.contains("%2f"), !lower.contains("%5c"), !lower.contains("%25"),
              !path.contains("\\"), let decoded = path.removingPercentEncoding else { return false }
        return !decoded.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    /// `path` is relative to the root, e.g. `/api/v1/me` or `/health/live`.
    public func url(path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: root, resolvingAgainstBaseURL: false)!
        components.path = components.path + (path.hasPrefix("/") ? path : "/" + path)
        let items = query.filter { $0.value != nil }
        components.queryItems = items.isEmpty ? nil : items
        return components.url!
    }
}

public enum TokenValidation {
    /// Returns the trimmed token or throws if it cannot be sent safely in a header.
    public static func validate(_ raw: String) throws -> String {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw TokenError.empty }
        if token.lowercased().hasPrefix("bearer ") { throw TokenError.includesScheme }
        let allowed = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~/=")
            .union(.alphanumerics)
        guard token.unicodeScalars.allSatisfy({ $0.isASCII && allowed.contains($0) }) else {
            throw TokenError.invalidCharacters
        }
        return token
    }

    public enum TokenError: Error, LocalizedError, Equatable {
        case empty, includesScheme, invalidCharacters

        public var errorDescription: String? {
            switch self {
            case .empty: return "请输入令牌。"
            case .includesScheme: return "只需填写令牌本身，不要包含“Bearer ”前缀。"
            case .invalidCharacters: return "令牌包含空格或不支持的字符。"
            }
        }
    }
}
