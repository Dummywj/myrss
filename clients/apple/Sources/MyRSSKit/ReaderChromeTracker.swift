import Foundation

/// Decides when the reader's compact top bar hides or reveals from the article's scroll offsets.
///
/// Scrolling down by more than `threshold` hides the bar, scrolling up by more than `threshold`
/// reveals it at once, and the first `revealZone` points of the article always show it. Overscroll
/// bounce at either end is ignored so a rubber-band never toggles the bar.
public struct ReaderChromeTracker: Equatable, Sendable {
    public static let threshold = 8.0
    public static let revealZone = 24.0
    /// Fallback offset past which the in-article header has scrolled away, used until the header is measured.
    public static let titleOffset = 72.0

    public private(set) var isVisible = true
    public private(set) var showsTitle = false
    private var lastOffset = 0.0
    /// Signed distance travelled since the scroll direction last changed.
    private var travel = 0.0

    public init() {}

    /// Feed the content offset (0 at the top of the article). `maxOffset` is the largest in-bounds offset.
    /// `headerHeight` is the measured height of the full header: the compact bar takes over only once the
    /// full header has scrolled completely out of view, so the two are never visible together.
    public mutating func update(offset: Double, maxOffset: Double? = nil, headerHeight: Double? = nil) {
        guard offset.isFinite else { return }
        let handover = headerHeight.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? Self.titleOffset
        showsTitle = offset > handover
        if offset <= Self.revealZone {
            isVisible = true
            travel = 0
            lastOffset = offset
            return
        }
        var offset = offset
        if let maxOffset, maxOffset >= 0, offset > maxOffset { offset = maxOffset }
        let delta = offset - lastOffset
        lastOffset = offset
        guard delta != 0 else { return }
        travel = (delta > 0) == (travel > 0) && travel != 0 ? travel + delta : delta
        if travel >= Self.threshold {
            isVisible = false
        } else if travel <= -Self.threshold {
            isVisible = true
        }
    }

    /// A new article or document: expanded at the top.
    public mutating func reset() { self = ReaderChromeTracker() }
}

extension ReaderChromeTracker {
    /// Script macOS injects (in an isolated content world, outside the article's CSP) to report
    /// `[scrollY, maxScrollY]` after each batch of scroll events, including in an occluded window.
    public static let reporterScript = """
    (function () {
      var queued = false;
      var root = document.documentElement;
      var maxY = 0, viewportHeight, resizeQueued = false, lastY, lastMaxY, lastOwner;
      function measureLimit() {
        viewportHeight = window.innerHeight;
        maxY = Math.max(0, root.scrollHeight - viewportHeight);
      }
      measureLimit();
      var observer = new ResizeObserver(measureLimit);
      observer.observe(root);
      observer.observe(document.body);
      addEventListener('resize', function () {
        // The observer handles reflow. A height-only change may leave both observed boxes intact.
        if (resizeQueued || viewportHeight === window.innerHeight) return;
        resizeQueued = true;
        setTimeout(function () {
          resizeQueued = false;
          if (viewportHeight !== window.innerHeight) measureLimit();
        }, 0);
      }, { passive: true });

      function report() {
        queued = false;
        var y = window.scrollY;
        var owner = root.getAttribute('data-reader-owner');
        if (y === lastY && maxY === lastMaxY && owner === lastOwner) return;
        lastY = y;
        lastMaxY = maxY;
        lastOwner = owner;
        window.webkit.messageHandlers.reader.postMessage([y, maxY]);
      }
      addEventListener('scroll', function () { if (!queued) { queued = true; setTimeout(report, 0); } }, { passive: true });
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
