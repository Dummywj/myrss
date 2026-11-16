import Testing
@testable import MyRSSKit

@Suite("Reader chrome tracker")
struct ReaderChromeTrackerTests {
    private func tracker(_ offsets: [Double], max: Double? = nil) -> ReaderChromeTracker {
        var tracker = ReaderChromeTracker()
        for offset in offsets { tracker.update(offset: offset, maxOffset: max) }
        return tracker
    }

    @Test func startsExpandedAtTheTop() {
        let tracker = ReaderChromeTracker()
        #expect(tracker.isVisible)
    }

    @Test func staysVisibleInsideTheRevealZone() {
        #expect(tracker([4, 12, 20, 24]).isVisible)
    }

    @Test func hidesAfterScrollingDownPastTheThreshold() {
        #expect(tracker([20, 26]).isVisible)
        #expect(!tracker([20, 26, 29]).isVisible)
        #expect(!tracker([30, 100, 300]).isVisible)
    }

    @Test func revealsImmediatelyOnScrollUp() {
        #expect(tracker([30, 200, 300, 291]).isVisible)
        #expect(tracker([30, 200, 300, 295]).isVisible == false)
    }

    @Test func smallWiggleDoesNotFlip() {
        // Revealed at 190, then down 5, up 5, down 5, up 5: never 8 points in one direction.
        #expect(tracker([20, 200, 190, 195, 190, 195, 190]).isVisible)
        #expect(!tracker([30, 200, 205, 200, 205, 200]).isVisible)
    }

    @Test func travelResetsWhenDirectionChanges() {
        // Hidden at 300, then up 6 (not enough), down 6, up 6 again: still hidden.
        #expect(!tracker([30, 200, 300, 294, 300, 294]).isVisible)
        #expect(tracker([30, 200, 300, 294, 290]).isVisible)
    }

    @Test func returningToTheTopRevealsAndHidesTheTitle() {
        let tracker = tracker([30, 200, 400, 10])
        #expect(tracker.isVisible)
    }

    @Test func pinnedHeaderNeverMovesWithVisibility() {
        for visible in [true, false] {
            #expect(ReaderHeaderPlacement.offset(reserve: 0, height: 260, visible: visible, pinned: true) == 0)
        }
        #expect(ReaderHeaderPlacement.offset(reserve: 88, height: 260, visible: false, pinned: false) == -260)
        #expect(ReaderHeaderPlacement.offset(reserve: 88, height: 260, visible: true, pinned: false) == 88)
    }

    @Test func hiddenHeaderClearsEntireViewportIncludingNavigationReserve() {
        for reserve in [0.0, 88, 106, 120] {
            for height in [80.0, 122, 260] {
                let hidden = ReaderHeaderPlacement.offset(reserve: reserve, height: height, visible: false, pinned: false)
                #expect(hidden + height <= 0)
                #expect(ReaderHeaderPlacement.offset(reserve: reserve, height: height, visible: true, pinned: false) == reserve)
            }
        }
    }

    @Test func rubberBandAtTheTopKeepsItVisible() {
        #expect(tracker([30, 200, 400, -20, 0]).isVisible)
    }

    @Test func bottomOverscrollBounceDoesNotReveal() {
        // Reached the end (max 1000), bounced to 1040 and back: ignored.
        #expect(!tracker([30, 500, 1000, 1030, 1040, 1020, 1000], max: 1000).isVisible)
        // A real upward scroll from the bottom still reveals.
        #expect(tracker([30, 500, 1000, 1030, 1000, 985], max: 1000).isVisible)
    }

    @Test func ignoresNonFiniteOffsets() {
        var tracker = tracker([30, 200, 300])
        tracker.update(offset: .nan)
        tracker.update(offset: .infinity)
        #expect(!tracker.isVisible)
    }

    @Test func resetExpands() {
        var tracker = tracker([30, 200, 300])
        tracker.reset()
        #expect(tracker.isVisible)
    }
}
