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
        return stripHeading(value.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static func stripHeading(_ value: String) -> String {
        for heading in ["页面摘要（非完整正文）", "视频简介", "文章简介"] where value.hasPrefix(heading) {
            return String(value.dropFirst(heading.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return value
    }

    /// The summary, shown above the body only when it adds something the body does not already say.
    /// Redundancy is judged on the original summary and body; `summary` (e.g. the Chinese translation) is what is shown.
    public static func lead(_ detail: ArticleDetail, summary: String? = nil) -> String? {
        guard let original = cleanSummary(detail.article.summary) else { return nil }
        let normalizedSummary = normalize(original)
        let html = ArticlePresentation.readerHTML(detail: detail)
        let body = normalize(html.map(plainText) ?? detail.contentText ?? "")
        guard !body.isEmpty, !body.contains(normalizedSummary), !normalizedSummary.contains(body) else { return nil }
        guard let summary else { return original }
        return cleanSummary(summary) ?? original
    }

    private static func cleanSummary(_ text: String) -> String? {
        var summary = stripHeading(plainText(text).trimmingCharacters(in: .whitespacesAndNewlines))
        while summary.hasSuffix("…") || summary.hasSuffix("...") {
            summary = String(summary.dropLast(summary.hasSuffix("…") ? 1 : 3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return normalize(summary).isEmpty ? nil : summary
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
    /// Orders by publication time, falling back to the server's first-seen time.
    public static func readingOrder(_ lhs: Article, _ rhs: Article) -> Bool {
        let left = lhs.publishedAt ?? lhs.firstSeenAt
        let right = rhs.publishedAt ?? rhs.firstSeenAt
        if left != right { return left > right }
        return lhs.id < rhs.id
    }
}
