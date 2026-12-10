import MyRSSSharedUI
import Observation
import Testing

@MainActor
struct ReaderScrollStateTests {
    @MainActor private final class Changes {
        var count = 0
        nonisolated func increment() { MainActor.assumeIsolated { count += 1 } }
    }

    @Test func chromePublishesOnlyVisibilityAndTitleTransitions() {
        let chrome = ReaderChromeState()
        var transitions = 0
        for offset in [10.0, 20, 100, 240, 260, 1000, 990, 980, 100, 20] {
            let changes = Changes()
            withObservationTracking {
                _ = (chrome.isVisible, chrome.showsTitle)
            } onChange: {
                changes.increment()
            }
            chrome.update(offset: offset, maxOffset: 5000, headerHeight: 240, animated: false)
            transitions += changes.count
        }
        #expect(transitions == 4)
        #expect(chrome.isVisible && !chrome.showsTitle)
    }

    @Test func offscreenHeaderStopsPublishingAndReturnsWithItsInset() {
        let scroll = ReaderScrollState()
        scroll.reserve = 80
        scroll.headerHeight = 170
        scroll.offset = 200
        #expect(scroll.headerY == -120)
        scroll.offset = 300
        #expect(scroll.headerY == -171)

        let changes = Changes()
        withObservationTracking { _ = scroll.headerY } onChange: { changes.increment() }
        for offset in 301...1000 { scroll.offset = Double(offset) }
        #expect(scroll.offset == 1000)
        #expect(changes.count == 0)
        scroll.offset = 100
        #expect(scroll.headerY == -20)
        #expect(changes.count == 1)
    }
}
