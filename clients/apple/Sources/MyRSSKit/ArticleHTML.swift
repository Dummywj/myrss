import Foundation

public enum ArticleNavigationDecision: Equatable, Sendable {
    case allowInitialDocument
    case openInBrowser
    case cancel
}

public enum ArticleHTML {
    public static func firstImageURL(in html: String?) -> String? {
        guard let html else { return nil }
        let pattern = #"(?is)<img\b[^>]*?\bsrc\s*=\s*(['\"])(.*?)\1"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range(at: 2), in: html),
                  let url = browserURL(String(html[range]).replacingOccurrences(of: "&amp;", with: "&")) else { continue }
            return url.absoluteString
        }
        return nil
    }

    /// Replace image sources with an inert local scheme handled by the authenticated native loader.
    public static func proxyImages(in html: String, baseURL: URL? = nil) -> String {
        guard let tags = try? NSRegularExpression(pattern: "(?is)<img\\b[^>]*>") else { return html }
        var result = html
        for match in tags.matches(in: html, range: NSRange(html.startIndex..., in: html)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            var tag = String(result[range])
            let attr = try! NSRegularExpression(pattern: #"(?is)\s+(src|data-src|data-original|srcset|loading)\s*=\s*(['"])(.*?)\2"#)
            let attributes = attr.matches(in: tag, range: NSRange(tag.startIndex..., in: tag))
            var source: String?
            for name in ["data-src", "data-original", "src"] {
                if let item = attributes.first(where: { Range($0.range(at: 1), in: tag).map { tag[$0].lowercased() == name } ?? false }),
                   let value = Range(item.range(at: 3), in: tag) { source = String(tag[value]); break }
            }
            guard let source, let url = URL(string: source.replacingOccurrences(of: "&amp;", with: "&"), relativeTo: baseURL)?.absoluteURL,
                  browserURL(url.absoluteString) != nil else { continue }
            tag = attr.stringByReplacingMatches(in: tag, range: NSRange(tag.startIndex..., in: tag), withTemplate: "")
            var proxy = URLComponents(); proxy.scheme = "myrss-image"; proxy.host = "proxy"
            proxy.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
            tag.insert(contentsOf: " loading=\"lazy\" src=\"\(proxy.url!.absoluteString.replacingOccurrences(of: "&", with: "&amp;"))\"", at: tag.index(tag.startIndex, offsetBy: 4))
            result.replaceSubrange(range, with: tag)
        }
        return result
    }

    public static func navigation(url: URL?, userActivated: Bool, initialDocument: Bool, mainFrame: Bool) -> ArticleNavigationDecision {
        guard let url else { return .cancel }
        if initialDocument, mainFrame, !userActivated, url.absoluteString == "about:blank" {
            return .allowInitialDocument
        }
        if userActivated, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
            return .openInBrowser
        }
        return .cancel
    }

    public static func browserURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return url
    }

    public static func document(body: String, fontSize: Double, dark: Bool) -> String {
        let size = fontSize.isFinite ? min(72, max(12, fontSize)) : 17
        return """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src myrss-image: data:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        :root { color-scheme: \(dark ? "dark" : "light"); }
        body { font-family: -apple-system, BlinkMacSystemFont, "PingFang SC", "Hiragino Sans GB", sans-serif; font-size: \(size)px; line-height: 1.85;
          color: \(dark ? "#e6e8ed" : "#252b35"); background: \(dark ? "#1e2025" : "#fff");
          max-width: 736px; margin: 0 auto; padding: 20px; overflow-wrap: anywhere; }
        body > :first-child { margin-top: 0; } body > :last-child { margin-bottom: 0; }
        p, ul, ol, pre, blockquote { margin-top: 0; margin-bottom: 1em; }
        ul, ol { padding-left: 1.5em; } li + li { margin-top: .4em; }
        img, video, svg { max-width: 100%; height: auto; } table { display: block; max-width: 100%; overflow-x: auto; }
        h1, h2, h3 { line-height: 1.4; margin: 1.6em 0 .7em; font-weight: 650; }
        code { font-family: ui-monospace, Menlo, monospace; font-size: .88em; background: #80808018; border-radius: 4px; padding: .15em .3em; }
        pre { padding: 16px; border-radius: 10px; background: #80808012; overflow-x: auto; white-space: pre-wrap; } a { color: \(dark ? "#80bfff" : "#065fbd"); }
        blockquote { margin-left: 0; padding-left: 1em; border-left: 3px solid #6b8ba9; color: #808890; }
        </style></head><body>\(body)</body></html>
        """
    }
}
