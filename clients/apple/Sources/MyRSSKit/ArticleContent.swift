import Foundation

/// A display hint based only on the body and summary supplied by the server.
public enum ArticleContent {
    public enum Introduction: Sendable {
        case video, article

        public var title: String { self == .video ? "视频简介" : "文章简介" }
    }

    public static func introduction(for rawURL: String?) -> Introduction? {
        guard let host = ArticleHTML.browserURL(rawURL)?.host?.lowercased() else { return nil }
        if host == "bilibili.com" || host.hasSuffix(".bilibili.com") { return .video }
        if host == "zhihu.com" || host.hasSuffix(".zhihu.com") { return .article }
        return nil
    }

    public static func introductionText(_ detail: ArticleDetail) -> String {
        let value = detail.contentText ?? detail.article.summary
        var text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        for heading in ["页面摘要（非完整正文）", "视频简介", "文章简介"] where text.hasPrefix(heading) {
            text = String(text.dropFirst(heading.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        return text
    }

    public static func isSummaryOnly(contentHtml: String?, contentText: String?, summary: String) -> Bool {
        let hasHTML = contentHtml?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let body = hasHTML ? plainText(contentHtml ?? "") : (contentText ?? "")
        let normalizedBody = normalize(body)
        guard !normalizedBody.isEmpty else { return false }
        let normalizedSummary = normalize(plainText(summary))
        if !normalizedSummary.isEmpty {
            if normalizedBody == normalizedSummary { return true }
            if !hasHTML, normalizedSummary.contains(normalizedBody) { return true }
        }
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count <= 500 && (trimmed.hasSuffix("...") || trimmed.hasSuffix("…"))
    }

    private static func normalize(_ text: String) -> String {
        text.filter { !$0.isWhitespace }
    }

    private static func plainText(_ html: String) -> String {
        let withoutScripts = html.replacingOccurrences(of: #"(?is)<(script|style)\b[^>]*>.*?</\1\s*>"#,
                                                       with: "", options: .regularExpression)
        var text = withoutScripts.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        // Decode entities for comparison only; HTML rendering continues to use the original body.
        let entities = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": " ", "hellip": "…",
                        "ndash": "–", "mdash": "—", "rsquo": "’", "lsquo": "‘", "rdquo": "”", "ldquo": "“"]
        let pattern = try! NSRegularExpression(pattern: #"&(#x[0-9a-fA-F]+|#[0-9]+|[a-zA-Z]+);"#)
        for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: text), let nameRange = Range(match.range(at: 1), in: text) else { continue }
            let name = String(text[nameRange])
            let number = name.hasPrefix("#x") ? UInt32(name.dropFirst(2), radix: 16)
                : (name.hasPrefix("#") ? UInt32(name.dropFirst()) : nil)
            let replacement = number.flatMap(UnicodeScalar.init).map(String.init) ?? entities[name]
            if let replacement { text.replaceSubrange(range, with: replacement) }
        }
        return text
    }
}

extension Article {
    /// Matches the server's unread-first publication order. Unknown publication
    /// dates remain unknown and sort after dated items in the same read group.
    public static func readingOrder(_ lhs: Article, _ rhs: Article) -> Bool {
        if lhs.isRead != rhs.isRead { return !lhs.isRead }
        if lhs.publishedAt != rhs.publishedAt {
            guard let left = lhs.publishedAt else { return false }
            guard let right = rhs.publishedAt else { return true }
            return left > right
        }
        return lhs.id < rhs.id
    }
}
