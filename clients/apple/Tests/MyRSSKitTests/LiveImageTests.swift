#if os(macOS)
import Foundation
import ImageIO
import Testing
@testable import MyRSSKit

/// Real-server check of the progressive image path. Runs only with MYRSS_LIVE=1 and a stored credential;
/// the token is read programmatically and never printed.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["MYRSS_LIVE"] == "1"))
struct LiveImageTests {
    static let server = "https://local.xinsuanzhiqing.com/myrss"

    /// Mirrors what WebKit does with the attribute and what ReaderWebHost's scheme handler does with the URL.
    static func resolve(_ attribute: String) -> String? {
        let value = attribute.replacingOccurrences(of: "&amp;", with: "&")
        guard let url = URL(string: value) else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value
    }

    static func attributes(_ name: String, in html: String) -> [String] {
        let regex = try! NSRegularExpression(pattern: "\\b\(name)=\"([^\"]*)\"")
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap {
            Range($0.range(at: 1), in: html).map { String(html[$0]) }
        }
    }

    @Test func realArticlesDecodeEveryImage() async throws {
        let token = try #require(try FileTokenStore().readToken())
        let client = APIClient(endpoint: try ServerEndpoint(parsing: Self.server), token: token)
        let wanted = (ProcessInfo.processInfo.environment["MYRSS_LIVE_QUERY"] ?? "SemiAnalysis,Godbolt")
            .split(separator: ",").map { String($0).lowercased() }
        var ids: [String] = []
        var cursor: String?
        for _ in 0..<6 where ids.count < 3 {
            let page = try await client.articles(cursor: cursor, limit: 100)
            for item in page.items where ids.count < 3 {
                let haystack = (item.title + " " + (item.url ?? "") + " " + (item.author ?? "")).lowercased()
                if wanted.contains(where: haystack.contains) || ids.count < 1 && item.contentHtml?.contains("/api/v1/images/") == true {
                    if !ids.contains(item.id) { ids.append(item.id) }
                }
            }
            cursor = page.nextCursor
            if cursor == nil { break }
        }
        #expect(!ids.isEmpty)
        var total = 0, decoded = 0
        for id in ids {
            let detail = try await client.article(id: id)
            let html = detail.availableChineseHTML ?? detail.contentHtml ?? ""
            let body = ArticleHTML.proxyImages(in: ArticleHTML.readerBody(html: html), baseURL: URL(string: detail.article.url ?? ""),
                                               placeholderWidth: ImageVariants.placeholderWidth,
                                               finalWidth: ImageVariants.finalWidth(paneWidth: 700))
            let sources = Self.attributes("src", in: body).filter { $0.hasPrefix("myrss-image:") }
                + Self.attributes("data-full", in: body)
            var articleDecoded = 0
            let tags = try! NSRegularExpression(pattern: "(?is)<img\\b[^>]*>")
            for m in tags.matches(in: body, range: NSRange(body.startIndex..., in: body)) {
                let tag = String(body[Range(m.range, in: body)!])
                if !tag.contains("src=\"myrss-image:") { print("LIVE unproxied \(tag.prefix(300))") }
            }
            let pictures = body.components(separatedBy: "<source").count - 1
            print("LIVE source-tags \(pictures)")
            for attribute in sources {
                total += 1
                guard let source = Self.resolve(attribute) else { print("LIVE bad-url \(attribute.prefix(120))"); continue }
                do {
                    let (data, mime) = try await client.imageData(for: source)
                    if let image = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(image) > 0,
                       CGImageSourceCreateImageAtIndex(image, 0, nil) != nil {
                        decoded += 1; articleDecoded += 1
                    } else { print("LIVE undecodable \(mime) \(source.prefix(120))") }
                } catch { print("LIVE fail \(error) \(source.prefix(120))") }
            }
            print("LIVE article \(id) \(detail.article.title.prefix(40)): \(articleDecoded)/\(sources.count)")
        }
        print("LIVE TOTAL decoded \(decoded)/\(total) across \(ids.count) articles")
        #expect(decoded == total && total > 0)
    }
}
#endif

#if os(macOS)
import AppKit
import WebKit
@testable import MyRSSMacUI

@Suite(.enabled(if: ProcessInfo.processInfo.environment["MYRSS_LIVE"] == "1"))
@MainActor
struct LiveWebKitImageTests {
    /// The real shared web view, real client, real article: every image must be decoded by WebKit itself.
    @Test func webKitLoadsEveryImageOfRealArticles() async throws {
        let token = try #require(try FileTokenStore().readToken())
        let client = APIClient(endpoint: try ServerEndpoint(parsing: LiveImageTests.server), token: token)
        var ids: [String] = []
        var cursor: String?
        for _ in 0..<6 where ids.count < 3 {
            let page = try await client.articles(cursor: cursor, limit: 100)
            for item in page.items where ids.count < 3 {
                let haystack = (item.title + " " + (item.url ?? "") + " " + (item.author ?? "")).lowercased()
                if ["semianalysis", "godbolt"].contains(where: haystack.contains) { ids.append(item.id) }
            }
            cursor = page.nextCursor
            if cursor == nil { break }
        }
        #expect(!ids.isEmpty)
        let host = ReaderWebHost.isolatedForTests()
        host.client = client
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        host.web.frame = window.contentView!.bounds
        window.contentView!.addSubview(host.web)
        defer { host.web.removeFromSuperview() }
        var loadedTotal = 0, total = 0
        for id in ids {
            let detail = try await client.article(id: id)
            let html = detail.availableChineseHTML ?? detail.contentHtml ?? ""
            host.apply(ReaderWebContent(id: id, html: html, lead: nil, embed: nil, baseURL: URL(string: detail.article.url ?? ""), fontSize: 17, theme: .original), paneWidth: 700)
            var count = 0, loaded = 0
            for _ in 0..<600 {
                _ = try? await host.web.evaluateJavaScript("document.querySelectorAll('img').forEach(i => i.loading = 'eager'); true")
                count = (try? await host.web.evaluateJavaScript("document.images.length")) as? Int ?? 0
                loaded = (try? await host.web.evaluateJavaScript("Array.from(document.images).filter(i => i.complete && i.naturalWidth > 0).length")) as? Int ?? 0
                if count > 0, loaded == count { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            print("LIVEWK article \(id): WebKit loaded \(loaded)/\(count)")
            loadedTotal += loaded; total += count
        }
        print("LIVEWK TOTAL \(loadedTotal)/\(total)")
        #expect(total > 0 && loadedTotal == total)
    }
}
#endif
