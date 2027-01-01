import Foundation

extension ArticleHTML {
    /// Inject once in WebKit's isolated client world. Swaps reuse the same parser and stylesheet.
    /// KaTeX 0.19.8, unmodified dist/katex.min.js from npm, with its MIT license alongside.
    public static let readerContentScript: String = {
        func script(_ name: String) -> String {
            guard let url = Bundle.module.url(forResource: name, withExtension: "js"),
                  let source = try? String(contentsOf: url, encoding: .utf8) else { return "" }
            return source
        }
        return script("katex.min") + "\n;" + script("ReaderContent")
    }()
}
