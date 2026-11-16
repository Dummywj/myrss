import Foundation
import Testing
@testable import MyRSSKit

@Suite("Reader header hover and tint")
struct ReaderHeaderHoverTests {
    @Test func hoverHoldsHeaderAndExitRequiresNewDownwardThreshold() {
        var tracker = ReaderChromeTracker()
        tracker.update(offset: 100)
        #expect(!tracker.isVisible)
        tracker.hover(inside: true)
        #expect(tracker.isVisible)
        tracker.update(offset: 300)
        #expect(tracker.isVisible)
        tracker.hover(inside: false)
        #expect(tracker.isVisible)
        tracker.update(offset: 304)
        #expect(tracker.isVisible)
        tracker.update(offset: 309)
        #expect(!tracker.isVisible)
        tracker.update(offset: 295)
        #expect(tracker.isVisible)
        tracker.update(offset: 10000, maxOffset: 300)
        tracker.hover(inside: true)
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
