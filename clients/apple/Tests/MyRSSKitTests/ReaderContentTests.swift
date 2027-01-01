import Foundation
import Testing
import WebKit
@testable import MyRSSKit

@Suite("Column markup in isolated WebKit", .serialized)
@MainActor
struct ReaderContentTests {
    private func load(_ html: String, width: Int = 800) async throws -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: ArticleHTML.readerContentScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: 900), configuration: config)
        let body = ArticleHTML.readerBody(html: html)
        web.loadHTMLString(ArticleHTML.document(body: body, fontSize: 17, dark: false), baseURL: nil)
        try await wait(web, "document.readyState === 'complete' && typeof window.myrssRenderContent === 'function'")
        return web
    }

    private func run(_ web: WKWebView, _ script: String) async throws -> Any? {
        try await web.evaluateJavaScript(script, in: nil, contentWorld: .defaultClient)
    }

    private func wait(_ web: WKWebView, _ condition: String) async throws {
        for _ in 0..<150 {
            if try await run(web, condition) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        Issue.record("WebKit timed out waiting for \(condition)")
    }

    @Test func attributeAllowlistIsScopedToElements() {
        let html = #"""
        <figure data-layout="image-pair" class="x" data-foo="x">
        <figure data-layout="image-pair-item"><img width=1280 height="720" alt="a > width=0" onload="x" data-full="x"></figure>
        <figcaption data-layout="image-pair-caption">双图</figcaption></figure>
        <blockquote data-callout="note" data-layout="image-pair">好</blockquote>
        <figure data-layout="image-pair-caption"><figcaption data-layout="image-pair-item">错</figcaption></figure>
        <blockquote data-callout="NOTE">错</blockquote><p data-callout="note" data-layout="image-pair">错</p>
        <img width="0" height="-1"><img width="12px" height="1.5"><img width="100%" height="+2">
        """#
        let body = ArticleHTML.readerBody(html: html)
        #expect(body.contains(#"<figure data-layout="image-pair">"#))
        #expect(body.contains(#"<figure data-layout="image-pair-item"><img width=1280 height="720" alt="a > width=0">"#))
        #expect(body.contains(#"<figcaption data-layout="image-pair-caption">双图</figcaption>"#))
        #expect(body.contains(#"<blockquote data-callout="note">好</blockquote>"#))
        #expect(body.contains("<figure><figcaption>错</figcaption></figure>"))
        #expect(body.contains("<blockquote>错</blockquote><p>错</p>"))
        #expect(body.hasSuffix("<img><img><img>"))
    }

    @Test func offlineMathOnLoadAndSwapLeavesCurrencyCodeAndInvalidTeXIntact() async throws {
        let formulas = #"""
        <p>$$\text{财务自由门槛} = \frac{\text{年支出}}{\text{提取率}} + \text{一次性大额预留} + \text{短期现金缓冲}$$</p>
        <p>$I^2 \times R_{DS(\text{on})}$</p>
        <p>$latex 2^{\sqrt{n}}$</p>
        <p>\[E=mc^2\]</p>
        """#
        let literal = #"$100 / $50 to $100 / $50-$100 / 50$ / \$10 / $ xyz^2$ / $x^2 $ / $value$ / $\badcommand{x}$"#
        let negative = """
        <p id="money" title="$x^2$">\(literal)</p><p id="split">$x^\n2$</p>
        <pre><code>$10 \\times 10$</code></pre><code>$x^2$</code><kbd>$x^2$</kbd><samp>$x^2$</samp>
        <math><mtext>$x^2$</mtext></math><style>/* $x^2$ */</style><script>"$x^2$"</script>
        """
        let web = try await load(formulas + negative, width: 320)
        defer { web.stopLoading() }
        for swap in [false, true] {
            if swap {
                _ = try await run(web, ArticleHTML.swapScript(bodyHTML: negative + formulas + #"<p>\(x+1\)</p>"#,
                                                               lead: nil, headHeight: 0))
            }
            let result = try await run(web, """
            (() => {
              const equations = [...document.querySelectorAll('p math')];
              const first = document.querySelector('.reader-equation');
              return [equations.length, equations.filter(m => m.getAttribute('display') === 'block').length,
                Number(equations.every(m => m.namespaceURI === 'http://www.w3.org/1998/Math/MathML' &&
                  m.getBoundingClientRect().width > 0 && m.getBoundingClientRect().height > 0)),
                Number(!!equations[0]?.querySelector('mfrac') && !!equations[1]?.querySelector('msub') &&
                  !!equations[2]?.querySelector('msqrt') && !!equations[3]?.querySelector('msup')),
                Number(first?.scrollWidth > first?.clientWidth && getComputedStyle(first).overflowX === 'auto'),
                Number(document.documentElement.scrollWidth === innerWidth),
                document.querySelectorAll('pre math,code math,kbd math,samp math,math math,script math,style math').length,
                performance.getEntriesByType('resource').length];
            })()
            """) as? [Int]
            #expect(result == [swap ? 5 : 4, 2, 1, 1, 1, 1, 0, 0])
            #expect(try await run(web, "document.querySelector('#money').textContent") as? String == literal)
            #expect(try await run(web, "document.querySelector('#money').title") as? String == "$x^2$")
            #expect(try await run(web, "document.querySelector('pre code').textContent") as? String == #"$10 \times 10$"#)
            #expect(try await run(web, "document.querySelector('#split').textContent") as? String == "$x^\n2$")
        }
    }

    @Test func allCalloutsFollowLiveThemeWhileKeepingRichContent() async throws {
        let kinds = ["note", "tip", "important", "warning", "caution"]
        let web = try await load(kinds.map { kind in
            """
            <blockquote data-callout="\(kind)"><p><strong>标题</strong></p>
            <p><a href="https://example.com">链接</a><code>代码</code></p></blockquote>
            """
        }.joined())
        defer { web.stopLoading() }
        var backgrounds = Set<String>()
        for theme in ReaderTheme.allCases {
            _ = try await run(web, ArticleHTML.appearanceScript(theme: theme))
            let styles = try await run(web, """
            [...document.querySelectorAll('blockquote')].map(el => {
              const style = getComputedStyle(el);
              return [getComputedStyle(el, '::before').content, style.borderLeftColor, style.backgroundColor,
                style.borderLeftWidth, el.querySelector('p strong').textContent, el.querySelector('p + p a + code').textContent];
            })
            """) as? [[String]]
            let rows = try #require(styles)
            #expect(rows.map { $0[0] } == ["注", "提示", "重要", "警告", "注意"].map { "\"\($0)\"" })
            #expect(Set(rows.map { $0[1] }).count == 5)
            #expect(Set(rows.map { $0[2] }).count == 5)
            #expect(rows.allSatisfy { Array($0.suffix(3)) == ["3px", "标题", "代码"] })
            if let first = rows.first { backgrounds.insert(first[2]) }
        }
        #expect(backgrounds.count == ReaderTheme.allCases.count)
    }

    @Test func responsivePairsUseDeclaredThenDecodedAspectAndKeepBothCaptionModes() async throws {
        let body = """
        <figure><img width="160" height="90"><figcaption>普通</figcaption></figure>
        <figure data-layout="image-pair">
          <figure data-layout="image-pair-item"><img width="160" height="90"><figcaption>左</figcaption></figure>
          <figure data-layout="image-pair-item"><img width="160" height="90"><figcaption>右</figcaption></figure>
        </figure>
        <figure data-layout="image-pair">
          <figure data-layout="image-pair-item"><img width="100" height="200"></figure>
          <figure data-layout="image-pair-item"><img width="200" height="100"></figure>
          <figcaption data-layout="image-pair-caption">共用</figcaption>
        </figure>
        """
        let web = try await load(body)
        defer { web.stopLoading() }
        let measure = """
        (() => {
          const rect = el => el.getBoundingClientRect();
          const [single, separate, shared] = document.querySelectorAll('#content > figure');
          const [left, right] = [...separate.querySelectorAll('img')].map(rect);
          const [a, b] = [...shared.querySelectorAll('img')].map(rect);
          const total = rect(shared.querySelector('figcaption'));
          const captions = [...separate.querySelectorAll('figcaption')].map(rect);
          return [rect(single.querySelector('img')).width, rect(single.querySelector('figcaption')).width,
            rect(separate).width, left.width, right.width, right.x-left.right, right.top-left.top,
            left.height, right.height, a.width, b.width, total.width, Number(total.top >= Math.max(a.bottom,b.bottom)),
            Number(captions[0].top >= left.bottom && captions[1].top >= right.bottom &&
              Math.abs(captions[0].width-left.width) < 1 && Math.abs(captions[1].width-right.width) < 1)];
        })()
        """
        for width in [559, 560, 640] {
            _ = try await run(web, "document.getElementById('content').style.width = '\(width)px'")
            let measured = try await run(web, measure) as? [Double]
            let values = try #require(measured)
            let column = Double(width)
            #expect(abs(values[0] - column * (width < 560 ? 1 : 0.8)) < 1)
            #expect(values[1] == values[0] && values[2] == column)
            #expect(values[11] == column && values[12] == 1 && values[13] == 1)
            if width < 560 {
                #expect([3, 4, 9, 10].allSatisfy { values[$0] == column })
                #expect(values[6] > values[7])
            } else {
                #expect(values[3] == values[4] && values[3] * 2 + 12 == column)
                #expect(values[5] == 12 && values[6] == 0)
                #expect(abs(values[9] * 4 - values[10]) < 1)
            }
        }
        _ = try await run(web, """
        document.querySelectorAll('[data-layout="image-pair"] img').forEach((img,i) => {
          img.src = 'data:image/svg+xml;base64,' + btoa('<svg xmlns="http://www.w3.org/2000/svg" width="' +
            (i % 2 ? 100 : 200) + '" height="100"></svg>');
        }); true
        """)
        try await wait(web, "[...document.querySelectorAll('[data-layout] img')].every(img => img.naturalWidth > 0)")
        let measured = try await run(web, measure) as? [Double]
        let values = try #require(measured)
        #expect(abs(values[3] - 2 * values[4]) < 1)
        #expect(abs(values[7] - values[8]) < 1 && abs(values[3] - 2 * values[7]) < 1)
        #expect(abs(values[9] - 2 * values[10]) < 1)
    }
}
