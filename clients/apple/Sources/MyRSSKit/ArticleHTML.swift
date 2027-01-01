import Foundation

/// A third-party player page that may be framed inside the reader, as Folo does for Bilibili and YouTube.
public struct VideoEmbed: Equatable, Sendable {
    public let url: URL
    public let sourceURL: URL
    fileprivate static let bilibiliMobilePath = "/blackboard/html5mobileplayer.html"

    package var usesBilibiliMobilePlayer: Bool {
        url.host == "www.bilibili.com" && url.path == Self.bilibiliMobilePath
    }

    fileprivate var frameSource: String {
        usesBilibiliMobilePlayer ? frameOrigin + Self.bilibiliMobilePath : frameOrigin
    }

    public var frameOrigin: String { "https://\(url.host ?? "")" }
}

public enum ArticleNavigationDecision: Equatable, Sendable {
    case allowEmbed
    case allowInitialDocument
    case allowVideoPopup
    case openInBrowser
    case openVideoExternally(URL)
    case cancel
}

public enum ArticleHTML {
    static let serverImagePrefix = "/api/v1/images/"

    /// Server-localized image path, relative to the configured server (never to the article's site).
    public static func isServerImagePath(_ raw: String) -> Bool {
        guard let c = URLComponents(string: raw), c.scheme == nil, c.host == nil,
              c.user == nil, c.password == nil, ServerEndpoint.safePath(c.percentEncodedPath),
              let range = c.path.range(of: serverImagePrefix), range.upperBound < c.path.endIndex else { return false }
        return c.path.hasPrefix("/") && !c.path.hasPrefix("//")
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
    public static func proxyImages(in html: String, baseURL: URL? = nil, placeholderWidth: Int? = nil,
                                   finalWidth: Int? = nil, loadEagerly: Bool = false) -> String {
        func proxy(_ target: String) -> String {
            var proxy = URLComponents(); proxy.scheme = "myrss-image"; proxy.host = "proxy"
            proxy.queryItems = [URLQueryItem(name: "url", value: target)]
            return proxy.url!.absoluteString.replacingOccurrences(of: "&", with: "&amp;")
        }
        var result = html
        for match in imageTags.matches(in: html, range: NSRange(html.startIndex..., in: html)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            var tag = String(result[range])
            let attributes = attributes(in: tag)
            let sources = ["data-src", "data-original", "src"]
            let source = sources.lazy.compactMap { name in
                attributes.first { $0.name == name }?.value
            }.first?.replacingOccurrences(of: "&amp;", with: "&")
            let target = source.flatMap { source in
                if isServerImagePath(source) { return source }
                guard let url = URL(string: source, relativeTo: baseURL)?.absoluteURL else { return nil }
                return browserURL(url.absoluteString)?.absoluteString
            }
            let hasSize = imageSize(attributes) != nil
            let hints = ["loading", "decoding", "data-full"]
            let replaced = target == nil ? hints : hints + sources + ["srcset"]
            for item in attributes.reversed() where replaced.contains(item.name) {
                if let range = Range(item.range, in: tag) { tag.removeSubrange(range) }
            }
            // Inline data needs no network fetch. Decode it before computing saved scroll positions.
            let inline = source?.prefix(5).lowercased() == "data:"
            var extra = loadEagerly || inline ? "" : " loading=\"lazy\" decoding=\"async\""
            if let target {
                let final = finalWidth.map { proxy(ImageVariants.url(target, width: $0)) } ?? proxy(target)
                var src = final
                // Without a size, the placeholder can be narrower than the final image on screen.
                if !loadEagerly, hasSize, let placeholderWidth, let finalWidth, placeholderWidth < finalWidth {
                    let low = proxy(ImageVariants.url(target, width: placeholderWidth))
                    if low != final { src = low; extra += " data-full=\"\(final)\"" }
                }
                extra += " src=\"\(src)\""
            }
            tag.insert(contentsOf: extra, at: tag.index(tag.startIndex, offsetBy: 4))
            result.replaceSubrange(range, with: tag)
        }
        return result
    }

    public static func navigation(url: URL?, userActivated: Bool, initialDocument: Bool, mainFrame: Bool,
                                  embedding: Bool = false, newWindow: Bool = false,
                                  playerFrameURL: URL? = nil, embed: VideoEmbed? = nil) -> ArticleNavigationDecision {
        guard let url else { return .cancel }
        if newWindow {
            if videoPopupURL(url, userActivated: userActivated, playerFrameURL: playerFrameURL, embed: embed) != nil {
                return .allowVideoPopup
            }
            return userActivated && isWebURL(url) ? .openInBrowser : .cancel
        }
        if userActivated, let destination = videoDestination(url, playerFrameURL: playerFrameURL, embed: embed) {
            return .openVideoExternally(destination)
        }
        if embedding, !mainFrame, !userActivated {
            if url.scheme?.lowercased() == "about" { return .allowEmbed }
            if url.scheme?.lowercased() == "https", isEmbedHost(url.host) { return .allowEmbed }
        }
        if initialDocument, mainFrame, !userActivated, url.absoluteString == "about:blank" {
            return .allowInitialDocument
        }
        return userActivated && isWebURL(url) ? .openInBrowser : .cancel
    }

    /// WebKit can report a script-created window as .other even when opened by a player control.
    public static func videoPopupURL(_ url: URL, userActivated: Bool, playerFrameURL: URL?,
                                     embed: VideoEmbed?) -> URL? {
        guard userActivated || isPlayerFrame(playerFrameURL, embed: embed) else { return nil }
        return videoDestination(url, playerFrameURL: playerFrameURL, embed: embed)
    }

    private static func isWebURL(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host != nil
    }

    private static func isPlayerFrame(_ url: URL?, embed: VideoEmbed?) -> Bool {
        guard let url, let embed else { return false }
        return url.scheme?.lowercased() == "https" && url.host?.lowercased() == embed.url.host
            && (url.port == nil || url.port == 443)
            && (!embed.usesBilibiliMobilePlayer || url.path == VideoEmbed.bilibiliMobilePath)
    }

    private static func videoDestination(_ url: URL, playerFrameURL: URL?, embed: VideoEmbed?) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        if components.scheme == nil, components.host != nil { components.scheme = "https" }
        let host = components.host?.lowercased()
        if components.scheme?.lowercased() == "bilibili" {
            guard let embed, isPlayerFrame(playerFrameURL, embed: embed),
                  embed.url.host == "player.bilibili.com" || embed.usesBilibiliMobilePlayer else {
                return nil
            }
            if host == "video" {
                let id = String(components.path.dropFirst())
                if let videoID = bilibiliVideoID(id) { return bilibiliWatchURL(videoID, from: components) }
            }
            return embed.sourceURL
        }
        guard let destination = components.url, isWebURL(destination), let host,
              !imageExtensions.contains(destination.pathExtension.lowercased()) else { return nil }
        if (host == "player.bilibili.com" && destination.path == "/player.html")
            || (host == "www.bilibili.com" && destination.path == VideoEmbed.bilibiliMobilePath) {
            let items = components.queryItems ?? []
            let bvid = items.first { $0.name == "bvid" }?.value.flatMap(bilibiliVideoID)
            let aid = items.first { $0.name == "aid" }?.value.flatMap(bilibiliVideoID)
            if let id = bvid ?? aid {
                components.percentEncodedQueryItems?.removeAll { ["bvid", "aid"].contains($0.name) }
                return bilibiliWatchURL(id, from: components)
            }
            if isPlayerFrame(playerFrameURL, embed: embed), embed?.url.host == host { return embed?.sourceURL }
        }
        if host == "www.youtube-nocookie.com", destination.path.hasPrefix("/embed/") {
            let id = String(destination.path.dropFirst("/embed/".count))
            guard id.range(of: #"^[-\w]+$"#, options: .regularExpression) != nil else { return nil }
            components.host = "www.youtube.com"
            components.path = "/watch"
            components.percentEncodedQueryItems = [URLQueryItem(name: "v", value: id)] + (components.percentEncodedQueryItems ?? [])
            return components.url
        }
        guard videoLinkHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) else { return nil }
        return url.scheme == nil ? destination : url
    }

    private static func bilibiliVideoID(_ id: String) -> String? {
        if id.range(of: #"^(BV[0-9A-Za-z]+|av[0-9]+)$"#, options: .regularExpression) != nil { return id }
        if id.range(of: #"^[0-9]+$"#, options: .regularExpression) != nil { return "av" + id }
        return nil
    }

    private static func bilibiliWatchURL(_ id: String, from source: URLComponents) -> URL? {
        var destination = URLComponents()
        destination.scheme = "https"
        destination.host = "www.bilibili.com"
        destination.path = "/video/" + id + "/"
        destination.percentEncodedQuery = source.percentEncodedQuery
        destination.percentEncodedFragment = source.percentEncodedFragment
        return destination.url
    }

    private static let videoLinkHosts = ["bilibili.com", "b23.tv", "youtube.com", "youtu.be"]
    private static let imageExtensions: Set<String> = [
        "apng", "avif", "bmp", "gif", "heic", "ico", "jpeg", "jpg", "png", "svg", "tif", "tiff", "webp",
    ]

    private static let embedHostSuffixes = ["bilibili.com", "hdslb.com", "youtube-nocookie.com", "youtube.com"]

    static func isEmbedHost(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return embedHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Player page for a video article URL, or nil when the platform has no known embeddable player.
    public static func videoEmbed(for raw: String?, bilibiliMobilePlayer: Bool = false) -> VideoEmbed? {
        guard let url = browserURL(raw), let host = url.host?.lowercased() else { return nil }
        func make(_ base: String, _ items: [(String, String)]) -> VideoEmbed? {
            var c = URLComponents(string: base)
            c?.queryItems = items.map { URLQueryItem(name: $0.0, value: $0.1) }
            return c?.url.map { VideoEmbed(url: $0, sourceURL: url) }
        }
        func query(_ name: String) -> String? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == name }?.value
        }
        if host == "bilibili.com" || host.hasSuffix(".bilibili.com") {
            guard let range = url.path.range(of: #"/video/(BV[0-9A-Za-z]+)"#, options: .regularExpression) else { return nil }
            let bvid = String(url.path[range].dropFirst("/video/".count))
            let part = query("p").flatMap { Int($0) == nil ? nil : ("p", $0) }
            if bilibiliMobilePlayer {
                // The mobile player can show its cover before requesting media. Any autoplay value enables autoplay.
                var items = [("bvid", bvid), ("posterFirst", "1")]
                if let part { items.append(part) }
                return make("https://www.bilibili.com" + VideoEmbed.bilibiliMobilePath, items)
            }
            var items = [("isOutside", "true"), ("autoplay", "false"), ("danmaku", "true"), ("highQuality", "true"), ("bvid", bvid)]
            if let part { items.append(part) }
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

    private static let layoutAttributes: Set<String> = [
        "style", "width", "height", "bgcolor", "align", "valign", "color", "face", "size", "class",
        "border", "cellpadding", "cellspacing", "srcset", "sizes", "nowrap", "hidden",
    ]
    private static let tagTail = #"(?:"[^"]*"|'[^']*'|[^"'>])*>"#
    private static let imageTags = try! NSRegularExpression(pattern: #"(?i)<img(?=[\s/>])"# + tagTail)
    private static let tags = try! NSRegularExpression(pattern: #"<([a-zA-Z][^\s/>]*)"# + tagTail)
    private static let attribute = try! NSRegularExpression(
        pattern: #"\s+([^\s"'=<>/]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>]+)))?"#
    )
    private struct Attribute {
        let name: String
        let value: String
        let range: NSRange

        var dimension: Int? {
            guard value.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(value), n > 0 else { return nil }
            return n
        }
    }

    private static func attributes(in tag: String) -> [Attribute] {
        attribute.matches(in: tag, range: NSRange(tag.startIndex..., in: tag)).compactMap { match in
            guard let name = Range(match.range(at: 1), in: tag) else { return nil }
            let value = (2...4).compactMap { Range(match.range(at: $0), in: tag) }.first
            return Attribute(name: tag[name].lowercased(), value: value.map { String(tag[$0]) } ?? "", range: match.range)
        }
    }

    private static func imageSize(_ attributes: [Attribute]) -> (Int, Int)? {
        // Older feeds supply dimensions only via a matched pair of source-specific hints.
        for (w, h) in [("width", "height"), ("data-rawwidth", "data-rawheight"),
                       ("data-original-width", "data-original-height"), ("data-w", "data-h")] {
            if let width = attributes.first(where: { $0.name == w })?.dimension,
               let height = attributes.first(where: { $0.name == h })?.dimension { return (width, height) }
        }
        return nil
    }

    private static func normalizeTag(_ tag: String, element: String) -> String {
        let attrs = attributes(in: tag)
        var cleaned = tag
        for attr in attrs.reversed() {
            switch (element, attr.name) {
            case ("figure", "data-layout") where ["image-pair", "image-pair-item"].contains(attr.value),
                 ("figcaption", "data-layout") where attr.value == "image-pair-caption",
                 ("blockquote", "data-callout") where ["note", "tip", "important", "warning", "caution"].contains(attr.value),
                 ("img", "data-src"), ("img", "data-original"),
                 ("img", "width") where attr.dimension != nil, ("img", "height") where attr.dimension != nil,
                 ("section", "data-ai-summary") where attr.value == "1",
                 (_, "data-block-index") where !attr.value.isEmpty && attr.value.utf8.allSatisfy({ (48...57).contains($0) }):
                continue
            default:
                if layoutAttributes.contains(attr.name) || attr.name.hasPrefix("data-") || attr.name.hasPrefix("on"),
                   let range = Range(attr.range, in: cleaned) { cleaned.removeSubrange(range) }
            }
        }
        // Native width/height reserve the aspect ratio, then yield to the decoded image's intrinsic ratio.
        if element == "img", let (width, height) = imageSize(attrs) {
            for (key, value) in [("width", width), ("height", height)] {
                if !attrs.contains(where: { $0.name == key && $0.dimension != nil }) {
                    cleaned.insert(contentsOf: " \(key)=\"\(value)\"", at: cleaned.index(cleaned.startIndex, offsetBy: 4))
                }
            }
        }
        return cleaned
    }

    private static let blank = #"(?:\s|&nbsp;|&#160;|&#xa0;|<br\s*/?>)*"#

    /// Make messy source HTML obey the reader layout: drop inline sizing, empty blocks, `<br>` runs and trailing blanks.
    public static func normalizeSource(_ html: String) -> String {
        func replace(_ pattern: String, _ template: String, in text: String) -> String {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return text }
            return regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        var text = html
        for match in tags.matches(in: html, range: NSRange(html.startIndex..., in: html)).reversed() {
            guard let range = Range(match.range, in: text), let name = Range(match.range(at: 1), in: text) else { continue }
            let tag = String(text[range])
            let cleaned = normalizeTag(tag, element: text[name].lowercased())
            if cleaned != tag { text.replaceSubrange(range, with: cleaned) }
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

    /// Script run in the app's own content world that replaces the body of the already-loaded template.
    /// Nothing is re-parsed except the body, so the stylesheet, fonts and view survive between articles.
    /// `keepScroll` is set when the same article is refreshed in place, so the reader does not jump to the top.
    public static func swapScript(bodyHTML: String, lead: String?, headHeight: Double, keepScroll: Bool = false) -> String {
        let content = (lead.map { "<p class=\"lead\">\(escape($0))</p>" } ?? "") + "<div id=\"content\">\(bodyHTML)</div>"
        let head = headHeight.isFinite ? min(2000, max(0, headHeight)) : 0
        return "document.documentElement.style.setProperty('--head','\(Int(head))px');document.body.innerHTML=\(jsonString(content));window.myrssRenderContent?.();\(keepScroll ? "" : "window.scrollTo(0,0);")true"
    }

    public static func headHeightScript(_ height: Double, adjustScroll: Bool = true) -> String {
        let head = height.isFinite ? min(2000, max(0, height)) : 0
        if !adjustScroll { return "document.documentElement.style.setProperty('--head','\(head)px');true" }
        return """
        (function(){var root=document.documentElement,y=window.scrollY,old=parseFloat(getComputedStyle(root).getPropertyValue('--head'))||0;
        var head=\(head);
        root.style.setProperty('--head',head+'px');
        if(y>old){window.scrollTo(0,y+head-old);}return true;})()
        """
    }

    public static func fontSizeScript(_ size: Double) -> String {
        """
        (() => {
          const root = document.documentElement;
          const head = parseFloat(getComputedStyle(root).getPropertyValue('--head')) || 0;
          const x = innerWidth / 2;
          const element = scrollY > head && document.elementFromPoint(x, 16);
          const caret = element && document.caretRangeFromPoint(x, 16);
          const anchor = caret && caret.getBoundingClientRect().height ? caret : element;
          const top = anchor && anchor.getBoundingClientRect().top;
          root.style.setProperty('--fs', '\(ReaderLayout.clamp(size))px');
          if (anchor) scrollBy(0, anchor.getBoundingClientRect().top - top);
          return true;
        })()
        """
    }

    /// WebKit fills the leading above each selected line. Paint only the text fragments in document
    /// coordinates inside `body::after`, leaving the native range, handles, hit testing and article
    /// DOM untouched and keeping selection locked to text during vertical scroll with zero JS.
    public static let selectionScript = """
    (() => {
      const root = document.documentElement;
      const maxRects = 200;
      const maxHeight = 4000;
      let pending = false;
      function clear() {
        root.style.removeProperty('--reader-rects');
        root.style.removeProperty('--sel-top');
        root.style.removeProperty('--sel-left');
        root.style.removeProperty('--sel-w');
        root.style.removeProperty('--sel-h');
        root.removeAttribute('data-reader-selection');
      }
      function paint() {
        pending = false;
        const selection = getSelection();
        if (!selection || !selection.rangeCount || selection.isCollapsed) {
          clear();
          return;
        }
        const bodyRect = document.body.getBoundingClientRect();
        const rects = [];
        let minLeft = Infinity, minTop = Infinity, maxRight = -Infinity, maxBottom = -Infinity;
        let fallback = false;
        const range = selection.getRangeAt(0);
        const part = document.createRange();
        const walker = document.createTreeWalker(range.commonAncestorContainer, NodeFilter.SHOW_TEXT);
        walker.currentNode = range.startContainer;
        let node = walker.currentNode.nodeType === Node.TEXT_NODE ? walker.currentNode : walker.nextNode();
        for (; node; node = walker.nextNode()) {
          if (!range.intersectsNode(node)) {
            if (range.comparePoint(node, 0) > 0) break;
            continue;
          }
          part.setStart(node, node === range.startContainer ? range.startOffset : 0);
          part.setEnd(node, node === range.endContainer ? range.endOffset : node.length);
          const clip = node.parentElement?.closest('pre,table')?.getBoundingClientRect();
          const clipLeft = clip ? clip.left : bodyRect.left;
          const clipRight = clip ? clip.right : bodyRect.right;
          for (const r of part.getClientRects()) {
            const left = Math.max(r.left, clipLeft) - bodyRect.left;
            const right = Math.min(r.right, clipRight) - bodyRect.left;
            if (right <= left || r.height <= 0) continue;
            const top = r.top - bodyRect.top;
            const bottom = r.bottom - bodyRect.top;
            rects.push([left, top, right - left, r.height]);
            if (left < minLeft) minLeft = left;
            if (top < minTop) minTop = top;
            if (right > maxRight) maxRight = right;
            if (bottom > maxBottom) maxBottom = bottom;
            if (rects.length > maxRects || (maxBottom - minTop) > maxHeight) {
              fallback = true;
              break;
            }
          }
          if (fallback) break;
        }
        if (!rects.length || fallback) {
          clear();
          return;
        }
        const layers = rects.map(([x, y, w, h]) =>
          `linear-gradient(var(--selection) 0 0) ${x - minLeft}px ${y - minTop}px / ${w}px ${h}px no-repeat`
        );
        root.style.setProperty('--sel-left', `${minLeft}px`);
        root.style.setProperty('--sel-top', `${minTop}px`);
        root.style.setProperty('--sel-w', `${maxRight - minLeft}px`);
        root.style.setProperty('--sel-h', `${maxBottom - minTop}px`);
        root.style.setProperty('--reader-rects', layers.join(','));
        root.setAttribute('data-reader-selection', '');
      }
      function schedule() {
        if (pending) return;
        pending = true;
        const timer = setTimeout(paint, 32);
        requestAnimationFrame(() => { clearTimeout(timer); if (pending) paint(); });
      }
      function scheduleIfSelected() {
        if (root.hasAttribute('data-reader-selection') || !getSelection().isCollapsed) schedule();
      }
      document.addEventListener('selectionchange', paint);
      document.addEventListener('scroll', (event) => {
        const target = event.target;
        if (target === document || target === root || target === document.body) return;
        scheduleIfSelected();
      }, true);
      let bodySize = document.body.getBoundingClientRect();
      new ResizeObserver(() => {
        const next = document.body.getBoundingClientRect();
        if (next.width === bodySize.width && next.height === bodySize.height) return;
        bodySize = next;
        scheduleIfSelected();
      }).observe(document.body, { box: 'border-box' });
      window.addEventListener('resize', scheduleIfSelected);
    })();
    """

    /// Paint-only appearance changes, including UIKit's background snapshot traits, never reload the article.
    public static func appearanceScript(dark: Bool) -> String {
        appearanceScript(theme: dark ? .charcoal : .original)
    }

    public static func appearanceScript(theme: ReaderTheme) -> String {
        let dark = theme.isDark
        let properties = theme.colors
        let setters = properties.sorted(by: { $0.key < $1.key }).map {
            "r.style.setProperty('--\($0.key)',\(jsonString($0.value)));"
        }.joined()
        return "(function(){var r=document.documentElement;\(setters)r.style.colorScheme='\(dark ? "dark" : "light")';return true;})()"
    }

    static func baseColors(dark: Bool) -> [String: String] {
        if dark {
            return ["selection-blend": "screen", "ink": "#dcdee3", "ink-strong": "#f0f2f6", "muted": "#989ea8",
                    "accent": "#82b2ff", "accent-soft": "#82b2ff1a", "accent-border": "#82b2ff40",
                    "surface": "#23262d", "surface-subtle": "#202329", "hairline": "#ffffff1f", "tint": "#ffffff0d",
                    "background": readerBackground(dark: true), "code-bg": "#82b2ff16", "code-ink": "#a6c8ff",
                    "quote-bg": "#212733", "quote-line": "#82b2ff", "link-line": "#82b2ff66", "mark": "#82b2ff33",
                    "find-mark": "#765820", "find-active": "#ffbd64", "find-ink": "#fff4da", "find-active-ink": "#2a1600"]
        }
        return ["selection-blend": "multiply", "ink": "#25282e", "ink-strong": "#15181e", "muted": "#666c77",
                "accent": "#2563c9", "accent-soft": "#2563c914", "accent-border": "#2563c938",
                "surface": "#f3f0e8", "surface-subtle": "#f7f5ef", "hairline": "#00000018", "tint": "#0000000a",
                "background": readerBackground(dark: false), "code-bg": "#2563c910", "code-ink": "#1d4f9f",
                "quote-bg": "#f3f5fa", "quote-line": "#2563c9", "link-line": "#2563c966", "mark": "#2563c92b",
                "find-mark": "#ffe7a3", "find-active": "#ffb050", "find-ink": "#302100", "find-active-ink": "#2a1600"]
    }

    static func jsonString(_ text: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [text])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast()).replacingOccurrences(of: "\u{2028}", with: "\\u2028").replacingOccurrences(of: "\u{2029}", with: "\\u2029")
    }

    /// Swaps each low-resolution placeholder for its full-size variant once that has decoded, and only for
    /// images near the viewport. Declared dimensions reserve space until decoding finishes.
    public static let imageUpgradeScript = """
    (function () {
      if (window.__myrssObserver) window.__myrssObserver.disconnect();
      var observer = new IntersectionObserver(function (entries) {
        entries.forEach(function (entry) {
          if (!entry.isIntersecting) return;
          var img = entry.target; observer.unobserve(img);
          var full = img.getAttribute('data-full'); if (!full) return;
          var pre = new Image(); pre.src = full;
          (pre.decode ? pre.decode() : Promise.resolve()).then(function () {
            if (!img.isConnected) return;
            img.src = full;
            img.removeAttribute('data-full');
          }, function () {});
        });
      }, { rootMargin: '800px 0px' });
      window.__myrssObserver = observer;
      document.querySelectorAll('img[data-full]').forEach(function (img) { observer.observe(img); });
    })(); true
    """

    /// Reports `[blockTops, scrollHeight, viewportHeight, contentLength, scrollY, firstVisibleBlock, offsetInBlock, viewportWidth, owner, images, pendingVisibleImages]`.
    public static let positionScript = """
    (function () {
      var sel = 'p,h1,h2,h3,h4,h5,h6,li,pre,blockquote,figure,table,.video';
      var head=parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--head'))||0;
      var y = window.scrollY, tops = [], first = -1, off = 0;
      document.querySelectorAll(sel).forEach(function (el, i) {
        var r = el.getBoundingClientRect(); tops.push(Math.round((r.top + y - head) * 10) / 10);
        if (first < 0 && r.bottom > 1) { first = i; off = Math.max(0, -r.top); }
      });
      if (first < 0) first = Math.max(0, tops.length - 1);
      return [tops, document.documentElement.scrollHeight - head, window.innerHeight, document.body.textContent.length, Math.max(0,y-head), first, off, window.innerWidth, document.documentElement.getAttribute('data-reader-owner') || '', document.images.length, Array.from(document.images).filter(i => { if (i.complete) return false; var r=i.getBoundingClientRect(); return r.bottom > 0 && r.top < window.innerHeight; }).length];
    })()
    """

    public static func document(body: String, fontSize: Double, dark: Bool, lead: String? = nil,
                                embed: VideoEmbed? = nil, topInset: Double = 0,
                                fillsPane: Bool = false) -> String {
        document(body: body, fontSize: fontSize, theme: dark ? .charcoal : .original, lead: lead,
                 embed: embed, topInset: topInset, fillsPane: fillsPane)
    }

    public static func document(body: String, fontSize: Double, theme: ReaderTheme, lead: String? = nil,
                                embed: VideoEmbed? = nil, topInset: Double = 0,
                                fillsPane: Bool = false) -> String {
        let inset = topInset.isFinite ? min(2000, max(0, topInset)) : 0
        let size = fontSize.isFinite ? min(72, max(12, fontSize)) : 17
        let dark = theme.isDark
        let tokens = theme.colors.sorted(by: { $0.key < $1.key }).map { "--\($0.key): \($0.value);" }.joined(separator: " ")
        let column = fillsPane ? "width: 100%; margin: 0;" : """
        width: 100%; max-width: calc(38em + 2 * var(--pad));
        margin: 0 0 0 max(0px, calc((100vw - 38em - 2 * var(--pad)) / 2));
        """
        return """
        <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src myrss-image: data:; style-src 'unsafe-inline'\(embed.map { "; frame-src \($0.frameSource)" } ?? "")">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        /* Layout contract: docs/reader-typography.md. One template for iPhone and Mac. */
        :root { color-scheme: \(dark ? "dark" : "light"); --fs: \(size)px; --pad: 20px; --head: \(Int(inset))px; \(tokens) }
        @media (min-width: 600px) { :root { --pad: 32px; } }
        @media (min-width: 1000px) { :root { --pad: 40px; } }
        *, *::before, *::after { box-sizing: border-box; }
        ::selection { background: var(--selection); }
        html[data-reader-selection] ::selection { background: transparent; }
        html[data-reader-selection] body { position: relative; }
        html[data-reader-selection] body::after {
          content: ""; position: absolute; top: var(--sel-top); left: var(--sel-left);
          width: var(--sel-w); height: var(--sel-h); pointer-events: none; z-index: 2147483647;
          background: var(--reader-rects); mix-blend-mode: var(--selection-blend);
        }
        html { background: var(--background); -webkit-text-size-adjust: 100%; overflow-x: hidden; }
        body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Hiragino Sans GB", "Helvetica Neue", sans-serif;
          font-size: var(--fs); line-height: 1.75; letter-spacing: .015em; text-align: justify;
          color: var(--ink); background: var(--background);
          \(column) padding: calc(.5em + var(--head)) var(--pad) 4.5em; overflow-x: hidden;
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
        em, i, cite, dfn, var, address { font-style: normal; } em, i { font-weight: 600; } strong, b { font-weight: 650; color: var(--ink-strong); }
        img, video, svg { max-width: 100%; height: auto; }
        #content { container-type: inline-size; }
        img { height: auto !important; display: block; margin: 1.4em auto; border-radius: 10px; box-shadow: 0 2px 12px rgba(0, 0, 0, .06); -webkit-touch-callout: default; -webkit-user-select: none; user-select: none; }
        #content :is(img, figcaption, a.myrss-image-link) { width: 100%; }
        #content a.myrss-image-link { display: block; margin: 1.4em auto; border-bottom: 0; }
        #content a.myrss-image-link img { margin: 0 auto; }
        figure { margin-left: 0; margin-right: 0; } figure > img, figure > picture { margin-bottom: .8em; }
        figcaption { margin: -.4em auto 1.4em; color: var(--muted); font-size: .85em; line-height: 1.5; text-align: center; }
        figure[data-layout="image-pair"] { display: flex; flex-wrap: wrap; width: 100%; gap: .65em 12px; margin: 1.4em 0; }
        figure[data-layout="image-pair-item"] { flex: 0 0 100%; margin: 0; }
        figure[data-layout="image-pair-item"] img { margin: 0; }
        figure[data-layout="image-pair-item"] figcaption { margin: .5em auto 0; }
        figcaption[data-layout="image-pair-caption"] { flex: 0 0 100%; margin: 0; }
        @container (min-width: 560px) {
          #content :is(img, figcaption, a.myrss-image-link) { width: 80%; }
          #content :is(figure[data-layout="image-pair"], a.myrss-image-link) :is(img, figcaption) { width: 100%; }
          figure[data-layout="image-pair-item"] { flex: 1 1 0; }
        }
        /* A failed WebKit image with a percentage width otherwise reserves a full square. */
        #content img[data-reader-unavailable] { width: auto !important; }
        .reader-equation, .reader-inline-math { color: inherit; letter-spacing: normal; line-height: normal; }
        .reader-equation { display: block; overflow-x: auto; padding: .3em 0; margin: .9em 0; }
        .reader-equation math { width: max-content; max-width: none; margin: 0 auto; }
        .reader-inline-math { display: inline-block; vertical-align: middle; overflow-x: auto; }
        table { display: block; max-width: 100%; width: max-content; overflow-x: auto; border-collapse: separate; border-spacing: 0; border: 1px solid var(--hairline); border-radius: 10px; overflow-y: hidden; font-size: .94em; -webkit-overflow-scrolling: touch; }
        @media (max-width: 599px) { table { font-size: .9em; } }
        th, td { padding: .58em .85em; text-align: left; vertical-align: top; border: 0; border-bottom: 1px solid var(--hairline); } th { background: var(--surface); color: var(--ink-strong); font-weight: 650; }
        tbody tr:last-child td { border-bottom: 0; } tbody tr:nth-child(even) td { background: var(--surface-subtle); }
        ul li::marker, ol li::marker { color: var(--accent); font-weight: 600; }
        h1, h2, h3 { color: var(--ink-strong); } h1, h2, h3, h4, h5, h6 { line-height: 1.35; margin: 2em 0 .6em; font-weight: 650; letter-spacing: .01em; text-align: left; }
        h1 { font-size: 1.6em; margin: 1.6em 0 .7em; } h2 { font-size: 1.32em; margin: 2.2em 0 .85em; padding-left: .62em; border-left: 3.5px solid var(--accent); } h3 { font-size: 1.13em; margin: 1.8em 0 .55em; }
        h4 { font-size: 1em; color: var(--muted); margin: 1.5em 0 .4em; } h5, h6 { font-size: .95em; color: var(--muted); margin: 1.4em 0 .4em; }
        :is(h1, h2, h3, h4, h5, h6) + :is(h1, h2, h3, h4, h5, h6) { margin-top: .9em; }
        body > :first-child:is(h1, h2, h3, h4, h5, h6) { margin-top: 0; }
        a { color: var(--accent); text-decoration: none; border-bottom: 1px solid var(--link-line); overflow-wrap: anywhere; } a:hover { border-bottom-color: var(--accent); }
        hr { border: 0; height: 1px; background: linear-gradient(90deg, transparent, var(--hairline) 12%, var(--hairline) 88%, transparent); margin: 2.2em 0; }
        code { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: .86em; letter-spacing: 0; background: var(--code-bg); color: var(--code-ink); border: 1px solid var(--accent-border); border-radius: 5px; padding: .08em .36em; }
        pre { padding: 16px 18px; margin: 1.4em 0; border-radius: 12px; background: var(--surface); border: 1px solid var(--hairline); box-shadow: 0 1px 2px rgba(0,0,0,.04); overflow-x: auto; white-space: pre; line-height: 1.55; letter-spacing: 0; -webkit-overflow-scrolling: touch; }
        pre code { background: none; color: var(--ink); border: 0; padding: 0; font-size: .85em; }
        blockquote { margin: 1.4em 0; padding: .85em 1.15em; border-left: 3.5px solid var(--quote-line); background: var(--quote-bg); border-radius: 0 10px 10px 0; color: var(--ink); font-size: .97em; }
        blockquote > :first-child { margin-top: 0; } blockquote > :last-child { margin-bottom: 0; }
        blockquote[data-callout] {
          --label: color-mix(in srgb, var(--tone) 55%, var(--ink));
          border-left: 3px solid var(--tone); padding: .8em 1em;
          background: color-mix(in srgb, var(--tone) 9%, var(--background));
        }
        blockquote[data-callout]::before {
          content: var(--kind); display: block; margin-bottom: .4em; text-align: left;
          color: var(--label); font-size: .85em; font-weight: 650; line-height: 1.4;
        }
        blockquote[data-callout="note"] { --kind: "注"; --tone: #4087db; }
        blockquote[data-callout="tip"] { --kind: "提示"; --tone: #279b73; }
        blockquote[data-callout="important"] { --kind: "重要"; --tone: #9570da; }
        blockquote[data-callout="warning"] { --kind: "警告"; --tone: #cf911e; }
        blockquote[data-callout="caution"] { --kind: "注意"; --tone: #db5963; }
        .video { position: relative; aspect-ratio: 16 / 9; margin: 0 0 .5em; border-radius: 10px; overflow: hidden; background: #000; }
        .video-source { margin: 0 0 1.6em; }
        .video iframe { position: absolute; inset: 0; width: 100%; height: 100%; border: 0; }
        dt { font-weight: 600; } dd { margin: 0 0 .5em 1.4em; }
        kbd { font-family: ui-monospace, "SF Mono", Menlo, monospace; font-size: .8em; padding: .1em .45em; border: 1px solid var(--hairline); border-bottom-width: 2px; border-radius: 5px; }
        mark { background: var(--mark); color: inherit; border-radius: 3px; padding: 0 .15em; }
        mark[data-myrss-find] { background: var(--find-mark); color: var(--find-ink); padding: 0; }
        mark[data-myrss-find-active] { background: var(--find-active); color: var(--find-active-ink); }
        summary { cursor: default; font-weight: 600; } sup, sub { line-height: 0; } iframe { max-width: 100%; }
        p.lead { font-size: .98em; line-height: 1.72; color: var(--muted); background: var(--surface-subtle); border: 1px solid var(--hairline); border-left: 3px solid var(--accent-border); border-radius: 10px; padding: .9em 1.15em; margin: 0 0 1.8em; }
        .hn-meta { font-size: .8em; color: var(--muted); border-top: 1px solid var(--hairline); padding-top: 1em; margin-top: 2.4em; }
        .hn-meta a { color: inherit; }
        \(fillsPane ? ":root { --pad: clamp(20px, 4.5vw, 40px); } body { overflow-wrap: anywhere; } pre { overflow-wrap: normal; }" : "")
        </style></head><body>\(embed.map { "<div class=\"video\"><iframe src=\"\(escape($0.url.absoluteString))\" allowfullscreen allow=\"fullscreen; picture-in-picture; encrypted-media\" referrerpolicy=\"strict-origin-when-cross-origin\"></iframe></div><p class=\"video-source\"><a href=\"\(escape($0.sourceURL.absoluteString))\">在浏览器中打开原视频</a></p>" } ?? "")\(lead.map { "<p class=\"lead\">\(escape($0))</p>" } ?? "")<div id="content">\(body)</div></body></html>
        """
    }
}
