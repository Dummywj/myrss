import Foundation

/// Progressive image URLs: a small variant first, then one sized for the pane. The server resizes with
/// `?w=<px>` on `/api/v1/images/...`; a server that ignores it simply returns the original both times.
public enum ImageVariants {
    public static let placeholderWidth = 480
    public static let maxWidth = 2400
    static let bucket = 160

    public static var precacheWidth: Int {
        #if os(macOS)
        return 1600
        #else
        return 960
        #endif
    }

    public static func width(of source: String) -> Int? {
        URLComponents(string: source)?.queryItems?.first(where: { $0.name == "w" }).flatMap { Int($0.value ?? "") }
    }

    public static func precacheURL(for canonical: String) -> String {
        guard ArticleHTML.isServerImagePath(canonical) || URL(string: canonical).map({ $0.path.contains(ArticleHTML.serverImagePrefix) }) == true else { return canonical }
        return url(canonical, width: precacheWidth)
    }

    public static func extractImageSources(from detail: ArticleDetail, baseURL: URL?) -> [String] {
        let html = [detail.contentHtmlZh, detail.contentHtml, detail.article.contentHtml].compactMap { $0 }.joined(separator: "\n")
        var sources: [String] = []
        if let cover = detail.article.coverImageURL { sources.append(cover) }
        let tags = try! NSRegularExpression(pattern: #"(?is)<img\b[^>]*>"#)
        let attributes = try! NSRegularExpression(pattern: #"(?is)\s+(?:data-src|data-original|src)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))"#)
        for match in tags.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range, in: html) else { continue }
            let tag = String(html[range])
            for attribute in attributes.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
                let value = (1...3).lazy.compactMap { Range(attribute.range(at: $0), in: tag) }.first
                if let value { sources.append(String(tag[value])) }
            }
        }
        return canonicalize(sources, baseURL: baseURL)
    }

    private static func canonicalize(_ values: [String], baseURL: URL?) -> [String] {
        var result: [String] = []; var seen = Set<String>()
        for raw in values {
            let value = raw.replacingOccurrences(of: "&amp;", with: "&").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let resolved: String
            if ArticleHTML.isServerImagePath(value) { resolved = value }
            else if let url = URL(string: value, relativeTo: baseURL)?.absoluteURL, ArticleHTML.browserURL(url.absoluteString) != nil { resolved = url.absoluteString }
            else { continue }
            let canonical = original(resolved)
            if seen.insert(canonical).inserted { result.append(canonical) }
        }
        return result
    }

    /// Width to request for the final image: twice the pane (for retina), rounded up to a bucket so
    /// resizing the window reuses cached variants, and never above the original when known.
    public static func finalWidth(paneWidth: Double, originalWidth: Double? = nil) -> Int {
        let wanted = paneWidth.isFinite && paneWidth > 0 ? paneWidth * 2 : Double(maxWidth)
        var width = min(Double(maxWidth), (wanted / Double(bucket)).rounded(.up) * Double(bucket))
        if let originalWidth, originalWidth.isFinite, originalWidth > 0 { width = min(width, originalWidth) }
        return max(1, Int(width))
    }

    /// `source` with `w` set, for server-localized images only; other sources are returned as they are.
    public static func url(_ source: String, width: Int) -> String {
        let path = source.components(separatedBy: "?").first ?? source
        let isServer: Bool = {
            if ArticleHTML.isServerImagePath(path) { return true }
            guard let url = URL(string: path), url.host != nil else { return false }
            return url.path.contains(ArticleHTML.serverImagePrefix)
        }()
        guard isServer, var components = URLComponents(string: source) else { return source }
        var items = (components.queryItems ?? []).filter { $0.name != "w" }
        items.append(URLQueryItem(name: "w", value: String(width)))
        components.queryItems = items
        return components.string ?? source
    }

    /// The same image without a width request, used when a server rejects `w`.
    public static func original(_ source: String) -> String {
        guard var components = URLComponents(string: source), components.queryItems?.contains(where: { $0.name == "w" }) == true else { return source }
        components.queryItems = components.queryItems?.filter { $0.name != "w" }
        if components.queryItems?.isEmpty == true { components.queryItems = nil }
        return components.string ?? source
    }
}
