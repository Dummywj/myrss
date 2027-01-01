import Foundation
import Testing
@testable import MyRSSKit

@Suite("Problem Details and HTTP errors")
struct APIErrorTests {
    @Test func onlyConnectivityFailuresTriggerOfflineReading() {
        for status in [502, 503, 504] {
            #expect(APIError.server(status: status, nil).isUnavailable)
        }
        for code in [URLError.Code.notConnectedToInternet, .networkConnectionLost, .cannotFindHost,
                     .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .timedOut] {
            #expect(APIError.from(urlError: URLError(code)).isUnavailable)
        }
        for error in [APIError.unauthorized(nil), .notConfigured, .invalidServerURL("bad URL"),
                      .rateLimited(retryAfter: 1, nil), .server(status: 422, nil), .server(status: 500, nil),
                      .server(status: 503, ProblemDetails(code: "chat_unavailable")),
                      .server(status: 504, ProblemDetails(code: "chat_timeout")), .cancelled] {
            #expect(!error.isUnavailable)
        }
    }

    @Test func decodesProblemDetailsWithFieldErrors() throws {
        let body = Data(#"{"type":"about:blank","title":"Unprocessable Content","status":422,"detail":"无效参数","instance":"/api/v1/refresh-jobs","code":"invalid_subscription_ids","request_id":"req-test","errors":[{"field":"subscription_ids","code":"empty","message":"不能为空"}],"future_field":true}"#.utf8)
        let details = try JSONCoding.decoder().decode(ProblemDetails.self, from: body)
        #expect(details.type == "about:blank")
        #expect(details.title == "Unprocessable Content")
        #expect(details.status == 422)
        #expect(details.detail == "无效参数")
        #expect(details.instance == "/api/v1/refresh-jobs")
        #expect(details.code == "invalid_subscription_ids")
        #expect(details.requestId == "req-test")
        #expect(details.errors?.count == 1)
        #expect(details.errors?.first?.field == "subscription_ids")
        #expect(details.errors?.first?.code == "empty")
        #expect(details.errors?.first?.message == "不能为空")
    }

    @Test func unauthorizedKeepsProblem() async {
        let fixture = HTTPFixture { _ in json(401, problem(401, code: "invalid_token", detail: "令牌已撤销")) }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.me()
            Issue.record("Expected unauthorized")
        } catch APIError.unauthorized(let details) {
            #expect(details?.code == "invalid_token")
            #expect(details?.requestId == "req_1")
        } catch { Issue.record(error) }
        #expect(fixture.requests.count == 1)
    }

    @Test(arguments: [(422, "invalid_subscription_ids"), (409, "idempotency_conflict")])
    func serverCodesArePreserved(status: Int, code: String) async {
        let fixture = HTTPFixture { _ in json(status, problem(status, code: code, detail: "请求失败")) }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.me()
            Issue.record("Expected server error")
        } catch let error as APIError {
            guard case .server(let received, let details) = error else {
                Issue.record("Expected server error, got \(error)"); return
            }
            #expect(received == status)
            #expect(error.code == code)
            #expect(details?.detail == "请求失败")
        } catch { Issue.record(error) }
    }

    @Test(arguments: ["seconds", "HTTP-date"])
    func rateLimitIncludesRetryAfter(_ format: String) async {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        let header = format == "seconds" ? "120" : formatter.string(from: Date().addingTimeInterval(120))
        let fixture = HTTPFixture { _ in
            json(429, problem(429, code: "rate_limited", detail: "稍后再试"), headers: ["Retry-After": header])
        }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.me()
            Issue.record("Expected rateLimited")
        } catch APIError.rateLimited(let retryAfter, let details) {
            if let delay = retryAfter {
                #expect(delay > 110 && delay <= 120)
                if format == "seconds" { #expect(delay == 120) }
            } else { Issue.record("Missing Retry-After") }
            #expect(details?.code == "rate_limited")
        } catch { Issue.record(error) }
        #expect(fixture.requests.count == 1)
    }

    @Test func retryAfterDateUsesTheSuppliedClock() {
        let now = Date(timeIntervalSince1970: 1_793_606_400)
        #expect(APIError.parseRetryAfter("Mon, 02 Nov 2026 08:01:30 GMT", now: now) == 90)
        #expect(APIError.parseRetryAfter("Mon, 02 Nov 2026 07:59:00 GMT", now: now) == 0)
        #expect(APIError.parseRetryAfter("invalid", now: now) == nil)
    }

    @Test func nonJSONErrorKeepsHTTPStatus() async {
        let fixture = HTTPFixture { _ in (502, ["Content-Type": "text/html"], Data("<h1>Bad gateway</h1>".utf8)) }
        defer { fixture.close() }
        await #expect(throws: APIError.server(status: 502, nil)) { try await fixture.client.me() }
        #expect(fixture.requests.count == 1)
    }
}
