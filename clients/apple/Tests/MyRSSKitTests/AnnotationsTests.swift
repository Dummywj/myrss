import Foundation
import Testing
@testable import MyRSSKit

@Suite("Chinese annotations")
struct AnnotationsTests {
    @Test func offsetsAndFallbackUseUnicodeCharacters() {
        let text = "中文😀第一段Haiku 总结重复第二段重复"
        #expect(AnnotationAnchor(quote: "😀", start: 2, end: 3).resolve(in: text) == 2..<3)
        #expect(AnnotationAnchor(quote: "重复", prefix: "第二段", start: 0, end: 2).resolve(in: text) == 19..<21)
        #expect(AnnotationAnchor(quote: "重复", start: -1, end: 1).resolve(in: text) == nil)
        #expect(AnnotationAnchor(quote: "不存在", start: 0, end: 3).resolve(in: text) == nil)
        #expect(AnnotationAnchor(quote: "Haiku 总结", start: 6, end: 14).resolve(in: text) == 6..<14)
    }

    static let item = #"{"id":"n1","article_id":"a1","article_title":"中文标题","style":"highlight","note":"笔记","anchor":{"quote":"正文","prefix":"","suffix":"","start":0,"end":2},"orphaned":false,"created_at":"2026-11-09T01:00:00Z","updated_at":"2026-11-09T01:00:00Z"}"#

    @Test func endpointEncodingAndDecoding() async throws {
        let fixture = HTTPFixture { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
            switch request.httpMethod {
            case "GET":
                #expect(request.url?.path == "/api/v1/annotations")
                #expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?.contains(.init(name: "article_id", value: "a1")) == true)
                return json(200, "{\"items\":[\(Self.item)],\"next_cursor\":null}")
            case "POST":
                #expect(request.url?.path == "/api/v1/articles/a1/annotations")
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                #expect(body["style"] as? String == "underline")
                #expect((body["anchor"] as? [String: Any])?["quote"] as? String == "正文")
                return json(201, Self.item)
            case "PATCH":
                let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                #expect(body["note"] is NSNull)
                #expect(body["anchor"] == nil)
                return json(200, Self.item)
            default: return (204, [:], Data())
            }
        }
        defer { fixture.close() }
        let page = try await fixture.client.annotations(articleID: "a1")
        #expect(page.items.first?.articleTitle == "中文标题")
        let created = try await fixture.client.createAnnotation(articleID: "a1", value: .init(style: .underline, note: "笔记", anchor: .init(quote: "正文", start: 0, end: 2)))
        _ = try await fixture.client.updateAnnotation(id: created.id, style: .highlight, note: nil)
        try await fixture.client.deleteAnnotation(id: created.id)
        #expect(fixture.requests.count == 4)
    }

    @Test @MainActor func panelKeepsItemsAfterFailedSaveAndIncludesOrphans() async throws {
        let fixture = HTTPFixture { request in
            if request.httpMethod == "GET" {
                let older = Self.item.replacingOccurrences(of: "n1", with: "n2").replacingOccurrences(of: "01:00:00", with: "00:00:00").replacingOccurrences(of: "false", with: "true")
                return json(200, "{\"items\":[\(older),\(Self.item)],\"next_cursor\":null}")
            }
            return json(503, problem(503, code: "unavailable", detail: "offline"))
        }
        defer { fixture.close() }
        let model = AnnotationsModel(client: fixture.client)
        await model.load(articleID: "a1")
        #expect(model.items.map(\.id) == ["n1", "n2"])
        #expect(model.items.last?.orphaned == true)
        let result = await model.save(articleID: "a1", id: nil, style: .highlight, note: "must retain draft", anchor: .init(quote: "正文", start: 0, end: 2))
        #expect(!result)
        #expect(model.items.count == 2)
        #expect(model.message?.contains("草稿已保留") == true)
    }
}
