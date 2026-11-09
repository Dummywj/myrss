import Foundation
import Testing
@testable import MyRSSKit

@Suite("Connection input")
struct EndpointTests {
    @Test(arguments: [
        ("rss.test", "https://rss.test"),
        ("https://rss.test/", "https://rss.test"),
        ("https://rss.test/api/v1/", "https://rss.test"),
        ("https://rss.test/myrss/api/v1/", "https://rss.test/myrss"),
        ("https://rss.test/myrss/", "https://rss.test/myrss"),
        ("https://rss.test/api/", "https://rss.test/api"),
        ("https://rss.test/myrss/api/v1/?x=1#settings", "https://rss.test/myrss"),
        ("http://127.0.0.1:8000/", "http://127.0.0.1:8000"),
        ("http://localhost:8000", "http://localhost:8000"),
        ("http://[::1]:8000", "http://[::1]:8000"),
    ])
    func normalizesRoot(input: String, expected: String) throws {
        let endpoint = try ServerEndpoint(parsing: input)
        #expect(endpoint.displayString == expected)
        #expect(endpoint.url(path: "/api/v1/me").absoluteString == expected + "/api/v1/me")
        #expect(endpoint.url(path: "/health/live").absoluteString == expected + "/health/live")
    }

    @Test(arguments: [
        "", "http://rss.test", "ftp://rss.test", "https://user:password@rss.test",
        "https://user@rss.test", "http://127.evil.test", "http://127.0.0.1.evil.test",
        "http://192.168.1.2:8000", "https://", "https://rss.test:99999",
    ])
    func rejectsUnsafeOrInvalidAddresses(_ input: String) {
        #expect(throws: APIError.self) { try ServerEndpoint(parsing: input) }
    }

    @Test func queryValuesAreEncoded() throws {
        let endpoint = try ServerEndpoint(parsing: "rss.test")
        let url = endpoint.url(path: "/api/v1/articles", query: [
            URLQueryItem(name: "cursor", value: "opaque/+?&=值"), URLQueryItem(name: "group_id", value: nil),
        ])
        let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(parts.queryItems == [URLQueryItem(name: "cursor", value: "opaque/+?&=值")])
    }

    @Test func urlInitializerUsesTheSameValidation() throws {
        let endpoint = try ServerEndpoint(root: #require(URL(string: "https://rss.test/api/v1/")))
        #expect(endpoint.url(path: "/api/v1/me").absoluteString == "https://rss.test/api/v1/me")
        let unsafe = try #require(URL(string: "http://external.test"))
        #expect(throws: APIError.self) { try ServerEndpoint(root: unsafe) }
    }

    @Test(arguments: ["", "  ", "Bearer test-token", "bearer test-token", "test token", "test\ntoken", "test\rtoken"])
    func rejectsInvalidTokens(_ token: String) {
        #expect(throws: TokenValidation.TokenError.self) { try TokenValidation.validate(token) }
    }

    @Test func urlSafeTokenIsAccepted() throws {
        #expect(try TokenValidation.validate("test-token_URLsafe-0123456789") == "test-token_URLsafe-0123456789")
    }
}
