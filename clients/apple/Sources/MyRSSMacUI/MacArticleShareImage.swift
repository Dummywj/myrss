import AppKit
import MyRSSSharedUI
import ImageIO
import MyRSSKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

@MainActor
struct MacArticleShareDocument {
    let title: String
    let html: String

    static func hasContent(_ detail: ArticleDetail, showingTranslation: Bool, showingTranslatedTitle: Bool) -> Bool {
        ArticlePresentation.readerHTML(detail: detail, showTranslation: showingTranslation) != nil
            || !plainText(for: detail).isEmpty
            || !summary(for: detail.article, showingTranslatedTitle: showingTranslatedTitle).isEmpty
    }

    init?(detail: ArticleDetail, showingTranslation: Bool, showingTranslatedTitle: Bool,
          header: ReaderHeaderView.Model, fontSize: Double, titleSize: Double, theme: ReaderTheme, locale: Locale) {
        let article = detail.article
        let summary = Self.summary(for: article, showingTranslatedTitle: showingTranslatedTitle)
        let body: String
        let lead: String?
        if let webHTML = ArticlePresentation.readerHTML(detail: detail, showTranslation: showingTranslation) {
            body = ArticleHTML.proxyImages(in: ArticleHTML.readerBody(html: webHTML),
                                           baseURL: ArticleHTML.browserURL(article.url), loadEagerly: true)
            lead = ArticleContent.lead(detail, summary: summary)
        } else {
            let plainText = Self.plainText(for: detail)
            let text = plainText.isEmpty ? summary : plainText
            guard !text.isEmpty else { return nil }
            body = Self.paragraphs(text)
            lead = plainText.isEmpty ? nil : ArticleContent.lead(detail, summary: summary)
        }

        title = header.title.isEmpty ? "无标题" : header.title
        let date = article.publishedAt?.formatted(ArticleDate.fullFormat.locale(locale))
        let meta = [header.meta, header.badge, date]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let document = ArticleHTML.document(body: body, fontSize: fontSize, theme: theme, lead: lead)
        let markup = """
        <style>
        ::-webkit-scrollbar { display: none; }
        html { overflow-anchor: none; scroll-behavior: auto !important; }
        .share-header { padding: 14px 0 26px; text-align: left; }
        .share-header h1 { font-size: \(titleSize * 1.04)px; font-weight: 700; margin: 0; }
        .share-meta { color: var(--muted); font-size: calc(var(--fs) * .76); margin: 10px 0 0; }
        .share-actions { display: flex; flex-wrap: wrap; gap: 6px 18px; margin-top: 10px;
            color: var(--muted); font-size: 12px; line-height: 1.5; }
        .share-action { display: inline-flex; align-items: center; gap: 4px; white-space: nowrap; }
        .share-action img { width: 1.3em; height: 1em !important; object-fit: contain;
            margin: 0; border-radius: 0; box-shadow: none; }
        </style></head><body>
        <header class="share-header"><h1>\(ArticleHTML.escape(title))</h1>\(
            meta.isEmpty ? "" : "<p class=\"share-meta\">\(ArticleHTML.escape(meta))</p>"
        )\(Self.actionRow(header, dark: theme.isDark))</header>
        """
        html = document.replacingOccurrences(of: "</style></head><body>", with: "</style>" + markup,
                                             range: document.range(of: "</style></head><body>"))
    }

    private static func actionRow(_ header: ReaderHeaderView.Model, dark: Bool) -> String {
        var items = [header.readAction, header.starAction, header.openAction].map { action in
            let renderer = ImageRenderer(content: Image(systemName: action.symbol)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .environment(\.colorScheme, dark ? .dark : .light))
            renderer.scale = 2
            let icon = renderer.cgImage.flatMap {
                NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:])
            }.map { #"<img alt="" src="data:image/png;base64,\#($0.base64EncodedString())">"# } ?? ""
            return """
            <span class="share-action" style="opacity: \(action.opacity)">\(icon)\(ArticleHTML.escape(action.title))</span>
            """
        }
        if let label = header.translationLabel {
            items.append(#"<span class="share-action">\#(ArticleHTML.escape(label))</span>"#)
        }
        return #"<div class="share-actions">\#(items.joined())</div>"#
    }

    private static func summary(for article: Article, showingTranslatedTitle: Bool) -> String {
        ArticlePresentation.displaySummary(for: article, showTranslation: showingTranslatedTitle)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func plainText(for detail: ArticleDetail) -> String {
        guard let text = detail.contentText else { return "" }
        let article = detail.article
        if ArticlePresentation.isVideo(article), ArticleContent.introduction(for: article.url) != nil {
            return ArticleContent.introductionText(detail)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func paragraphs(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        return normalized.replacingOccurrences(of: #"\n[ \t]*\n(?:[ \t]*\n)*"#, with: "\n\n", options: .regularExpression)
            .components(separatedBy: "\n\n").map { "<p>\(ArticleHTML.escape($0))</p>" }.joined()
    }
}

@MainActor
enum MacArticleShareImage {
    private static let width = 760
    private static let scale = 2
    private static let tileHeight = 2400
    private static let maxHeight = 30_000

    enum Failure: Error {
        case layout, height, snapshot, encoding, clipboard, shareAnchor
    }

    struct Rendered {
        let png: Data
        let height: Int
    }

    static func render(_ document: MacArticleShareDocument, client: APIClient?) async throws -> Rendered {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController.addUserScript(WKUserScript(source: ArticleHTML.readerContentScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.websiteDataStore = .nonPersistent()
        let imageHandler = ImageSchemeHandler()
        imageHandler.client = client
        configuration.setURLSchemeHandler(imageHandler, forURLScheme: "myrss-image")

        let frame = NSRect(x: 0, y: 0, width: width, height: tileHeight)
        let web = WKWebView(frame: frame, configuration: configuration)
        // Attach a backing store for WebKit snapshots without ordering the window onscreen.
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.contentView = web
        defer {
            web.stopLoading()
            window.contentView = nil
        }
        web.loadHTMLString(document.html, baseURL: nil)

        let height = try await settledHeight(in: web)
        guard (1...maxHeight).contains(height) else { throw Failure.height }
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width * scale, height: height * scale,
                                     bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure.encoding }
        canvas.interpolationQuality = .high

        for top in stride(from: 0, to: height, by: tileHeight) {
            try Task.checkCancellation()
            let length = min(tileHeight, height - top)
            let y = try await web.evaluateJavaScript("window.scrollTo(0, \(top)); window.scrollY",
                                                     in: nil, contentWorld: .defaultClient) as? Double
            guard let y, y <= Double(top), Double(top + length) - y <= Double(tileHeight) else {
                throw Failure.snapshot
            }
            let snapshot = WKSnapshotConfiguration()
            // WebKit clamps scrolling at the bottom, so the final slice can start inside the viewport.
            snapshot.rect = CGRect(x: 0, y: Double(top) - y, width: Double(width), height: Double(length))
            snapshot.snapshotWidth = NSNumber(value: Double(width * scale) / window.backingScaleFactor)
            snapshot.afterScreenUpdates = true
            let tile = try await web.takeSnapshot(configuration: snapshot)
            try autoreleasepool {
                var rect = CGRect(origin: .zero, size: tile.size)
                guard let bitmap = tile.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
                    throw Failure.snapshot
                }
                canvas.draw(bitmap, in: CGRect(x: 0, y: (height - top - length) * scale,
                                               width: width * scale, height: length * scale))
            }
        }

        try Task.checkCancellation()
        let png = try await encode(canvas)
        return Rendered(png: png, height: height)
    }

    private static func settledHeight(in web: WKWebView) async throws -> Int {
        let measure = """
        (() => {
            if (!document.querySelector('body > .share-header')) return [0, -1];
            const images = Array.from(document.images);
            if (globalThis.shareImagesDecoded === undefined) {
                globalThis.shareImagesDecoded = false;
                images.forEach(image => { image.decoding = 'sync'; });
                Promise.allSettled(images.map(image => image.decode()))
                    .then(() => { globalThis.shareImagesDecoded = true; });
            }
            const height = Math.max(document.body.offsetHeight,
                document.documentElement.scrollHeight > innerHeight ? document.documentElement.scrollHeight : 0);
            return [height, globalThis.shareImagesDecoded && images.every(image => image.complete) ? 0 : 1];
        })()
        """
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(9)
        var previousHeight: Int?
        while clock.now < deadline {
            try Task.checkCancellation()
            if let metrics = try? await web.evaluateJavaScript(measure, in: nil, contentWorld: .defaultClient) as? [Int],
               metrics.count == 2, metrics[0] > 0, metrics[1] == 0 {
                if previousHeight == metrics[0] { return metrics[0] }
                previousHeight = metrics[0]
            } else {
                previousHeight = nil
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        // Freeze unresolved images so a late response cannot move the article between snapshots.
        _ = try await web.evaluateJavaScript("""
        Array.from(document.images).filter(image => !image.complete).forEach(image => {
            image.removeAttribute('srcset');
            image.removeAttribute('src');
        }); true
        """, in: nil, contentWorld: .defaultClient)
        guard let metrics = try await web.evaluateJavaScript(measure, in: nil, contentWorld: .defaultClient) as? [Int],
              metrics.count == 2, metrics[0] > 0 else { throw Failure.layout }
        web.stopLoading()
        return metrics[0]
    }

    private nonisolated static func encode(_ canvas: CGContext) async throws -> Data {
        let data = NSMutableData()
        guard let image = canvas.makeImage(),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure.encoding }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw Failure.encoding }
        return data as Data
    }

    static func copy(_ png: Data, to pasteboard: NSPasteboard) throws {
        guard let image = NSImage(data: png) else { throw Failure.clipboard }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([image]), pasteboard.setData(png, forType: .png) else {
            throw Failure.clipboard
        }
    }

    static func filename(for title: String) -> String {
        let unsafe = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let dotsAndWhitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))
        let clean = title.components(separatedBy: unsafe).joined(separator: " ")
            .trimmingCharacters(in: dotsAndWhitespace)
        var name = ""
        var bytes = 0
        for character in clean {
            let count = String(character).utf8.count
            guard bytes + count <= 240 else { break }
            name.append(character)
            bytes += count
        }
        name = name.trimmingCharacters(in: dotsAndWhitespace)
        return (name.isEmpty ? "无标题" : name) + ".png"
    }

    static func temporaryFile(_ png: Data, filename: String) throws -> URL {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(filename)
        do {
            try png.write(to: file, options: .atomic)
            return file
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }
}
