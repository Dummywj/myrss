import Foundation

/// A third-party player page that may be framed inside the reader, as Folo does for Bilibili and YouTube.
public struct VideoEmbed: Equatable, Sendable {
    public let url: URL
    public var frameOrigin: String { "https://\(url.host ?? "")" }
}

/// Title block rendered at the top of the scrolling document, so it scrolls away with the text.
public struct ReaderHeader: Equatable, Sendable {
    public let title: String
    public let meta: String
    public let badge: String?
    /// Action row under the meta line. Its markup is state-free; `ReaderActionState` updates it in place.
    public let actions: ReaderActions?
    public init(title: String, meta: String, badge: String? = nil, actions: ReaderActions? = nil) {
        self.title = title; self.meta = meta; self.badge = badge; self.actions = actions
    }
}

/// What the in-document action row offers. Read and starred state are deliberately absent so that
/// toggling them never changes the document and never reloads it.
public struct ReaderActions: Equatable, Sendable {
    public let canOpen: Bool
    /// Label of the language switch ("查看原文" / "查看译文"), nil when the article has no translation.
    public let translationLabel: String?
    public init(canOpen: Bool, translationLabel: String? = nil) {
        self.canOpen = canOpen; self.translationLabel = translationLabel
    }
}

public enum ReaderAction: String, Sendable {
    case read, star, open, translate
    static let scheme = "myrss-action"

    public init?(url: URL?) {
        guard let url, url.scheme == Self.scheme, let host = url.host, let action = Self(rawValue: host) else { return nil }
        self = action
    }
}

/// Read and starred flags pushed into the loaded document by script, without reloading it.
public struct ReaderActionState: Equatable, Sendable {
    public var isRead: Bool
    public var isStarred: Bool
    public init(isRead: Bool, isStarred: Bool) { self.isRead = isRead; self.isStarred = isStarred }

    public var script: String {
        "var n=document.querySelector('.art-actions');if(n){n.dataset.read='\(isRead ? 1 : 0)';n.dataset.starred='\(isStarred ? 1 : 0)';}"
    }
}

public enum ArticleNavigationDecision: Equatable, Sendable {
    case allowEmbed
    case allowInitialDocument
    case openInBrowser
    case cancel
}

public enum ArticleHTML {
    static let serverImagePrefix = "/api/v1/images/"

    /// Server-localized image path, relative to the configured server (never to the article's site).
    public static func isServerImagePath(_ raw: String) -> Bool {
        raw.hasPrefix(serverImagePrefix) && raw.count > serverImagePrefix.count && !raw.contains("/../")
    }

    public static func firstImageURL(in html: String?) -> String? {
        guard let html else { return nil }
        let pattern = #"(?is)<img\b[^>]*?\bsrc\s*=\s*(['\"])(.*?)\1"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let range = Range(match.range(at: 2), in: html) else { continue }
            let raw = String(html[range]).replacingOccurrences(of: "&amp;", with: "&")
            if isServerImagePath(raw) { return raw }
            guard let url = browserURL(raw) else { continue }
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
            guard let source else { continue }
            let unescaped = source.replacingOccurrences(of: "&amp;", with: "&")
            let target: String
            if isServerImagePath(unescaped) {
                target = unescaped
            } else if let url = URL(string: unescaped, relativeTo: baseURL)?.absoluteURL, browserURL(url.absoluteString) != nil {
                target = url.absoluteString
            } else { continue }
            tag = attr.stringByReplacingMatches(in: tag, range: NSRange(tag.startIndex..., in: tag), withTemplate: "")
            var proxy = URLComponents(); proxy.scheme = "myrss-image"; proxy.host = "proxy"
            proxy.queryItems = [URLQueryItem(name: "url", value: target)]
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

    public static func readerBody(html: String) -> String {
        formatHNFooter(in: normalizeSource(html))
    }

    private static let layoutAttributes = ["style", "width", "height", "bgcolor", "align", "valign", "color", "face", "size", "class",
                                           "border", "cellpadding", "cellspacing", "srcset", "sizes", "nowrap", "hidden",
                                           "data-rawwidth", "data-rawheight", "data-size", "data-original-width", "data-original-height"]
    private static let blank = #"(?:\s|&nbsp;|&#160;|&#xa0;|<br\s*/?>)*"#

    /// Make messy source HTML obey the reader layout: drop inline sizing, empty blocks, `<br>` runs and trailing blanks.
    public static func normalizeSource(_ html: String) -> String {
        func replace(_ pattern: String, _ template: String, in text: String) -> String {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return text }
            return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        var text = html
        let names = layoutAttributes.joined(separator: "|")
        if let tags = try? NSRegularExpression(pattern: #"<[a-zA-Z][^>]*>"#),
           let attrs = try? NSRegularExpression(pattern: #"\s+(?:"# + names + #")(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+))?(?=[\s/>])"#, options: .caseInsensitive) {
            for match in tags.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                guard let range = Range(match.range, in: text) else { continue }
                let tag = String(text[range])
                let cleaned = attrs.stringByReplacingMatches(in: tag, range: NSRange(tag.startIndex..., in: tag), withTemplate: "")
                if cleaned != tag { text.replaceSubrange(range, with: cleaned) }
            }
        }
        // Remove empty containers until none are left (handles empties nested in empties).
        let empty = "<(p|div|span|section|figure|figcaption|center|font)\\b[^>]*>" + blank + "</\\1>"
        var previous = ""
        while previous != text { previous = text; text = replace(empty, "", in: text) }
        // A run of three or more breaks becomes a single blank line; breaks hugging a block edge are dropped.
        text = replace("(?:<br\\s*/?>\\s*){3,}", "<br><br>", in: text)
        text = replace("(<(?:p|div|li|td|th|blockquote|h[1-6])\\b[^>]*>)" + blank, "$1", in: text)
        text = replace(blank + "(</(?:p|div|li|td|th|blockquote|h[1-6])>)", "$1", in: text)
        previous = ""
        while previous != text {
            previous = text
            text = replace("(?:\\s|&nbsp;|&#160;|&#xa0;|<br\\s*/?>|<(?:p|div|span)\\b[^>]*>\\s*</(?:p|div|span)>)+$", "", in: text)
            text = replace("^(?:\\s|&nbsp;|&#160;|&#xa0;|<br\\s*/?>)+", "", in: text)
        }
        return text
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

    private static func headerHTML(_ header: ReaderHeader) -> String {
        let meta = [header.meta.isEmpty ? nil : escape(header.meta), header.badge.map { "<span class=\"art-badge\">\(escape($0))</span>" }]
            .compactMap { $0 }.joined()
        return "<header class=\"art-head\"><h1 class=\"art-title\">\(escape(header.title))</h1>\(meta.isEmpty ? "" : "<div class=\"art-meta\">\(meta)</div>")\(header.actions.map(actionsHTML) ?? "")</header>"
    }

    private static func actionsHTML(_ actions: ReaderActions) -> String {
        func icon(_ cls: String, _ body: String) -> String {
            "<svg class=\"\(cls)\" viewBox=\"0 0 16 16\" aria-hidden=\"true\">\(body)</svg>"
        }
        func link(_ action: ReaderAction, _ inner: String, disabled: Bool = false) -> String {
            "<a class=\"act\(disabled ? " disabled" : "")\" href=\"\(ReaderAction.scheme)://\(action.rawValue)\">\(inner)</a>"
        }
        let star = "<path d=\"M8 1.8l1.9 4.2 4.5.4-3.4 3 1 4.4L8 11.5 4 13.8l1-4.4-3.4-3 4.5-.4z\"/>"
        let read = link(.read, icon("read-off", "<path d=\"M2 7l6-4.5L14 7v6a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1zM2 7l6 4 6-4\"/>")
            + icon("read-on", "<path d=\"M2 3.5h12v9H2zM2 4l6 5 6-5\"/>")
            + "<span class=\"read-off\">标记已读</span><span class=\"read-on\">标记未读</span>")
        let starred = link(.star, icon("star-off", star) + icon("star-on filled", star)
            + "<span class=\"star-off\">收藏</span><span class=\"star-on\">取消收藏</span>")
        let open = link(.open, icon("", "<path d=\"M9 2h5v5M14 2L7.5 8.5M12 9.5V13a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1h3.5\"/>") + "<span>打开原文</span>",
                        disabled: !actions.canOpen)
        let translate = actions.translationLabel.map { link(.translate, "<span>\(escape($0))</span>") } ?? ""
        return "<nav class=\"art-actions\" data-read=\"0\" data-starred=\"0\">\(read)\(starred)\(open)\(translate)</nav>"
    }

    public static func document(body: String, fontSize: Double, dark: Bool, lead: String? = nil,
                                embed: VideoEmbed? = nil, header: ReaderHeader? = nil, topInset: Double = 0) -> String {
        let inset = topInset.isFinite ? min(200, max(0, topInset)) : 0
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
        /* Layout contract: docs/reader-typography.md. One template for iPhone and Mac. */
        :root { color-scheme: \(dark ? "dark" : "light"); --fs: \(size)px; --pad: 20px; }
        @media (min-width: 600px) { :root { --pad: 32px; } }
        @media (min-width: 1000px) { :root { --pad: 40px; } }
        *, *::before, *::after { box-sizing: border-box; }
        html { background: \(readerBackground(dark: dark)); -webkit-text-size-adjust: 100%; overflow-x: hidden; }
        body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif;
          font-size: var(--fs); line-height: 1.75; letter-spacing: .015em; text-align: justify;
          color: \(ink); background: \(readerBackground(dark: dark));
          /* about 38em is roughly 38 Chinese or 75 Latin characters per line, centered; narrow screens fill the width */
          width: 100%; max-width: calc(38em + 2 * var(--pad)); margin: 0 auto; padding: calc(.5em + \(inset)px) var(--pad) 4.5em; overflow-x: hidden;
          overflow-wrap: break-word; line-break: strict; text-autospace: normal; text-spacing-trim: space-first;
          -webkit-font-smoothing: antialiased; }
        @media (min-width: 700px) { body { font-size: calc(var(--fs) * 1.0588); line-height: 1.85; } }
        /* Source HTML may carry fixed widths; nothing may be wider than the column */
        body * { max-width: 100%; min-width: 0; }
        body > :first-child { margin-top: 0; } body > :last-child { margin-bottom: 0; }
        p, ul, ol, pre, blockquote, figure, table, dl, details { margin-top: 0; margin-bottom: 1.1em; }
        ul, ol { padding-left: 1.5em; } li + li { margin-top: .4em; } li > ul, li > ol { margin: .4em 0 0; } li > p { margin-bottom: .5em; }
        ol { font-variant-numeric: tabular-nums; }
        /* Chinese has no true italics; keep emphasis upright and mark it with weight instead */
        em, i, cite, dfn, var, address { font-style: normal; } em, i { font-weight: 600; } strong, b { font-weight: 650; }
        img, video, svg { max-width: 100%; height: auto; }
        img { max-width: 75% !important; height: auto !important; display: block; margin: 1.4em auto; border-radius: 8px; }
        figure { margin-left: 0; margin-right: 0; } figure > img, figure > picture { margin-bottom: .8em; }
        figcaption { width: 75%; margin: -.4em auto 1.4em; color: \(muted); font-size: .85em; line-height: 1.5; text-align: center; }
        table { display: block; max-width: 100%; width: auto; overflow-x: auto; border-collapse: collapse; font-size: .94em; -webkit-overflow-scrolling: touch; }
        @media (max-width: 599px) { table { font-size: .9em; } pre { padding: 12px 14px; } }
        th, td { border: 1px solid \(hairline); padding: .4em .7em; text-align: left; vertical-align: top; } th { background: \(tint); font-weight: 600; }
        tbody tr:nth-child(even) td { background: \(tint); }
        h1, h2, h3, h4, h5, h6 { line-height: 1.35; margin: 2em 0 .6em; font-weight: 650; letter-spacing: .01em; text-wrap: balance; text-align: left; }
        h1 { font-size: 1.6em; margin: 1.6em 0 .7em; } h2 { font-size: 1.3em; } h3 { font-size: 1.12em; margin: 1.7em 0 .5em; }
        h4 { font-size: 1em; color: \(muted); margin: 1.5em 0 .4em; } h5, h6 { font-size: .95em; color: \(muted); margin: 1.4em 0 .4em; }
        :is(h1, h2, h3, h4, h5, h6) + :is(h1, h2, h3, h4, h5, h6) { margin-top: .9em; }
        body > :first-child:is(h1, h2, h3, h4, h5, h6) { margin-top: 0; }
        a { color: \(accent); text-decoration: none; border-bottom: 1px solid \(accent)66; overflow-wrap: anywhere; } a:hover { border-bottom-color: \(accent); }
        hr { border: 0; border-top: 1px solid \(hairline); margin: 2em 0; }
        code { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: .86em; letter-spacing: 0; background: \(tint); border-radius: 4px; padding: .12em .35em; }
        pre { padding: 14px 16px; border-radius: 10px; background: \(tint); border: 1px solid \(hairline); overflow-x: auto; white-space: pre; line-height: 1.55; letter-spacing: 0; -webkit-overflow-scrolling: touch; }
        pre code { background: none; padding: 0; font-size: .85em; }
        blockquote { margin-left: 0; margin-right: 0; padding: .6em 1em; border-left: 3px solid \(accent)88; background: \(tint); border-radius: 0 8px 8px 0; color: \(muted); }
        blockquote > :first-child { margin-top: 0; } blockquote > :last-child { margin-bottom: 0; }
        .art-head { margin: 0 0 1.5em; text-align: left; }
        .art-title { font-size: 1.45em; line-height: 1.32; font-weight: 700; letter-spacing: .005em; margin: .2em 0 .45em; text-align: left; overflow-wrap: anywhere; }
        .art-meta { font-size: .82em; line-height: 1.5; color: \(muted); letter-spacing: 0; }
        .art-actions { display: flex; flex-wrap: wrap; gap: .5em 1.4em; margin-top: 1em; font-size: .8em; line-height: 1.4; color: \(muted); letter-spacing: 0; text-align: left; -webkit-user-select: none; user-select: none; }
        .art-actions a.act { display: inline-flex; align-items: center; gap: .4em; color: inherit; border: 0; }
        .art-actions a.act:hover { color: \(ink); } .art-actions a.disabled { opacity: .4; pointer-events: none; }
        .art-actions svg { width: 1.3em; height: 1.3em; fill: none; stroke: currentColor; stroke-width: 1.1; stroke-linecap: round; stroke-linejoin: round; }
        .art-actions svg.filled { fill: currentColor; }
        .art-actions[data-read="0"] .read-on, .art-actions[data-read="1"] .read-off,
        .art-actions[data-starred="0"] .star-on, .art-actions[data-starred="1"] .star-off { display: none; }
        .art-badge { display: inline-block; margin-left: .6em; padding: 0 .55em; border-radius: 999px; background: \(tint); font-size: .88em; vertical-align: 1px; }
        .video { position: relative; aspect-ratio: 16 / 9; margin: 0 0 1.6em; border-radius: 10px; overflow: hidden; background: #000; }
        .video iframe { position: absolute; inset: 0; width: 100%; height: 100%; border: 0; }
        dt { font-weight: 600; } dd { margin: 0 0 .5em 1.4em; }
        kbd { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: .8em; padding: .1em .45em; border: 1px solid \(hairline); border-bottom-width: 2px; border-radius: 5px; }
        mark { background: \(accent)33; color: inherit; border-radius: 3px; padding: 0 .15em; }
        summary { cursor: default; font-weight: 600; } sup, sub { line-height: 0; } iframe { max-width: 100%; }
        p.lead { font-size: 1.02em; line-height: 1.7; color: \(muted); margin: 0 0 1.6em; padding-bottom: 1.3em; border-bottom: 1px solid \(hairline); }
        .hn-meta { font-size: .8em; color: \(muted); border-top: 1px solid \(hairline); padding-top: 1em; margin-top: 2.4em; }
        .hn-meta a { color: inherit; }
        </style></head><body>\(embed.map { "<div class=\"video\"><iframe src=\"\(escape($0.url.absoluteString))\" allowfullscreen allow=\"fullscreen; picture-in-picture; encrypted-media\" referrerpolicy=\"strict-origin-when-cross-origin\"></iframe></div>" } ?? "")\(header.map(headerHTML) ?? "")\(lead.map { "<p class=\"lead\">\(escape($0))</p>" } ?? "")\(body)</body></html>
        """
    }
}
