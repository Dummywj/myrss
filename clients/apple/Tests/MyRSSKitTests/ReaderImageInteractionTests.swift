#if os(macOS)
import AppKit
import WebKit
import Testing
@testable import MyRSSKit
import MyRSSSharedUI
@testable import MyRSSMacUI

@Suite("Reader image and text interactions", .serialized)
@MainActor
struct ReaderImageInteractionTests {
    @Test func linkedImageOpensOnceAfterBodySwapAndTemplateReload() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let png = ImageSchemeRegressionTests.png()
            let fixture = HTTPFixture { _ in
                (200, ["Content-Type": "image/png"], png)
            }
            defer { fixture.close() }
            host.client = fixture.client
            var sources: [String] = []
            var links: [URL] = []
            host.onImage = { sources.append($0.source) }
            host.open = { links.append($0) }
            defer { host.onImage = { _ in }; host.open = { _ in }; host.client = nil }
            let window = mount(host)
            defer { host.web.removeFromSuperview(); _ = window }

            // The first two bodies reuse a document; the third reloads its color template.
            for (index, dark) in [false, false, true].enumerated() {
                let marker = "image-body-\(index)"
                host.apply(.init(id: marker,
                    html: "<p>\(marker)</p><a href=\"https://example.com/article\"><img width=\"1200\" height=\"600\" src=\"/api/v1/images/\(index).png\"></a>",
                    baseURL: nil, fontSize: 17, theme: dark ? .charcoal : .original), paneWidth: 700)
                try await wait { (try? await evaluate(host, "document.body.textContent.includes('\(marker)') && window.myrssImageClickInstalled === true")) as? Bool == true }
                let cancelled = try await evaluate(host, "!document.querySelector('#content img').dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true}))") as? Bool
                #expect(cancelled == true)
                try await wait { sources.count == index + 1 }
                let source = try #require(sources.last)
                let components = try #require(URLComponents(string: source))
                #expect(components.scheme == "myrss-image")
                let proxied = try #require(components.queryItems?.first(where: { $0.name == "url" })?.value)
                #expect(ImageVariants.original(proxied) == "/api/v1/images/\(index).png")
                #expect(links.isEmpty, "A linked image opens the viewer instead of its enclosing link")
                try await wait {
                    (try? await evaluate(host, "document.querySelector('#content img').naturalWidth > 0")) as? Bool == true
                }
            }
            #expect(sources.count == 3, "Repeated installation must not duplicate click callbacks")
        }
    }

    @Test func tappingEitherPairItemKeepsItsPositionInTheEntireArticle() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let window = mount(host)
            defer { host.web.removeFromSuperview(); _ = window }
            var taps: [ReaderImageGallery] = []
            host.onImage = { taps.append($0) }
            defer { host.onImage = { _ in } }
            host.apply(.init(id: "pair", html: """
                <img src="/api/v1/images/before.png">
                <figure data-layout="image-pair">
                  <figure data-layout="image-pair-item"><img src="/api/v1/images/same.png"></figure>
                  <figure data-layout="image-pair-item"><img src="/api/v1/images/same.png"></figure>
                </figure>
                <img src="/api/v1/images/after.png">
                """, baseURL: nil, fontSize: 17, theme: .original), paneWidth: 700)
            try await wait { (try? await evaluate(host, "window.myrssImageClickInstalled === true")) as? Bool == true }
            _ = try await evaluate(host, "document.querySelectorAll('figure img').forEach(img => img.click()); true")
            try await wait { taps.count == 2 }
            #expect(taps.map(\.index) == [1, 2])
            var gallery = try #require(taps.first)
            let movedBack = gallery.move(by: -1)
            #expect(movedBack)
            #expect(ReaderImageActions.resolveSource(gallery.source)?.canonicalSource == "/api/v1/images/before.png")
            let beforeStart = gallery.move(by: -1)
            #expect(!beforeStart)
            for _ in 0..<3 {
                let advanced = gallery.move(by: 1)
                #expect(advanced)
            }
            #expect(ReaderImageActions.resolveSource(gallery.source)?.canonicalSource == "/api/v1/images/after.png")
            let pastEnd = gallery.move(by: 1)
            #expect(!pastEnd)
        }
    }

    @Test func summaryTextRemainsSelectableAndOrdinaryLinksOpenInBrowser() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            var links: [URL] = []
            var images: [String] = []
            host.open = { links.append($0) }
            host.onImage = { images.append($0.source) }
            defer { host.onImage = { _ in }; host.open = { _ in } }
            let window = mount(host)
            defer { host.web.removeFromSuperview(); _ = window }
            host.apply(.init(id: "text-interactions", html: "<p>中文正文😀</p><section><h2>Haiku 总结</h2><p>总结内容</p></section><a href=\"https://example.com/source\">来源链接</a>",
                             baseURL: nil, fontSize: 17, theme: .original), paneWidth: 700)
            try await wait { (try? await evaluate(host, "window.myrssImageClickInstalled === true")) as? Bool == true }
            let selected = try await evaluate(host, """
                const text = document.querySelector('#content p');
                const range = document.createRange(); range.selectNodeContents(text);
                const selection = getSelection(); selection.removeAllRanges(); selection.addRange(range);
                selection.toString();
                """) as? String
            #expect(selected == "中文正文😀")
            #expect(try await evaluate(host, "getComputedStyle(document.querySelector('#content p')).webkitUserSelect") as? String != "none")
            #expect(try await evaluate(host, "document.querySelector('#content h2').textContent") as? String == "Haiku 总结")
            _ = try await evaluate(host, "document.querySelector('#content a').click(); true")
            try await wait { !links.isEmpty }
            #expect(links.map(\.absoluteString) == ["https://example.com/source"])
            #expect(images.isEmpty)
            #expect(try await evaluate(host, "document.querySelector('#content h2').textContent") as? String == "Haiku 总结")
        }
    }

    @Test func videoNewWindowOpensExactlyOnceWithoutNavigatingTheReader() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            var videoURLs: [URL] = []
            var ordinaryURLs: [URL] = []
            host.openVideo = { videoURLs.append($0) }
            host.open = { ordinaryURLs.append($0) }
            let window = mount(host)
            defer { host.web.removeFromSuperview(); _ = window }
            host.apply(.init(id: "video-popup", html: """
                <p id="reader-marker">正文</p>
                <a target="_blank" href="https://www.bilibili.com/video/BV123/?p=2&amp;t=393">视频</a>
                """, baseURL: nil, fontSize: 17, theme: .original), paneWidth: 700)
            try await wait { (try? await evaluate(host, "window.myrssImageClickInstalled === true")) as? Bool == true }
            _ = try await evaluate(host, "document.querySelector('#content a').click(); true")
            try await wait { !videoURLs.isEmpty }
            #expect(videoURLs.map(\.absoluteString) == ["https://www.bilibili.com/video/BV123/?p=2&t=393"])
            #expect(ordinaryURLs.isEmpty)
            #expect(try await evaluate(host, "document.querySelector('#reader-marker').textContent") as? String == "正文")
        }
    }

    @Test func activeImageTracksBothKindsOfImagesAndClearsForText() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            let window = mount(host)
            defer { host.web.removeFromSuperview(); _ = window }
            host.apply(.init(id: "active-image", html: """
                <p id='prose'>Selectable text</p><img id='plain' src='/api/v1/images/plain.webp'>
                <a href='https://example.com/image'><img id='linked' src='/api/v1/images/linked.webp'></a>
                <a href='https://example.com/mixed'><img id='mixed' src='/api/v1/images/mixed.webp'> Caption text</a>
                <a id='ordinary' href='https://example.com/source'>Source link</a>
                """, baseURL: nil, fontSize: 17, theme: .original), paneWidth: 700)
            try await wait { (try? await evaluate(host, "typeof window.__myrssGetActiveImage === 'function'")) as? Bool == true }
            #expect(try await evaluate(host, "document.querySelector('a[href=\"https://example.com/mixed\"]')?.textContent.trim()") as? String == "Caption text")
            #expect(try await evaluate(host, "document.querySelector('a[href=\"https://example.com/mixed\"] img#mixed') != null") as? Bool == true)
            for (id, event) in [("plain", "touchstart"), ("linked", "pointerdown"), ("mixed", "touchstart"), ("prose", "touchstart"), ("ordinary", "pointerdown")] {
                let result = try await evaluate(host, """
                    document.querySelector('#\(id)').dispatchEvent(new Event('\(event)', {bubbles:true}));
                    window.__myrssGetActiveImage() ?? 'null';
                    """) as? String
                if id == "plain" || id == "linked" || id == "mixed" {
                    #expect(result.flatMap(ReaderImageActions.resolveSource)?.canonicalSource == "/api/v1/images/\(id).webp")
                } else {
                    #expect(result == "null")
                }
            }
            #expect(try await evaluate(host, "getComputedStyle(document.querySelector('#plain')).webkitUserSelect") as? String == "none")
            var opened = false
            host.onImage = { _ in opened = true }
            let cancelled = try await evaluate(host, """
                window.__myrssSuppressImageClick = true;
                !document.querySelector('#linked').dispatchEvent(new MouseEvent('click', {bubbles:true, cancelable:true}));
                """) as? Bool
            #expect(cancelled == true)
            #expect(!opened)
            _ = try await evaluate(host, "document.querySelector('#linked').dispatchEvent(new Event('pointerdown')); document.querySelector('#linked').click(); true")
            try await wait { opened }
        }
    }

    @Test func imageOnlyLinkBoxesHugImagesAndWhitespaceClicksAreCancelled() async throws {
        try await withSharedHost {
            let host = ReaderWebHost.isolatedForTests()
            var links: [URL] = []
            host.open = { links.append($0) }
            defer { host.open = { _ in } }
            let window = mount(host)
            defer { host.web.removeFromSuperview(); _ = window }
            host.apply(.init(id: "image-link-bounds", html: """
                <figure><a href="https://example.com/figure"><img id="figure-image" width="240" height="120" src="/api/v1/images/figure.png"></a><figcaption>图注</figcaption></figure>
                <p><a href="https://example.com/paragraph"><img id="paragraph-image" width="240" height="120" src="/api/v1/images/paragraph.png"></a></p>
                <p><a id="captioned" href="https://example.com/captioned"><img width="240" height="120" src="/api/v1/images/captioned.png">图片说明</a></p>
                """, baseURL: nil, fontSize: 17, theme: .original), paneWidth: 700)
            try await wait { (try? await evaluate(host, "window.myrssImageClickInstalled === true && document.querySelector('#paragraph-image').getBoundingClientRect().width > 0")) as? Bool == true }

            let bounds = try await evaluate(host, """
                (() => {
                  const image = document.querySelector('#figure-image');
                  const link = image.closest('a');
                  const rect = image.getBoundingClientRect();
                  const cancelled = !link.dispatchEvent(new MouseEvent('click', {
                    bubbles: true, cancelable: true, clientX: rect.left - 2, clientY: rect.top + rect.height / 2
                  }));
                  return [link.classList.contains('myrss-image-link'), link.getBoundingClientRect().width,
                          rect.width, cancelled, document.querySelector('#captioned').classList.contains('myrss-image-link')];
                })()
                """) as? [Any] ?? []
            #expect(bounds.first as? Bool == true)
            let linkWidth = bounds.dropFirst().first as? Double ?? 0
            let imageWidth = bounds.dropFirst(2).first as? Double ?? 0
            #expect(abs(linkWidth - imageWidth) <= 1)
            #expect(bounds.dropFirst(3).first as? Bool == true)
            #expect(bounds.dropFirst(4).first as? Bool == false)
            #expect(links.isEmpty)
        }
    }

    private func mount(_ host: ReaderWebHost) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        host.web.frame = window.contentView!.bounds
        window.contentView!.addSubview(host.web)
        return window
    }

    private func evaluate(_ host: ReaderWebHost, _ script: String) async throws -> Any? {
        try await host.web.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }

    private func wait(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<100 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("Reader interaction did not settle within 10 seconds")
    }
}
#endif
