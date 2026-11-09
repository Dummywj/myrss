import Foundation
import Observation

public enum AnnotationStyle: String, Codable, Sendable, CaseIterable { case underline, highlight }

/// Offsets use Unicode scalar (server character) counts, not UTF-16 or Swift grapheme counts.
public struct AnnotationAnchor: Codable, Sendable, Equatable, Hashable {
    public var quote: String
    public var prefix: String
    public var suffix: String
    public var start: Int
    public var end: Int

    public init(quote: String, prefix: String = "", suffix: String = "", start: Int, end: Int) {
        self.quote = quote; self.prefix = prefix; self.suffix = suffix; self.start = start; self.end = end
    }

    public func resolve(in text: String) -> Range<Int>? {
        let text = Array(text.unicodeScalars), quote = Array(quote.unicodeScalars)
        guard !quote.isEmpty else { return nil }
        if start >= 0, end <= text.count, end > start, Array(text[start..<end]) == quote { return start..<end }
        guard quote.count <= text.count else { return nil }
        let prefix = Array(prefix.unicodeScalars), suffix = Array(suffix.unicodeScalars)
        let matches = (0...(text.count - quote.count)).filter { index in
            guard Array(text[index..<(index + quote.count)]) == quote else { return false }
            return (prefix.isEmpty || Array(text[max(0, index - prefix.count)..<index]) == prefix)
                && (suffix.isEmpty || Array(text[(index + quote.count)..<min(text.count, index + quote.count + suffix.count)]) == suffix)
        }
        // Ambiguous quotes must never mark an arbitrary passage.
        guard matches.count == 1, let index = matches.first else { return nil }
        return index..<(index + quote.count)
    }
}

public struct Annotation: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var articleID: String
    public var articleTitle: String
    public var style: AnnotationStyle
    public var note: String?
    public var anchor: AnnotationAnchor
    public var orphaned: Bool
    public var createdAt: Date
    public var updatedAt: Date
    enum CodingKeys: String, CodingKey {
        case id, articleID = "article_id", articleTitle = "article_title", style, note, anchor, orphaned
        case createdAt = "created_at", updatedAt = "updated_at"
    }
}

public struct AnnotationWrite: Encodable, Sendable {
    public var style: AnnotationStyle
    public var note: String?
    public var anchor: AnnotationAnchor
    public init(style: AnnotationStyle, note: String?, anchor: AnnotationAnchor) {
        self.style = style; self.note = note; self.anchor = anchor
    }
}

extension APIClient {
    public func annotations(articleID: String? = nil, cursor: String? = nil) async throws -> Page<Annotation> {
        try await send(APIRequest(.get, "/api/v1/annotations", query: [
            URLQueryItem(name: "article_id", value: articleID), URLQueryItem(name: "cursor", value: cursor),
            URLQueryItem(name: "limit", value: "200")].filter { $0.value != nil }))
    }
    public func createAnnotation(articleID: String, value: AnnotationWrite) async throws -> Annotation {
        try await send(APIRequest.json(.post, "/api/v1/articles/\(articleID)/annotations", body: value))
    }
    public func updateAnnotation(id: String, style: AnnotationStyle, note: String?) async throws -> Annotation {
        struct Patch: Encodable {
            let style: AnnotationStyle; let note: String?
            func encode(to encoder: Encoder) throws {
                enum Keys: String, CodingKey { case style, note }
                var c = encoder.container(keyedBy: Keys.self)
                try c.encode(style, forKey: .style)
                if let note { try c.encode(note, forKey: .note) } else { try c.encodeNil(forKey: .note) }
            }
        }
        return try await send(APIRequest.json(.patch, "/api/v1/annotations/\(id)", body: Patch(style: style, note: note)))
    }
    public func deleteAnnotation(id: String) async throws { _ = try await send(APIRequest(.delete, "/api/v1/annotations/\(id)")) }
}

@MainActor @Observable
public final class AnnotationsModel {
    public private(set) var items: [Annotation] = []
    public private(set) var message: String?
    public private(set) var isLoading = false
    public private(set) var nextCursor: String?
    public private(set) var articleID: String?
    private let client: APIClient
    private var generation = 0
    public init(client: APIClient) { self.client = client }

    public func load(articleID: String? = nil) async {
        generation += 1
        let current = generation
        self.articleID = articleID; nextCursor = nil; isLoading = true; message = nil
        do {
            let page = try await client.annotations(articleID: articleID)
            guard current == generation else { return }
            items = page.items.sorted { $0.createdAt > $1.createdAt }; nextCursor = page.nextCursor
        } catch { if current == generation { message = error.localizedDescription } }
        if current == generation { isLoading = false }
    }
    public func loadMore() async {
        guard let cursor = nextCursor, !isLoading else { return }
        let current = generation
        isLoading = true
        do {
            let page = try await client.annotations(articleID: articleID, cursor: cursor)
            guard current == generation else { return }
            let ids = Set(items.map(\.id))
            items += page.items.filter { !ids.contains($0.id) }
            items.sort { $0.createdAt > $1.createdAt }; nextCursor = page.nextCursor; message = nil
        } catch { if current == generation { message = error.localizedDescription } }
        if current == generation { isLoading = false }
    }
    public func save(articleID: String, id: String?, style: AnnotationStyle, note: String?, anchor: AnnotationAnchor) async -> Bool {
        do {
            let saved: Annotation
            if let id { saved = try await client.updateAnnotation(id: id, style: style, note: note) }
            else { saved = try await client.createAnnotation(articleID: articleID, value: .init(style: style, note: note, anchor: anchor)) }
            items.removeAll { $0.id == saved.id }; items.append(saved); items.sort { $0.createdAt > $1.createdAt }
            message = nil; return true
        } catch { message = "保存失败，草稿已保留：\(error.localizedDescription)"; return false }
    }
    public func delete(_ item: Annotation) async -> Bool {
        do { try await client.deleteAnnotation(id: item.id); items.removeAll { $0.id == item.id }; message = nil; return true }
        catch { message = error.localizedDescription; return false }
    }
}
