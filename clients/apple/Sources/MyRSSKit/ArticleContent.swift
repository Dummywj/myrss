import Foundation

/// A display hint based only on the body and summary supplied by the server.
public enum ArticleContent {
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
