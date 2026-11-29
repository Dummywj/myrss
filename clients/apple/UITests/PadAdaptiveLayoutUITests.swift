import UIKit
import XCTest

final class PadAdaptiveLayoutUITests: XCTestCase {
    @MainActor func testReaderAndScopeSurviveRoundTripRotation() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }

        let app = XCUIApplication()
        app.launchEnvironment["MYRSS_PAD_LAYOUT_PROBE"] = "1"
        app.launch()

        let libraryBar = app.navigationBars["myrss"]
        let feed = app.buttons["Fixture Feed 1"]
        let article1 = row(1, in: app)
        let article2 = row(2, in: app)
        let web = app.webViews.firstMatch
        let body1 = web.staticTexts["Article 1 body paragraph 1."]
        let body2 = web.staticTexts["Article 2 body paragraph 1."]

        XCTAssertTrue(feed.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(libraryBar.exists)
        feed.tap()
        XCTAssertTrue(article1.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(article2.isHittable)
        XCTAssertFalse(web.exists)

        article1.tap()
        XCTAssertTrue(body1.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(body1.isHittable)
        XCTAssertFalse(article2.isHittable)
        XCTAssertEqual(web.frame.width, app.frame.width, accuracy: 2)

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(article2.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        XCTAssertTrue(body1.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        XCTAssertLessThan(article2.frame.minX, 100)
        XCTAssertGreaterThanOrEqual(article2.frame.width, 310)
        XCTAssertLessThanOrEqual(article2.frame.width, 380)
        XCTAssertGreaterThanOrEqual(web.frame.minX, 310)
        XCTAssertGreaterThanOrEqual(body1.frame.minX, 310)

        article2.tap()
        XCTAssertTrue(body2.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        XCTAssertTrue(article1.isHittable)
        XCTAssertFalse(body1.exists)
        XCTAssertGreaterThanOrEqual(web.frame.minX, 310)

        XCUIDevice.shared.orientation = .portrait
        XCTAssertTrue(article1.wait(for: \.isHittable, toEqual: false, timeout: 15), app.debugDescription)
        XCTAssertTrue(body2.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        XCTAssertEqual(web.frame.width, app.frame.width, accuracy: 2)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(article2.wait(for: \.isHittable, toEqual: true, timeout: 10), app.debugDescription)
        app.navigationBars["Fixture Feed 1"].buttons.firstMatch.tap()
        XCTAssertTrue(libraryBar.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(feed.isHittable)
    }

    @MainActor private func row(_ index: Int, in app: XCUIApplication) -> XCUIElement {
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Fixture Article \(index)")).firstMatch
    }
}
