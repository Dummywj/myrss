import Foundation

/// A third-party player page that may be framed inside the reader, as Folo does for Bilibili and YouTube.
public struct VideoEmbed: Equatable, Sendable {
    public let url: URL
    public var frameOrigin: String { "https://\(url.host ?? "")" }
}

public enum ArticleNavigationDecision: Equatable, Sendable {
    case allowEmbed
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

    public static func navigation(url: URL?, userActivated: Bool, initialDocument: Bool, mainFrame: Bool,
                                  embedding: Bool = false) -> ArticleNavigationDecision {
        guard let url else { return .cancel }
        if embedding, !mainFrame, !userActivated {
            if url.scheme?.lowercased() == "about" { return .allowEmbed }
            if url.scheme?.lowercased() == "https", isEmbedHost(url.host) { return .allowEmbed }
        }
        if initialDocument, mainFrame, !userActivated, url.absoluteString == "about:blank" {
            return .allowInitialDocument
        }
        if userActivated, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
            return .openInBrowser
        }
        return .cancel
    }

    private static let embedHostSuffixes = ["bilibili.com", "hdslb.com", "youtube-nocookie.com", "youtube.com"]

    static func isEmbedHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return embedHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Player page for a video article URL, or nil when the platform has no known embeddable player.
    public static func videoEmbed(for raw: String?) -> VideoEmbed? {
        guard let url = browserURL(raw), let host = url.host?.lowercased() else { return nil }
        func make(_ base: String, _ items: [(String, String)]) -> VideoEmbed? {
            var c = URLComponents(string: base)
            c?.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
            return c?.url.map(VideoEmbed.init(url:))
        }
        func query(_ name: String) -> String? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }
        if host == "bilibili.com" || host.hasSuffix(".bilibili.com") {
            guard let range = url.path.range(of: #"/video/(BV[0-9A-Za-z]+)"#, options: .regularExpression) else { return nil }
            let bvid = String(url.path[range].dropFirst("/video/".count))
            var items = [("isOutside", "true"), ("autoplay", "false"), ("danmaku", "true"), ("highQuality", "true"), ("bvid", bvid)]
            if let part = query("p"), Int(part) != nil { items.append(("p", part)) }
            return make("https://player.bilibili.com/player.html", items)
        }
        var youtubeID: String?
        if host == "youtu.be" { youtubeID = String(url.path.dropFirst()) }
        else if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            if url.path == "/watch" { youtubeID = query("v") }
            else if url.path.hasPrefix("/shorts/") { youtubeID = String(url.path.dropFirst("/shorts/".count)) }
        }
        if let id = youtubeID, id.range(of: #"^[-\w]+$"#, options: .regularExpression) != nil {
            return make("https://www.youtube-nocookie.com/embed/\(id)", [("autoplay", "0"), ("playsinline", "1")])
        }
        return nil
    }

    public static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "\n", with: "<br>")
    }

    public static func browserURL(_ raw: String?) -> URL? {
        guard let raw, let url = URL(string: raw), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              url.host != nil else { return nil }
        return url
    }

    /// Reader surface colors, shared with the native reader chrome so the web view blends in.
    public static func readerBackground(dark: Bool) -> String { dark ? "#1c1d21" : "#fbfaf8" }

    public static func readerBody(html: String, blocks: [TranslationBlock] = []) -> String {
        interleaveTranslations(in: formatHNFooter(in: html), blocks: blocks)
    }

    /// Recognize only the trailing RSS Hacker News metadata, never prose in the article.
    public static func formatHNFooter(in html: String) -> String {
        let patterns = [
            #"(?is)<p\b[^>]*>\s*<em>\s*Points:\s*(\d+)\s*·\s*# Comments:\s*(\d+)\s*·\s*<a\s+href=["'](https://news\.ycombinator\.com/item\?id=\d+)["']>Comments</a>\s*</em>\s*</p>\s*$"#,
            #"(?is)<p\b[^>]*>\s*Article URL:\s*<a\s+href=["']https?://[^"']+["'][^>]*>.*?</a>\s*</p>\s*<p\b[^>]*>\s*Comments URL:\s*<a\s+href=["'](https://news\.ycombinator\.com/item\?id=\d+)["'][^>]*>.*?</a>\s*</p>\s*<p\b[^>]*>\s*Points:\s*(\d+)\s*</p>\s*<p\b[^>]*>\s*# Comments:\s*(\d+)\s*</p>\s*$"#
        ]
        for (index, pattern) in patterns.enumerated() {
            let regex = try! NSRegularExpression(pattern: pattern)
            guard let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                  let range = Range(match.range, in: html) else { continue }
            func group(_ number: Int) -> String { String(html[Range(match.range(at: number), in: html)!]) }
            let points = group(index == 0 ? 1 : 2)
            let comments = group(index == 0 ? 2 : 3)
            let url = group(index == 0 ? 3 : 1)
            let footer = "<footer class=\"hn-meta\"><a href=\"\(escape(url))\">HN</a> · \(points) points · <a href=\"\(escape(url))\">\(comments) comments</a></footer>"
            return html.replacingCharacters(in: range, with: footer)
        }
        return html
    }

    /// Insert escaped translations after the matching indexed block, including nested source markup.
    public static func interleaveTranslations(in html: String, blocks: [TranslationBlock]) -> String {
        var translations: [Int: String] = [:]
        for block in blocks {
            guard block.index >= 0, let text = block.translatedText,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            translations[block.index] = text
        }
        guard !translations.isEmpty else { return html }
        let tags = try! NSRegularExpression(pattern: #"(?is)<!--[\s\S]*?-->|</?([a-z][a-z0-9]*)\b(?:[^>"']|"[^"]*"|'[^']*')*>"#)
        let indexAttribute = try! NSRegularExpression(pattern: #"(?i)\sdata-block-index\s*=\s*(?:"([0-9]+)"|'([0-9]+)'|([0-9]+)(?=\s|>))"#)
        let blockTags: Set<String> = ["p", "li", "h1", "h2", "h3", "h4", "h5", "h6", "blockquote", "figcaption"]
        var stack: [(tag: String, index: Int?)] = []
        var inserts: [(offset: Int, text: String)] = []
        for match in tags.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let nameRange = Range(match.range(at: 1), in: html),
                  let range = Range(match.range, in: html) else { continue }
            let name = html[nameRange].lowercased()
            guard blockTags.contains(name) else { continue }
            let tag = String(html[range])
            if tag.hasPrefix("</") {
                guard let position = stack.lastIndex(where: { $0.tag == name }) else { continue }
                let block = stack[position]
                stack.removeSubrange(position...)
                if let index = block.index, let text = translations[index] {
                    inserts.append((NSMaxRange(match.range), "<p class=\"tr\" lang=\"zh-CN\">\(escape(text))</p>"))
                }
            } else {
                var index: Int?
                if let attribute = indexAttribute.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) {
                    for group in 1...3 {
                        if let value = Range(attribute.range(at: group), in: tag) { index = Int(tag[value]); break }
                    }
                }
                stack.append((name, index))
            }
        }
        var result = html
        for insert in inserts.reversed() {
            guard let range = Range(NSRange(location: insert.offset, length: 0), in: result) else { continue }
            result.insert(contentsOf: insert.text, at: range.lowerBound)
        }
        return result
    }

    public static func document(body: String, fontSize: Double, dark: Bool, lead: String? = nil,
                                embed: VideoEmbed? = nil) -> String {
        let size = fontSize.isFinite ? min(72, max(12, fontSize)) : 17
        let ink = dark ? "#dcdee3" : "#26282d"
        let muted = dark ? "#9a9ea8" : "#6a6f78"
        let accent = dark ? "#82b2ff" : "#2563c9"
        let hairline = dark ? "#ffffff1f" : "#0000001a"
        let tint = dark ? "#ffffff0d" : "#0000000a"
        return """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src myrss-image: data:; style-src 'unsafe-inline'\(embed.map { "; frame-src \($0.frameOrigin)" } ?? "")">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        :root { color-scheme: \(dark ? "dark" : "light"); }
        html { background: \(readerBackground(dark: dark)); -webkit-text-size-adjust: 100%; }
        body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif; font-size: \(size)px; line-height: 1.75;
          color: \(ink); background: \(readerBackground(dark: dark));
          /* about 42em keeps roughly 70 mixed Chinese/Latin characters per line */
          max-width: 42em; margin: 0 auto; padding: 8px clamp(16px, 4vw, 28px) 56px; text-wrap: pretty; overflow-wrap: anywhere; line-break: strict; -webkit-font-smoothing: antialiased; }
        body > :first-child { margin-top: 0; } body > :last-child { margin-bottom: 0; }
        p, ul, ol, pre, blockquote, figure, table { margin-top: 0; margin-bottom: 1.15em; }
        ul, ol { padding-left: 1.6em; } li + li { margin-top: .4em; }
        img, video, svg { max-width: 100%; height: auto; }
        img { display: block; margin: 1.4em auto; border-radius: 8px; }
        figure { margin-left: 0; margin-right: 0; } figcaption { color: \(muted); font-size: .85em; text-align: center; margin-top: -.8em; }
        table { display: block; max-width: 100%; overflow-x: auto; border-collapse: collapse; font-size: .94em; }
        th, td { border: 1px solid \(hairline); padding: .4em .7em; text-align: left; } th { background: \(tint); font-weight: 600; }
        h1, h2, h3, h4, h5, h6 { line-height: 1.35; margin: 1.8em 0 .6em; font-weight: 650; letter-spacing: .01em; text-wrap: balance; } h5, h6 { font-size: .95em; color: \(muted); }
        body > :first-child { margin-top: 0; }
        h1 { font-size: 1.55em; } h2 { font-size: 1.2em; } h3 { font-size: 1.13em; } h4 { font-size: 1em; color: \(muted); }
        a { color: \(accent); text-decoration: none; border-bottom: 1px solid \(accent)55; } a:hover { border-bottom-color: \(accent); }
        hr { border: 0; border-top: 1px solid \(hairline); margin: 2em 0; }
        code { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: .86em; background: \(tint); border-radius: 4px; padding: .12em .35em; }
        pre { padding: 14px 16px; border-radius: 10px; background: \(tint); border: 1px solid \(hairline); overflow-x: auto; white-space: pre-wrap; line-height: 1.55; }
        pre code { background: none; padding: 0; font-size: .85em; }
        blockquote { margin-left: 0; margin-right: 0; padding: .5em 1em; border-left: 3px solid \(accent)88; background: \(tint); border-radius: 0 8px 8px 0; color: \(muted); }
        blockquote > :last-child { margin-bottom: 0; }
                .video { position: relative; aspect-ratio: 16 / 9; margin: 0 0 1.6em; border-radius: 10px; overflow: hidden; background: #000; }
        .video iframe { position: absolute; inset: 0; width: 100%; height: 100%; border: 0; }
        li > p { margin-bottom: .5em; } dl { margin: 0 0 1.15em; } dt { font-weight: 600; } dd { margin: 0 0 .5em 1.4em; }
        kbd { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: .8em; padding: .1em .45em; border: 1px solid \(hairline); border-bottom-width: 2px; border-radius: 5px; }
        mark { background: \(accent)33; color: inherit; border-radius: 3px; padding: 0 .15em; }
        figure > img, figure > picture { margin-bottom: .8em; } figcaption { line-height: 1.5; }
        tbody tr:nth-child(even) td { background: \(tint); } th, td { vertical-align: top; }
        details { margin: 0 0 1.15em; } summary { cursor: default; font-weight: 600; }
        sup, sub { line-height: 0; } iframe { max-width: 100%; }
        p.tr { margin: -.55em 0 1.25em; color: \(muted); font-size: .94em; line-height: 1.7; padding-left: .9em; border-left: 2px solid \(hairline); }
        p.lead { font-size: 1.02em; line-height: 1.7; color: \(muted); margin: 0 0 1.6em; padding-bottom: 1.3em; border-bottom: 1px solid \(hairline); }
        .hn-meta { font-size: .78em; color: \(muted); border-top: 1px solid \(hairline); padding-top: 1em; margin-top: 2em; }
        .hn-meta a { color: inherit; }
        </style></head><body>\(embed.map { "<div class=\"video\"><iframe src=\"\(escape($0.url.absoluteString))\" allowfullscreen allow=\"fullscreen; picture-in-picture; encrypted-media\" referrerpolicy=\"strict-origin-when-cross-origin\"></iframe></div>" } ?? "")\(lead.map { "<p class=\"lead\">\(escape($0))</p>" } ?? "")\(body)</body></html>
        """
    }
}
