import Foundation
import Testing
@testable import MyRSSKit

@Suite("OPML multipart and keyed endpoints")
struct MultipartTests {
    @Test func multipartUsesCRLFAndEscapesHeaderDelimiters() throws {
        let data = Data("<opml/>".utf8)
        let part = try OPMLMultipart(data: data, filename: "a\"\r\nb\\.opml")
        let text = String(data: part.body, encoding: .utf8)!
        let expected = "--\(part.boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a%22%0D%0Ab%5C.opml\"\r\nContent-Type: application/xml\r\n\r\n<opml/>\r\n--\(part.boundary)--\r\n"
        #expect(text == expected)
        #expect(part.contentType == "multipart/form-data; boundary=\(part.boundary)")
        #expect(try OPMLMultipart(data: data, filename: "a.opml").boundary != part.boundary)
    }

    @Test func fileReaderReturnsContentsAndEnforcesLimit() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("myrss-test-\(UUID().uuidString).opml")
        defer { try? FileManager.default.removeItem(at: url) }
        let contents = Data(repeating: 65, count: OPMLMultipart.maximumFileSize)
        try contents.write(to: url)
        #expect(try OPMLMultipart.readFile(at: url) == contents)
        #expect(try OPMLMultipart(data: contents, filename: "max.opml").body.count > contents.count)
        try (contents + Data([65])).write(to: url)
        #expect(throws: OPMLFileError.tooLarge) { try OPMLMultipart.readFile(at: url) }
    }

    @Test func oversizedImportNeverSendsARequest() async {
        let fixture = HTTPFixture { _ in Issue.record("Oversized data must stay local"); return json(500, "{}") }
        defer { fixture.close() }
        do {
            _ = try await fixture.client.importOPML(data: Data(repeating: 0, count: OPMLMultipart.maximumFileSize + 1),
                                                   filename: "large.opml", idempotencyKey: "test-key")
            Issue.record("Expected local size rejection")
        } catch {
            #expect(error is OPMLFileError)
            #expect(error.localizedDescription.contains("5 MiB"))
        }
        #expect(fixture.requests.isEmpty)
    }

    @Test func importRetriesSameMultipartAndKey() async throws {
        let attempts = RequestCounter()
        let fixture = HTTPFixture { _ in
            if attempts.next() == 1 { throw URLError(.networkConnectionLost) }
            return json(202, #"{"id":"import-1","type":"opml_import","status":"queued","poll_after_seconds":2}"#)
        }
        defer { fixture.close() }
        _ = try await fixture.client.importOPML(data: Data("<opml/>".utf8), filename: "test.opml", idempotencyKey: "import-test-key")
        #expect(fixture.requests.count == 2)
        #expect(fixture.requests.allSatisfy { $0.value(forHTTPHeaderField: "Idempotency-Key") == "import-test-key" })
        #expect(fixture.requests[0].httpBody == fixture.requests[1].httpBody)
        #expect(fixture.requests[0].value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
    }

    @Test func allAndSpecificRefreshBodies() async throws {
        let fixture = HTTPFixture { _ in json(202, #"{"id":"refresh-1","type":"refresh","status":"queued","poll_after_seconds":2}"#) }
        defer { fixture.close() }
        _ = try await fixture.client.createRefreshJob(idempotencyKey: "all-key")
        _ = try await fixture.client.createRefreshJob(subscriptionIds: ["sub-1"], idempotencyKey: "specific-key")
        #expect(fixture.requests.map { String(data: $0.httpBody!, encoding: .utf8)! } == ["{}", #"{"subscription_ids":["sub-1"]}"#])
        #expect(fixture.requests.map { $0.value(forHTTPHeaderField: "Idempotency-Key") } == ["all-key", "specific-key"])
    }
}
