import Foundation
import Testing
@testable import MyRSSKit

@Suite("URLSession API behavior")
struct APIClientTests {
    @Test func resourceDeadlineCancelsHungAttemptAndRetriesRead() async throws {
        let gate = ArticleRequestGate()
        let reads = RequestCounter()
        let fixture = ArticleHTTPFixture { _ in
            if reads.next() == 1 { await gate.wait() }
            return json(200, articlePage([]))
        }
        defer { fixture.close() }
        let client = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session,
                               maxNetworkRetries: 1, retryBaseDelay: .zero)
        var request = APIRequest(.get, "/api/v1/articles")
        request.resourceTimeout = .milliseconds(150)
        do {
            let response = try await client.send(request)
            #expect(response.http.statusCode == 200)
            #expect(fixture.requests.count == 2)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
    }

    @Test func imagesUseAuthenticatedProxyAndConnectionCache() async throws {
        let fixture = HTTPFixture { request in
            #expect(request.url?.path == "/api/v1/images/proxy")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            #expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.first?.value == "https://pic.zhimg.com/a.png?x=1&y=2")
            return (200, ["Content-Type": "image/png"], Data([1, 2, 3]))
        }
        defer { fixture.close() }
        let first = try await fixture.client.imageData(for: "https://pic.zhimg.com/a.png?x=1&y=2")
        let cached = try await fixture.client.imageData(for: "https://pic.zhimg.com/a.png?x=1&y=2")
        #expect(first.0 == cached.0)
        #expect(first.1 == "image/png")
        #expect(fixture.requests.count == 1)
    }

    @Test func ordinaryImagesNeverReceiveTokenAndProxyHostMatchingIsExact() async throws {
        let fixture = HTTPFixture { request in
            #expect(request.url?.host == "news.test")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            return (200, ["Content-Type": "image/jpeg"], Data([1]))
        }
        defer { fixture.close() }
        _ = try await fixture.client.imageData(for: "https://news.test/cover.jpg")
        #expect(APIClient.needsImageProxy(URL(string: "https://i0.hdslb.com/a")!))
        #expect(!APIClient.needsImageProxy(URL(string: "https://zhimg.com.evil.test/a")!))
        #expect(!APIClient.needsImageProxy(URL(string: "http://pic.zhimg.com/a")!))
    }

    @Test func serverLocalizedImagesAreFetchedWithToken() async throws {
        let fixture = HTTPFixture { request in
            #expect(request.url?.host == "rss.test")
            #expect(request.url?.path == "/api/v1/images/abc.png")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            return (200, ["Content-Type": "image/png"], Data([9]))
        }
        defer { fixture.close() }
        _ = try await fixture.client.imageData(for: "/api/v1/images/abc.png")
        _ = try await fixture.client.imageData(for: "https://rss.test/api/v1/images/abc.png")
        #expect(fixture.requests.count == 2)
    }

    @Test func legacyHdslbUsesProxyAndExternalIsDirect() async throws {
        let fixture = HTTPFixture { request in
            if request.url?.host == "rss.test" {
                #expect(request.url?.path == "/api/v1/images/proxy")
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            } else {
                #expect(["https://img.test/a.jpg", "https://other.test/api/v1/images/abc.png"].contains(request.url?.absoluteString))
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            }
            return (200, ["Content-Type": "image/jpeg"], Data([1]))
        }
        defer { fixture.close() }
        _ = try await fixture.client.imageData(for: "https://i0.hdslb.com/a.jpg")
        _ = try await fixture.client.imageData(for: "https://img.test/a.jpg")
        _ = try await fixture.client.imageData(for: "https://other.test/api/v1/images/abc.png")
        #expect(fixture.requests.count == 3)
        #expect(fixture.requests.last?.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test func authenticatedAndHealthRequests() async throws {
        let fixture = HTTPFixture { request in
            switch request.url?.path {
            case "/health/live", "/health/ready": return json(200, #"{"status":"ok"}"#)
            case "/api/v1/me": return json(200, #"{"id":"opaque:user/1"}"#)
            default: throw URLError(.badURL)
            }
        }
        defer { fixture.close() }
        let report = try await fixture.client.checkConnection()
        #expect(report == ConnectionReport(live: true, ready: true, userId: "opaque:user/1"))
        #expect(fixture.requests.map { $0.url?.path } == ["/health/live", "/health/ready", "/api/v1/me"])
        #expect(fixture.requests.prefix(2).allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
        #expect(fixture.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
    }

    @Test func keyedPostRetriesWithTheSameKeyAndBody() async throws {
        let attempts = RequestCounter()
        let fixture = HTTPFixture { _ in
            if attempts.next() == 1 { throw URLError(.networkConnectionLost) }
            return json(202, #"{"id":"job-test","type":"opml_import","status":"queued","poll_after_seconds":2}"#)
        }
        defer { fixture.close() }
        let key = IdempotencyKey.make()
        let request = APIRequest(.post, "/api/v1/imports/opml", body: Data("{}".utf8),
                                 contentType: "application/json", idempotencyKey: key)
        let job: JobRef = try await fixture.client.send(request)
        #expect(job.id == "job-test")
        #expect(fixture.requests.count == 2)
        #expect(fixture.requests.allSatisfy { $0.httpMethod == "POST" })
        #expect(fixture.requests.allSatisfy { $0.value(forHTTPHeaderField: "Idempotency-Key") == key })
        #expect(fixture.requests.allSatisfy { $0.httpBody == Data("{}".utf8) })
        #expect(IdempotencyKey.make() != key)
    }

    @Test func unkeyedPostDoesNotRetry() async {
        let fixture = HTTPFixture { _ in throw URLError(.networkConnectionLost) }
        defer { fixture.close() }
        await #expect(throws: APIError.offline) {
            let _: APIResponse = try await fixture.client.send(APIRequest(.post, "/api/v1/imports/opml"))
        }
        #expect(fixture.requests.count == 1)
        #expect(fixture.requests.first?.value(forHTTPHeaderField: "Idempotency-Key") == nil)
    }

    @Test(arguments: [URLError.Code.timedOut, .networkConnectionLost])
    func getRetriesAfterNetworkFailure(code: URLError.Code) async throws {
        let attempts = RequestCounter()
        let fixture = HTTPFixture { _ in
            if attempts.next() == 1 { throw URLError(code) }
            return json(200, #"{"id":"user-test"}"#)
        }
        defer { fixture.close() }
        let me = try await fixture.client.me()
        #expect(me.id == "user-test")
        #expect(fixture.requests.count == 2)
    }

    @Test func permanentTransportErrorDoesNotRetry() async {
        let fixture = HTTPFixture { _ in throw URLError(.serverCertificateUntrusted) }
        defer { fixture.close() }
        await #expect(throws: APIError.self) { try await fixture.client.me() }
        #expect(fixture.requests.count == 1)
    }

    @Test func retriesStopAtConfiguredLimit() async {
        let fixture = HTTPFixture { _ in throw URLError(.timedOut) }
        defer { fixture.close() }
        await #expect(throws: APIError.timedOut) { try await fixture.client.me() }
        #expect(fixture.requests.count == 2)
    }

    @Test func http500DoesNotRetry() async {
        let fixture = HTTPFixture { _ in json(500, problem(500, code: "internal_error", detail: "暂不可用")) }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.me()
            Issue.record("Expected HTTP 500")
        } catch let error as APIError {
            #expect(error.status == 500)
            #expect(error.code == "internal_error")
        } catch { Issue.record(error) }
        #expect(fixture.requests.count == 1)
    }

    @Test func urlSessionCancellationIsMapped() async {
        let fixture = HTTPFixture { _ in throw URLError(.cancelled) }
        defer { fixture.close() }
        await #expect(throws: APIError.cancelled) { try await fixture.client.me() }
        #expect(fixture.requests.count == 1)
    }

    @Test func alreadyCancelledTaskMakesNoRequest() async {
        let fixture = HTTPFixture { _ in json(200, #"{"id":"user-test"}"#) }
        defer { fixture.close() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await #expect(throws: APIError.cancelled) { try await fixture.client.me() }
        }
        _ = await task.value
        #expect(fixture.requests.isEmpty)
    }

    @Test func cancellationStopsRetryBackoff() async {
        let (started, signal) = AsyncStream.makeStream(of: Void.self)
        let fixture = HTTPFixture(retryBaseDelay: .seconds(30)) { _ in
            signal.yield(())
            throw URLError(.timedOut)
        }
        defer { signal.finish(); fixture.close() }
        let task = Task {
            await #expect(throws: APIError.cancelled) { try await fixture.client.me() }
        }
        for await _ in started { break }
        task.cancel()
        _ = await task.value
        #expect(fixture.requests.count == 1)
    }

    @Test(arguments: [URLError.Code.networkConnectionLost, .timedOut, .cannotConnectToHost])
    func imageFetchRetriesTransientNetworkErrorAndSucceeds(code: URLError.Code) async throws {
        let attempts = RequestCounter()
        let bytes = Data([0x89, 0x50, 0x4E, 0x47])
        let fixture = HTTPFixture { _ in
            if attempts.next() == 1 { throw URLError(code) }
            return (200, ["Content-Type": "image/png"], bytes)
        }
        defer { fixture.close() }
        let (data, mime) = try await fixture.client.imageData(for: "https://covers.test/retry-\(UUID().uuidString).png")
        #expect(data == bytes)
        #expect(mime == "image/png")
        #expect(fixture.requests.count == 2)
    }

    @Test func imageFetchDoesNotRetryHTTP404() async {
        let fixture = HTTPFixture { _ in json(404, problem(404, code: "not_found", detail: "missing")) }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.imageData(for: "https://covers.test/missing-\(UUID().uuidString).png")
            Issue.record("Expected HTTP 404")
        } catch let error as APIError {
            #expect(error.status == 404)
        } catch {
            Issue.record(error)
        }
        #expect(fixture.requests.count == 1)
    }

    @Test func imageFetchDoesNotRetryCancellation() async {
        let fixture = HTTPFixture { _ in throw URLError(.cancelled) }
        defer { fixture.close() }
        await #expect(throws: APIError.cancelled) {
            _ = try await fixture.client.imageData(for: "https://covers.test/cancel-\(UUID().uuidString).png")
        }
        #expect(fixture.requests.count == 1)

        let cancelledTaskFixture = HTTPFixture { _ in (200, ["Content-Type": "image/png"], Data([1, 2, 3])) }
        defer { cancelledTaskFixture.close() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await cancelledTaskFixture.client.imageData(for: "https://covers.test/precancel-\(UUID().uuidString).png")
                Issue.record("Expected cancellation error")
            } catch is CancellationError {
            } catch let error as APIError {
                #expect(error == .cancelled)
            } catch {
                Issue.record(error)
            }
        }
        await task.value
        #expect(cancelledTaskFixture.requests.isEmpty)
    }

    @Test func imageFetchDoesNotRetryInvalidMimeType() async {
        let fixture = HTTPFixture { _ in (200, ["Content-Type": "text/html"], Data("<html></html>".utf8)) }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.imageData(for: "https://covers.test/html-\(UUID().uuidString).png")
            Issue.record("Expected invalid image response")
        } catch let error as APIError {
            if case .transport(let message) = error {
                #expect(message.contains("text/html"))
            } else {
                Issue.record("Unexpected error: \(error)")
            }
        } catch {
            Issue.record(error)
        }
        #expect(fixture.requests.count == 1)
    }

    @Test func imageStorePostsNotificationAndHitsCanonicalMemoryCache() async throws {
        let bytes = Data([1, 2, 3, 4])
        let fixture = HTTPFixture { _ in (200, ["Content-Type": "image/png"], bytes) }
        defer { fixture.close() }
        let canonical = "/api/v1/images/notify-\(UUID().uuidString).png"
        let thumbnail = "\(canonical)?w=240"

        var observer: NSObjectProtocol?
        defer { if let observer { NotificationCenter.default.removeObserver(observer) } }
        let notified = AsyncStream<String> { continuation in
            observer = NotificationCenter.default.addObserver(
                forName: APIClient.didStoreImageNotification,
                object: fixture.client,
                queue: nil
            ) { notification in
                if let value = notification.userInfo?[APIClient.storedImageCanonicalKey] as? String {
                    continuation.yield(value)
                }
            }
        }

        _ = try await fixture.client.imageData(for: canonical)
        var observedCanonical: String?
        for await value in notified {
            observedCanonical = value
            break
        }
        #expect(observedCanonical == canonical)
        let cached = await fixture.client.cachedImageData(for: thumbnail)
        #expect(cached?.0 == bytes)
        #expect(cached?.1 == "image/png")
        #expect(fixture.requests.count == 1)
    }
}
