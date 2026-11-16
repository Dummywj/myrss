import Foundation
import Testing
@testable import MyRSSKit

@Suite("Reader header hover and tint")
struct ReaderHeaderHoverTests {
    @Test func hoverOnlyRevealHidesOnExitEvenAfterDownwardScroll() {
        var tracker = ReaderChromeTracker()
        tracker.update(offset: 100)
        tracker.hover(inside: true)
        tracker.update(offset: 300)
        #expect(tracker.isVisible)
        tracker.hover(inside: false)
        #expect(!tracker.isVisible)
    }

    @Test func exitPreservesTopAndScrollUpReveals() {
        var tracker = ReaderChromeTracker()
        tracker.hover(inside: true)
        tracker.hover(inside: false)
        #expect(tracker.isVisible)
        tracker.update(offset: 100)
        tracker.update(offset: 80)
        tracker.hover(inside: true)
        tracker.update(offset: 120)
        tracker.hover(inside: false)
        #expect(tracker.isVisible)
        tracker.update(offset: 124)
        #expect(tracker.isVisible)
        tracker.update(offset: 129)
        #expect(!tracker.isVisible)
    }

    @Test func scrollingUpPromotesHoverRevealToScrollVisible() {
        var tracker = ReaderChromeTracker()
        tracker.update(offset: 100)
        tracker.hover(inside: true)
        tracker.update(offset: 96)
        tracker.update(offset: 91)
        tracker.hover(inside: false)
        #expect(tracker.isVisible)
        tracker.update(offset: 100)
        #expect(!tracker.isVisible)
        tracker.hover(inside: true)
        tracker.update(offset: 0)
        tracker.hover(inside: false)
        #expect(tracker.isVisible)
        tracker.reset()
        tracker.update(offset: 100)
        #expect(!tracker.isVisible)
    }

    @Test(arguments: [false, true]) func headerTintDerivesFromWebBackground(dark: Bool) {
        let body = UInt32(ArticleHTML.readerBackground(dark: dark).dropFirst(), radix: 16)!
        let header = UInt32(ArticleHTML.readerHeaderBackground(dark: dark).dropFirst(), radix: 16)!
        #expect(body != header)
        for shift in [16, 8, 0] {
            let b = Double((body >> shift) & 255)
            let h = Double((header >> shift) & 255)
            let amount = dark ? 0.06 : 0.04
            #expect(abs(h - (b * (1 - amount) + (dark ? 255 : 0) * amount)) <= 0.5)
        }
        #expect(ArticleHTML.appearanceScript(dark: dark).contains(ArticleHTML.readerBackground(dark: dark)))
    }
}
