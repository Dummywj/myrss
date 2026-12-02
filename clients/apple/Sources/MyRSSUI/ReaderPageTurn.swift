import QuartzCore
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
final class ReaderPageTurn {
    private let surface: CALayer
    private let cover = CALayer()
    private let overlay: ReaderTurnOverlay

    static var reduceMotion: Bool {
        #if os(macOS)
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        UIAccessibility.isReduceMotionEnabled
        #endif
    }

    static func snapshot(_ web: WKWebView) async -> CGImage? {
        guard web.bounds.width > 0, web.bounds.height > 0 else { return nil }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = web.bounds
        guard let image = try? await web.takeSnapshot(configuration: configuration) else { return nil }
        #if os(macOS)
        return image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        return image.cgImage
        #endif
    }

    init(web: WKWebView, previous: CGImage) {
        overlay = ReaderTurnOverlay(frame: web.bounds)
        #if os(macOS)
        overlay.wantsLayer = true
        surface = CALayer()
        overlay.layer = surface
        web.addSubview(overlay, positioned: .above, relativeTo: nil)
        #else
        surface = overlay.layer
        overlay.isUserInteractionEnabled = false
        overlay.accessibilityElementsHidden = true
        web.addSubview(overlay)
        #endif
        cover.frame = surface.bounds
        cover.contents = previous
        surface.addSublayer(cover)
        overlay.clipsPageTurn()
    }

    func remove() { overlay.removeFromSuperview() }

    func animate(previous: CGImage, destination: CGImage?, forward: Bool, spread: Bool) -> Duration {
        let duration = 0.48
        guard !Self.reduceMotion, let destination else {
            fade(cover, duration: 0.15)
            return .milliseconds(150)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var perspective = CATransform3DIdentity
        perspective.m34 = -1 / max(700, surface.bounds.width * 1.25)
        surface.sublayerTransform = perspective
        let full = surface.bounds
        let width = spread ? full.width / 2 : full.width
        let left = CGRect(x: 0, y: 0, width: width, height: full.height)
        let right = left.offsetBy(dx: width, dy: 0)
        let wholeImage = CGRect(x: 0, y: 0, width: 1, height: 1)
        let leftImage = CGRect(x: 0, y: 0, width: 0.5, height: 1)
        let rightImage = leftImage.offsetBy(dx: 0.5, dy: 0)
        cover.removeFromSuperlayer()

        if spread {
            let stationary = face(previous, crop: forward ? leftImage : rightImage, frame: forward ? left : right)
            surface.addSublayer(stationary)
            opacity(stationary, values: [1, 1, 0], times: [0, 0.51, 0.8], duration: duration)
        } else if !forward {
            let departing = face(previous, crop: wholeImage, frame: full)
            surface.addSublayer(departing)
            opacity(departing, values: [1, 1, 0], times: [0, 0.76, 1], duration: duration)
        }

        let cast = gradient(frame: spread ? (forward ? right : left) : full,
                            darkestAtLeft: forward || !spread, strength: 0.28)
        surface.addSublayer(cast)
        opacity(cast, values: [0.16, 1, 0.35, 0], times: [0, 0.35, 0.62, 1], duration: duration)

        let leaf = CATransformLayer()
        leaf.bounds = left
        leaf.anchorPoint = CGPoint(x: spread && !forward ? 1 : 0, y: 0.5)
        leaf.position = CGPoint(x: spread ? full.midX : full.minX, y: full.midY)
        surface.addSublayer(leaf)
        let front = face(spread || forward ? previous : destination,
                         crop: spread ? (forward ? rightImage : leftImage) : wholeImage, frame: left)
        leaf.addSublayer(front)
        addCrease(to: front, darkestAtLeft: forward || !spread, duration: duration)
        if spread {
            let back = face(destination, crop: forward ? leftImage : rightImage, frame: left)
            back.transform = CATransform3DMakeRotation(.pi, 0, 1, 0)
            leaf.addSublayer(back)
            addCrease(to: back, darkestAtLeft: !forward, duration: duration)
        }
        let rotation = CABasicAnimation(keyPath: "transform.rotation.y")
        rotation.fromValue = spread || forward ? 0 : -Double.pi / 2
        rotation.toValue = spread ? (forward ? -Double.pi : Double.pi) : (forward ? -Double.pi / 2 : 0)
        rotation.duration = duration
        rotation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        rotation.fillMode = .forwards
        rotation.isRemovedOnCompletion = false
        leaf.add(rotation, forKey: "turn")
        CATransaction.commit()
        return .milliseconds(480)
    }

    private func face(_ image: CGImage, crop: CGRect, frame: CGRect) -> CALayer {
        let layer = CALayer()
        layer.frame = frame
        layer.contents = image
        layer.contentsRect = crop
        layer.isDoubleSided = false
        return layer
    }

    private func addCrease(to face: CALayer, darkestAtLeft: Bool, duration: Double) {
        let crease = gradient(frame: face.bounds, darkestAtLeft: darkestAtLeft, strength: 0.4)
        face.addSublayer(crease)
        opacity(crease, values: [0, 0.9, 0.5, 0], times: [0, 0.42, 0.65, 1], duration: duration)
    }

    private func gradient(frame: CGRect, darkestAtLeft: Bool, strength: CGFloat) -> CAGradientLayer {
        let layer = CAGradientLayer()
        layer.frame = frame
        layer.startPoint = CGPoint(x: darkestAtLeft ? 0 : 1, y: 0.5)
        layer.endPoint = CGPoint(x: darkestAtLeft ? 1 : 0, y: 0.5)
        layer.colors = [CGColor(gray: 0, alpha: strength), CGColor(gray: 0, alpha: strength * 0.27),
                        CGColor(gray: 0, alpha: 0)]
        layer.locations = [0, 0.27, 0.82]
        return layer
    }

    private func fade(_ layer: CALayer, duration: Double) {
        opacity(layer, values: [1, 0], times: [0, 1], duration: duration)
    }

    private func opacity(_ layer: CALayer, values: [Double], times: [NSNumber], duration: Double) {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: "light")
    }
}

#if os(macOS)
private final class ReaderTurnOverlay: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    func clipsPageTurn() { layer?.masksToBounds = true }
}
#else
private final class ReaderTurnOverlay: UIView {
    func clipsPageTurn() { clipsToBounds = true }
}
#endif
