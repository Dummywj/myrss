import Foundation

public enum ArticleNavigationDecision: Equatable, Sendable {
    case allowInitialDocument
    case openInBrowser
    case cancel
}

public enum ArticleHTML {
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
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src https: data:; style-src 'unsafe-inline'">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        :root { color-scheme: \(dark ? "dark" : "light"); }
        body { font-family: -apple-system, sans-serif; font-size: \(size)px; line-height: 1.7;
          color: \(dark ? "#eee" : "#202020"); background: \(dark ? "#1c1c1e" : "#fff");
          max-width: 736px; margin: 0 auto; padding: 20px; overflow-wrap: anywhere; }
        body > :first-child { margin-top: 0; } body > :last-child { margin-bottom: 0; }
        p, ul, ol, pre, blockquote { margin-top: 0; margin-bottom: 1em; }
        ul, ol { padding-left: 1.5em; } li + li { margin-top: .4em; }
        img, video, svg { max-width: 100%; height: auto; } table { display: block; max-width: 100%; overflow-x: auto; }
        pre { overflow-x: auto; white-space: pre-wrap; } a { color: \(dark ? "#80bfff" : "#065fbd"); }
        blockquote { margin-left: 0; padding-left: 1em; border-left: 3px solid #888; }
        </style></head><body>\(body)</body></html>
        """
    }
}
