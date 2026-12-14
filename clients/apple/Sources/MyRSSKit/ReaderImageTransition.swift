import CoreGraphics

/// Maps an image's layout-viewport CSS rect into points in its WKWebView.
public enum ReaderImageTransitionGeometry {
    public static func webViewRect(
        imageRect: CGRect, visualPageOrigin: CGPoint, visualOffset: CGPoint,
        contentOffset: CGPoint, scale: CGFloat
    ) -> CGRect? {
        guard valid(imageRect), scale.isFinite, scale > 0 else { return nil }
        // pageLeft - offsetLeft is the layout viewport's document position. UIKit's
        // offset is already in scaled points and includes negative inset/overscroll.
        let rect = CGRect(
            x: (imageRect.minX - visualOffset.x + visualPageOrigin.x) * scale - contentOffset.x,
            y: (imageRect.minY - visualOffset.y + visualPageOrigin.y) * scale - contentOffset.y,
            width: imageRect.width * scale, height: imageRect.height * scale
        )
        return valid(rect) ? rect : nil
    }

    public static func visibleClip(for image: CGRect, in viewport: CGRect, window: CGRect) -> CGRect? {
        guard valid(image), valid(viewport), valid(window) else { return nil }
        let clip = viewport.intersection(window)
        return valid(image.intersection(clip)) ? clip : nil
    }

    public static func aspectFit(_ size: CGSize, in bounds: CGRect) -> CGRect? {
        guard valid(CGRect(origin: .zero, size: size)), valid(bounds) else { return nil }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let width = size.width * scale
        let height = size.height * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                      width: width, height: height)
    }

    private static func valid(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite &&
            rect.size.width.isFinite && rect.size.height.isFinite &&
            rect.size.width > 0 && rect.size.height > 0 &&
            rect.maxX.isFinite && rect.maxY.isFinite
    }
}

public struct ReaderImageTransitionState {
    public enum Phase: Equatable, Sendable { case preparing, opening, open, resolvingDestination, closing, closed }
    public private(set) var phase: Phase = .preparing
    public private(set) var sourceInvalidated = false

    public init() {}

    public mutating func beginOpening() -> Bool {
        guard phase == .preparing else { return false }
        phase = .opening
        return true
    }

    public mutating func finishOpening() -> Bool {
        guard phase == .opening else { return false }
        phase = .open
        return true
    }

    public mutating func requestClose() -> Bool {
        guard phase == .preparing || phase == .opening || phase == .open else { return false }
        phase = .resolvingDestination
        return true
    }

    public mutating func beginClosing() -> Bool {
        guard phase == .resolvingDestination else { return false }
        phase = .closing
        return true
    }

    public mutating func invalidateSource() { sourceInvalidated = true }

    public mutating func finish() { phase = .closed }
}
