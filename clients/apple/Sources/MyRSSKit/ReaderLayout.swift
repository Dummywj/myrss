import Foundation

/// Horizontal geometry of the reading column, mirroring the stylesheet in `ArticleHTML.document` so the
/// native header lines up with the web view's text. Values are CSS pixels, which equal points here.
public struct ReaderLayout: Equatable, Sendable {
    public static let minFontSize: Double = 14
    public static let maxFontSize: Double = 26
    public static let defaultFontSize: Double = 17
    public static let fontSizeStep: Double = 0.5

    public static func clamp(_ size: Double) -> Double {
        guard size.isFinite else { return defaultFontSize }
        let clamped = min(maxFontSize, max(minFontSize, size))
        return (clamped / fontSizeStep).rounded() * fontSizeStep
    }

    public static func formattedFontSize(_ size: Double) -> String {
        let normalized = clamp(size)
        if normalized.truncatingRemainder(dividingBy: 1) == 0 {
            return "\(Int(normalized)) pt"
        }
        return String(format: "%.1f pt", normalized)
    }

    public static func titleSize(fontSize: Double, base: Double = 24) -> Double {
        base * fontSize / 17
    }

    public let leading: Double
    public let width: Double

    public init(viewportWidth: Double, fontSize: Double, fillsPane: Bool = false) {
        let viewport = viewportWidth.isFinite ? max(0, viewportWidth) : 0
        if fillsPane {
            let pad = min(40, max(20, viewport * 0.045))
            leading = pad
            width = max(0, viewport - 2 * pad)
            return
        }
        let pad = viewport >= 1000 ? 40.0 : viewport >= 600 ? 32.0 : 20.0
        let size = fontSize.isFinite ? min(72, max(12, fontSize)) : 17
        let em = viewport >= 700 ? size * 1.0588 : size
        let outer = 38 * em + 2 * pad
        leading = max(0, (viewport - outer) / 2) + pad
        width = max(0, min(38 * em, viewport - 2 * pad))
    }

    /// Body font size in points for the viewport, the unit the header's relative sizes are based on.
    public static func bodyEm(viewportWidth: Double, fontSize: Double) -> Double {
        viewportWidth >= 700 ? fontSize * 1.0588 : fontSize
    }
}
