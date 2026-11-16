import Foundation

/// Decides when the reader's full header hides or reveals from the article's scroll offsets.
///
/// Scrolling down by more than `threshold` hides the bar, scrolling up by more than `threshold`
/// reveals it at once, and the first `revealZone` points of the article always show it. Overscroll
/// bounce at either end is ignored so a rubber-band never toggles the bar.
public struct ReaderChromeTracker: Equatable, Sendable {
    public static let threshold = 8.0
    public static let revealZone = 24.0

    public private(set) var isVisible = true
    private var lastOffset = 0.0
    /// Signed distance travelled since the scroll direction last changed.
    private var travel = 0.0
    private var pointerInsideHeader = false
    private var hoverRevealed = false

    public init() {}

    /// Feed the content offset (0 at the top of the article). `maxOffset` is the largest in-bounds offset.
    public mutating func update(offset: Double, maxOffset: Double? = nil) {
        guard offset.isFinite else { return }
        let offset = min(max(0, offset), maxOffset.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? .greatestFiniteMagnitude)
        if offset <= Self.revealZone {
            isVisible = true
            hoverRevealed = false
            travel = 0
            lastOffset = offset
            return
        }
        let delta = offset - lastOffset
        lastOffset = offset
        guard delta != 0 else { return }
        travel = (delta > 0) == (travel > 0) && travel != 0 ? travel + delta : delta
        if travel <= -Self.threshold {
            isVisible = true
            hoverRevealed = false
        } else if travel >= Self.threshold, !pointerInsideHeader {
            isVisible = false
            hoverRevealed = false
        }
    }

    /// Exit hides only a reveal initiated by hovering an otherwise hidden header.
    public mutating func hover(inside: Bool) {
        guard inside != pointerInsideHeader else { return }
        pointerInsideHeader = inside
        travel = 0
        if inside {
            hoverRevealed = !isVisible
            isVisible = true
        } else if hoverRevealed {
            hoverRevealed = false
            isVisible = false
        }
    }

    /// A new article or document: expanded at the top.
    public mutating func reset() { self = ReaderChromeTracker() }
}

extension ReaderChromeTracker {
    /// Script macOS injects (in an isolated content world, outside the article's CSP) to report
    /// `[scrollY, maxScrollY]` to the `reader` message handler at most every 16 ms.
    public static let reporterScript = """
    (function () {
      var queued = false;
      function report() {
        queued = false;
        var root = document.documentElement;
        window.webkit.messageHandlers.reader.postMessage([window.scrollY, Math.max(0, root.scrollHeight - window.innerHeight)]);
      }
      addEventListener('scroll', function () { if (!queued) { queued = true; setTimeout(report, 16); } }, { passive: true });
    })();
    """
}

/// Remembers the last document handed to the web view so chrome changes (same document) never reload it.
public struct DocumentLoadGate: Equatable, Sendable {
    private var current: String?
    public init() {}

    /// True only when `document` differs from the one already loaded.
    public mutating func shouldLoad(_ document: String) -> Bool {
        guard current != document else { return false }
        current = document
        return true
    }
}

/// Header movement never changes the web viewport or its reserved document space.
public enum ReaderHeaderPlacement {
    public static func offset(reserve: Double, height: Double, visible: Bool, pinned: Bool) -> Double {
        reserve - (pinned || visible ? 0 : height)
    }
}
