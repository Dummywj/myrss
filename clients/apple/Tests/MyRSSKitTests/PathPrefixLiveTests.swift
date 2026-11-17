#if os(macOS)
import Foundation
import Testing
@testable import MyRSSKit

/// Read-only validation; credentials are read in process and never included in output.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MYRSS_PREFIX_LIVE"] == "1"))
struct PathPrefixLiveTests {
    @Test func liveReadOnlyCheck() async throws {
        let token = try #require(try FileTokenStore().readToken())
        let client = APIClient(endpoint: try ServerEndpoint(parsing: PathPrefixTests.root), token: token)
        func get(_ path: String, query: [URLQueryItem] = []) async throws -> Data {
            let response: APIResponse = try await client.send(APIRequest(.get, path, query: query, authenticated: !path.hasPrefix("/health/")))
            print("PREFIX_LIVE status=\(response.http.statusCode)")
            return response.data
        }
        _ = try await get("/health/ready")
        _ = try await get("/api/v1/me")
        let subscriptions = try JSONCoding.decoder().decode(Page<Subscription>.self, from: await get("/api/v1/subscriptions"))
        print("PREFIX_LIVE subscriptions_count=\(subscriptions.items.count)")
        var stored: String?, proxied: String?
        var relativeCount = 0, prefixedCount = 0, absoluteCount = 0, oldHostCount = 0, externalCount = 0
        func inspect(_ value: Any) {
            if let object = value as? [String: Any] { object.values.forEach(inspect) }
            else if let array = value as? [Any] { array.forEach(inspect) }
            else if let text = value as? String {
                let regex = try! NSRegularExpression(pattern: #"(?:https?://[^\s\"'<>]+|/(?:myrss/)?api/v1/[^\s\"'<>]+)"#)
                for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    let raw = String(text[Range(match.range, in: text)!]).replacingOccurrences(of: "&amp;", with: "&")
                    if raw.hasPrefix("/api/v1/") { relativeCount += 1 }
                    else if raw.hasPrefix("/myrss/api/v1/") { prefixedCount += 1 }
                    else if raw.contains("/api/v1/") { absoluteCount += 1 }
                    else { externalCount += 1 }
                    if raw.hasPrefix("https://api.yuweijie101.top/") { oldHostCount += 1 }
                    if stored == nil, client.serverImageURL(raw) != nil { stored = raw }
                    if proxied == nil, let url = URL(string: raw), APIClient.needsImageProxy(url) { proxied = raw }
                }
            }
        }
        var cursor: String?, firstID: String?, articleCount = 0
        for _ in 0..<6 {
            let data = try await get("/api/v1/articles", query: [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "cursor", value: cursor)])
            inspect(try JSONSerialization.jsonObject(with: data))
            let page = try JSONCoding.decoder().decode(Page<Article>.self, from: data)
            articleCount += page.items.count
            if firstID == nil, let article = page.items.first {
                firstID = article.id
                let detail = try await get("/api/v1/articles/\(article.id)")
                _ = try JSONCoding.decoder().decode(ArticleDetail.self, from: detail)
                inspect(try JSONSerialization.jsonObject(with: detail))
            }
            cursor = page.nextCursor
            if cursor == nil || (stored != nil && proxied != nil) { break }
        }
        print("PREFIX_LIVE articles_count=\(articleCount) relative_count=\(relativeCount) prefixed_count=\(prefixedCount) absolute_api_count=\(absoluteCount) old_host_count=\(oldHostCount) external_count=\(externalCount)")
        if let stored {
            let (data, _) = try await client.imageData(for: stored)
            print("PREFIX_LIVE stored_image_status=200 byte_count=\(data.count)")
        }
        if let proxied {
            let (data, _) = try await client.imageData(for: proxied)
            print("PREFIX_LIVE proxied_image_status=200 byte_count=\(data.count)")
        }
        #expect(stored != nil)
        print("PREFIX_LIVE proxied_available_count=\(proxied == nil ? 0 : 1)")
        let id = try #require(firstID)
        let history = try await get("/api/v1/articles/\(id)/chat")
        let object = try JSONSerialization.jsonObject(with: history) as? [String: Any]
        print("PREFIX_LIVE chat_count=\((object?["messages"] as? [Any])?.count ?? 0)")
    }
}
#endif
