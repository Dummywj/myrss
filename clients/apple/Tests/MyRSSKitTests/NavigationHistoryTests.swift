import XCTest
@testable import MyRSSKit

final class NavigationHistoryTests: XCTestCase {
    func testInitialAndSeededState() {
        var history = NavigationHistory<Int>()
        XCTAssertNil(history.current)
        XCTAssertFalse(history.canGoBack)
        XCTAssertFalse(history.canGoForward)

        history.visit(1)
        XCTAssertEqual(history.current, 1)
        XCTAssertFalse(history.canGoBack)
        XCTAssertFalse(history.canGoForward)
    }

    func testSequentialVisitsBackAndForward() {
        var history = NavigationHistory<Int>()
        history.visit(1)
        history.visit(2)
        history.visit(3)

        XCTAssertEqual(history.goBack(), 2)
        XCTAssertEqual(history.goBack(), 1)
        XCTAssertNil(history.goBack())
        XCTAssertEqual(history.goForward(), 2)
        XCTAssertEqual(history.goForward(), 3)
        XCTAssertNil(history.goForward())
    }

    func testDuplicateConsecutiveVisitsAreIgnored() {
        var history = NavigationHistory<Int>()
        history.visit(1)
        history.visit(1)
        history.visit(2)
        history.visit(2)

        XCTAssertEqual(history.entries, [1, 2])
    }

    func testVisitingAfterGoingBackTruncatesForwardBranch() {
        var history = NavigationHistory<Int>()
        [1, 2, 3].forEach { history.visit($0) }
        XCTAssertEqual(history.goBack(), 2)

        history.visit(4)

        XCTAssertEqual(history.entries, [1, 2, 4])
        XCTAssertFalse(history.canGoForward)
        XCTAssertEqual(history.goBack(), 2)
    }

    func testMaxDepthKeepsLatestEightEntries() {
        var history = NavigationHistory<Int>()
        (1...10).forEach { history.visit($0) }

        XCTAssertEqual(history.entries, Array(3...10))
        XCTAssertEqual(history.current, 10)
        for expected in stride(from: 9, through: 3, by: -1) {
            XCTAssertEqual(history.goBack(), expected)
        }
        XCTAssertNil(history.goBack())
        XCTAssertEqual(history.current, 3)
    }

    func testGoingBackThenVisitingStillRespectsMaxDepth() {
        var history = NavigationHistory<Int>()
        (1...8).forEach { history.visit($0) }
        XCTAssertEqual(history.goBack(), 7)

        history.visit(9)
        XCTAssertEqual(history.entries, [1, 2, 3, 4, 5, 6, 7, 9])

        history.visit(10)
        XCTAssertEqual(history.entries, [2, 3, 4, 5, 6, 7, 9, 10])
    }
}
