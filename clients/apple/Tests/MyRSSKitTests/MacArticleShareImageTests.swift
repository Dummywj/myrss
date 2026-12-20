#if os(macOS)
import AppKit
import ImageIO
import Testing
import Vision
import WebKit
@testable import MyRSSKit
import MyRSSSharedUI
@testable import MyRSSMacUI

@MainActor
@Suite
struct MacArticleShareImageTests {
    @Test(arguments: [false, true])
    func rendersLongArticleWithoutChangingLiveReader(dark: Bool) async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let window = NSWindow(contentRect: CGRect(x: -20_000, y: -20_000, width: 760, height: 500),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host.web
            defer { window.contentView = nil }
            host.apply(ReaderWebContent(id: "share-live-\(dark)", html: String(repeating: "<p>Live reader position</p>", count: 80),
                                        fontSize: 17, theme: dark ? .charcoal : .original), paneWidth: 760)
            for _ in 0..<100 {
                let y = try? await host.web.evaluateJavaScript("window.scrollTo(0, 480); window.scrollY") as? Int
                if y == 480, host.scroll.offset == 480 { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            let liveY = try #require(try await host.web.evaluateJavaScript("window.scrollY") as? Int)
            #expect(liveY == 480)
            let liveOffset = host.scroll.offset
            let mutations = host.documentMutationCount

            let redImage = try solidPNG()
            let fixture = ArticleHTTPFixture { request in
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
                return (200, ["Content-Type": "image/png"], redImage)
            }
            defer { fixture.close() }

            let document = try #require(makeDocument(tallDetail(), translated: true, theme: dark ? .charcoal : .original))
            #expect(document.html.contains("测试长图标题"))
            #expect(document.html.contains("张三 · 知乎 · 回答 · 2 Dec 2026"))
            #expect(document.html.contains(#"<p class="lead">中文导语"#))
            #expect(document.html.contains("Haiku 总结"))
            #expect(document.html.contains("myrss-image://"))
            for excluded in ["<button", "myrss-action:", "loading=", "data-full"] {
                #expect(!document.html.contains(excluded))
            }

            let rendered = try await MacArticleShareImage.render(document, client: fixture.client)
            let image = try decode(rendered.png)
            #expect(image.width == 1520)
            #expect(image.height > 10_000)
            #expect(abs(image.height - rendered.height * 2) <= 4)
            #expect(fixture.requests.contains { $0.url?.path.hasSuffix("/api/v1/images/share.png") == true && $0.url?.query == nil })

            let bitmap = NSBitmapImageRep(cgImage: image)
            let background = try #require(bitmap.colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB))
            #expect(abs(background.redComponent - (dark ? 28.0 : 251.0) / 255) < 0.05)
            #expect(containsInk(in: bitmap, y: 40..<160, background: background))
            #expect(containsInk(in: bitmap, y: (image.height / 2 - 130)..<(image.height / 2 + 130), background: background))
            #expect(containsInk(in: bitmap, y: (image.height - 450)..<(image.height - 165), background: background))

            // A two-color strip changes color exactly at each tile boundary.
            for seam in [4800, 9600] {
                for row in [seam - 2, seam - 1, seam, seam + 1] {
                    let pixel = try #require(bitmap.colorAt(x: 1410, y: row)?.usingColorSpace(.sRGB))
                    if row < seam { #expect(pixel.greenComponent > 0.6 && pixel.blueComponent < 0.4) }
                    else { #expect(pixel.blueComponent > 0.85 && pixel.greenComponent < 0.4) }
                }
            }
            // The image starts well below the first viewport, so red pixels confirm that it loaded eagerly.
            #expect(stride(from: 4800, to: 9600, by: 16).contains { row in
                guard let color = bitmap.colorAt(x: 760, y: row)?.usingColorSpace(.sRGB) else { return false }
                return color.redComponent > 0.9 && color.greenComponent < 0.2 && color.blueComponent < 0.2
            })

            #expect(host.documentMutationCount == mutations)
            #expect(host.scroll.offset == liveOffset)
            #expect(try await host.web.evaluateJavaScript("window.scrollY") as? Int == liveY)
        }
    }

    @Test(arguments: [false, true])
    func rendersStaticReaderActionsInPNG(dark: Bool) async throws {
        let detail = try detail(summary: "Fixture article body.")
        let header = ReaderHeaderView.Model(
            title: "Article share fixture", meta: dark ? "" : "The Atlantic · Ali Breland · Ideas",
            badge: nil, isRead: dark, isStarred: dark, canOpen: !dark, translationLabel: dark ? nil : "查看原文")
        let document = try #require(MacArticleShareDocument(
            detail: detail, showingTranslation: !dark, showingTranslatedTitle: !dark, header: header,
            fontSize: 17, titleSize: 24, theme: dark ? .charcoal : .original, locale: Locale(identifier: "en_GB")))
        let rendered = try await MacArticleShareImage.render(document, client: nil)
        if let path = ProcessInfo.processInfo.environment["MYRSS_SHARE_SNAPSHOTS"] {
            let name = dark ? "share-actions-dark.png" : "share-actions-light.png"
            try rendered.png.write(to: URL(fileURLWithPath: path).appendingPathComponent(name))
        }

        let image = try decode(rendered.png)
        let crop = try #require(image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: 340)))
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["zh-Hans", "en-GB"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: crop).perform([request])
        let observations = try #require(request.results)
        let text = observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: " ")
        let compactText = text.filter { !$0.isWhitespace }
        for label in [header.readAction.title, header.starAction.title, header.openAction.title] {
            #expect(compactText.contains(label), "OCR: \(text)")
        }
        if dark {
            #expect(!compactText.contains("查看原文"))
            #expect(!text.contains("Ali Breland"))
        } else {
            #expect(compactText.contains("查看原文"), "OCR: \(text)")
            #expect(document.html.contains("Ali Breland"))
            #expect(text.contains("The Atlantic"))
            #expect(document.html.contains("The Atlantic · Ali Breland · Ideas"))
            #expect(text.range(of: #"\b[Il]deas\b"#, options: .regularExpression) != nil, "OCR: \(text)")
        }

        // Check that each symbol is actually painted to the left of its label in the exported PNG.
        let bitmap = NSBitmapImageRep(cgImage: crop)
        let background = try #require(bitmap.colorAt(x: 4, y: 4)?.usingColorSpace(.sRGB)).redComponent
        for action in [header.readAction, header.starAction, header.openAction] {
            let (recognized, range) = try #require(observations.lazy.compactMap { observation in
                guard let candidate = observation.topCandidates(1).first,
                      let range = candidate.string.range(of: action.title) else { return nil as (VNRecognizedText, Range<String.Index>)? }
                return (candidate, range)
            }.first)
            let box = try #require(try recognized.boundingBox(for: range)).boundingBox
            let left = Int(box.minX * Double(crop.width))
            let centerY = Int((1 - box.midY) * Double(crop.height))
            let contrast = ((centerY - 10)...(centerY + 10)).flatMap { y in
                ((left - 33)...(left - 7)).compactMap { x -> CGFloat? in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return nil }
                    return abs(color.redComponent - background)
                }
            }.max() ?? 0
            #expect(contrast > 0.12, "No visible \(action.symbol) pixels")
            if !action.isEnabled { #expect(contrast < 0.3, "Disabled symbol is not muted") }
        }
    }

    @Test func exportsOriginalPlainTextAndSummaryOnly() async throws {
        let original = try #require(makeDocument(tallDetail(), translated: false))
        #expect(original.html.contains("Original headline"))
        #expect(original.html.contains(#"<p class="lead">Original lead"#))
        #expect(original.html.contains("Original article body"))
        #expect(!original.html.contains("中文导语"))
        #expect(original.html.contains("查看译文"))
        #expect(!original.html.contains("查看原文"))

        let plain = try detail(summary: "Short summary", text: "First <paragraph>\r\n\r\nSecond & final")
        let plainDocument = try #require(makeDocument(plain, translated: false))
        #expect(plainDocument.html.contains("<p>First &lt;paragraph&gt;</p><p>Second &amp; final</p>"))
        let summary = try detail(summary: "Summary only")
        let summaryDocument = try #require(makeDocument(summary, translated: false))
        #expect(summaryDocument.html.contains("<p>Summary only</p>"))
        let short = try await MacArticleShareImage.render(summaryDocument, client: nil)
        #expect(try decode(short.png).height < 1000)

        let empty = try detail(summary: " \t ")
        #expect(!MacArticleShareDocument.hasContent(empty, showingTranslation: false, showingTranslatedTitle: false))
        #expect(makeDocument(empty, translated: false) == nil)
    }

    @Test func sharesOnlyWhenTheSelectedLanguageHasContent() throws {
        let translated = try detail(summary: "", chineseHTML: "<p>中文正文</p>")
        #expect(ArticlePresentation.hasDistinctTranslation(detail: translated))
        #expect(MacArticleShareDocument.hasContent(translated, showingTranslation: true, showingTranslatedTitle: true))
        #expect(makeDocument(translated, translated: true) != nil)
        #expect(!MacArticleShareDocument.hasContent(translated, showingTranslation: false, showingTranslatedTitle: false))
        #expect(makeDocument(translated, translated: false) == nil)
    }

    @Test func copiesPNGAndProvidesShareableFile() throws {
        let png = try solidPNG()
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try MacArticleShareImage.copy(png, to: pasteboard)
        let copied = try #require(pasteboard.data(forType: .png))
        #expect(copied == png)
        #expect(try decode(copied).width == 520)
        #expect(NSImage(pasteboard: pasteboard) != nil)

        let file = try MacArticleShareImage.temporaryFile(png, filename: "文章.png")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        #expect(try Data(contentsOf: file) == png)
        let services = NSSharingService.sharingServices(forItems: [file])
        #expect(!services.isEmpty)
    }

    @Test func sanitizesFilenames() {
        #expect(MacArticleShareImage.filename(for: " A/B:\tC\u{0000} ") == "A B  C.png")
        #expect(MacArticleShareImage.filename(for: "../:") == "无标题.png")
        #expect(MacArticleShareImage.filename(for: "") == "无标题.png")
        let longName = MacArticleShareImage.filename(for: String(repeating: "篇", count: 200))
        #expect(longName == String(repeating: "篇", count: 80) + ".png")
    }

    @Test func exportsCustomPaperAndSize() throws {
        let document = try #require(makeDocument(tallDetail(), translated: true, theme: .sepia, size: 22))
        #expect(document.html.contains("--background: #f5efe2"))
        #expect(document.html.contains("--fs: 22.0px"))
        #expect(document.html.contains("font-size: \(ReaderLayout.titleSize(fontSize: 22) * 1.04)px"))
    }

    private func makeDocument(_ detail: ArticleDetail, translated: Bool, theme: ReaderTheme = .original,
                              size: Double = 17) -> MacArticleShareDocument? {
        let article = detail.article
        let header = ReaderHeaderView.Model(
            title: ArticlePresentation.displayTitle(for: article, showTranslation: translated),
            meta: "张三 · 知乎", badge: ArticlePresentation.typeBadge(for: article),
            isRead: article.isRead, isStarred: article.isStarred, canOpen: true,
            translationLabel: ArticlePresentation.hasDistinctTranslation(detail: detail)
                ? (translated ? "查看原文" : "查看译文") : nil)
        return MacArticleShareDocument(detail: detail, showingTranslation: translated, showingTranslatedTitle: translated,
                                       header: header, fontSize: size, titleSize: ReaderLayout.titleSize(fontSize: size), theme: theme,
                                       locale: Locale(identifier: "en_GB"))
    }

    private func tallDetail() throws -> ArticleDetail {
        let paragraph = "<p>这是用来验证阅读排版的一段正文，包含中文标点、加粗内容与自然换行。文章继续向下延伸。</p>"
        let markers = """
        <style>
        #seam-one, #seam-two { position: absolute; left: 700px; width: 10px; height: 20px;
            background: linear-gradient(#01b042 50%, #1243fe 50%); }
        #seam-one { top: 2390px; } #seam-two { top: 4790px; }
        </style>
        <div id="seam-one">​</div><div id="seam-two">​</div>
        """
        let html = markers + String(repeating: paragraph, count: 42)
            + #"<img src="/api/v1/images/share.png" loading=lazy data-full="old" width="520" height="440" alt="内嵌图片">"#
            + String(repeating: paragraph, count: 43)
            + "<h2>Haiku 总结</h2><p>这段总结出现在文章末尾。</p><ul><li>最后的要点。</li></ul>"
        return try detail(summary: "Original lead", html: "<p>Original article body for the language toggle.</p>", chineseHTML: html)
    }

    private func detail(summary: String, text: String? = nil, html: String? = nil, chineseHTML: String? = nil) throws -> ArticleDetail {
        var article: [String: Any] = [
            "id": "share-fixture", "feed_id": "feed", "title": "Original headline", "title_zh": "测试长图标题",
            "url": "https://www.zhihu.com/question/1/answer/2", "author": "张三", "published_at": "2026-12-02T12:00:00Z",
            "first_seen_at": "2026-12-02T12:00:00Z", "summary": summary,
            "is_read": false, "is_starred": true, "content_source": "feed",
            "content_text": text as Any? ?? NSNull(), "content_html": html as Any? ?? NSNull(),
            "content_html_zh": chineseHTML as Any? ?? NSNull(),
        ]
        if chineseHTML != nil { article["summary_zh"] = "中文导语" }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ArticleDetail.self, from: JSONSerialization.data(withJSONObject: article))
    }

    private func solidPNG() throws -> Data {
        let canvas = try #require(CGContext(data: nil, width: 520, height: 440, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: 520, height: 440))
        let image = try #require(canvas.makeImage())
        return try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    }

    private func decode(_ png: Data) throws -> CGImage {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    private func containsInk(in bitmap: NSBitmapImageRep, y: Range<Int>, background: NSColor) -> Bool {
        stride(from: y.lowerBound, to: y.upperBound, by: 3).contains { row in
            stride(from: 100, to: 1300, by: 3).contains { column in
                guard let color = bitmap.colorAt(x: column, y: row)?.usingColorSpace(.sRGB) else { return false }
                return abs(color.redComponent - background.redComponent) > 0.15
                    || abs(color.greenComponent - background.greenComponent) > 0.15
            }
        }
    }
}
#endif
