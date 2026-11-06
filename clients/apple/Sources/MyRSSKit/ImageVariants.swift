import Foundation

/// Progressive image URLs: a small variant first, then one sized for the pane. The server resizes with
/// `?w=<px>` on `/api/v1/images/...`; a server that ignores it simply returns the original both times.
public enum ImageVariants {
    public static let placeholderWidth = 480
    public static let maxWidth = 2400
    static let bucket = 160

    /// Width to request for the final image: twice the pane (for retina), rounded up to a bucket so
    /// resizing the window reuses cached variants, and never above the original when known.
    public static func finalWidth(paneWidth: Double, originalWidth: Double? = nil) -> Int {
        let wanted = paneWidth.isFinite && paneWidth > 0 ? paneWidth * 2 : Double(maxWidth)
        var width = min(Double(maxWidth), (wanted / Double(bucket)).rounded(.up) * Double(bucket))
        if let originalWidth, originalWidth.isFinite, originalWidth > 0 { width = min(width, originalWidth) }
        return max(1, Int(width))
    }

    /// `source` with `w` set, for server-localized images only; other sources are returned as they are.
    public static func url(_ source: String, width: Int) -> String {
        let path = source.components(separatedBy: "?").first ?? source
        let isServer: Bool = {
            if ArticleHTML.isServerImagePath(path) { return true }
            guard let url = URL(string: path), url.host != nil else { return false }
            return url.path.contains(ArticleHTML.serverImagePrefix)
        }()
        guard isServer, var components = URLComponents(string: source) else { return source }
        var items = (components.queryItems ?? []).filter { $0.name != "w" }
        items.append(URLQueryItem(name: "w", value: String(width)))
        components.queryItems = items
        return components.string ?? source
    }

    /// The same image without a width request, used when a server rejects `w`.
    public static func original(_ source: String) -> String {
        guard var components = URLComponents(string: source), components.queryItems?.contains(where: { $0.name == "w" }) == true else { return source }
        components.queryItems = components.queryItems?.filter { $0.name != "w" }
        if components.queryItems?.isEmpty == true { components.queryItems = nil }
        return components.string ?? source
    }
}
