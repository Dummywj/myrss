import XCTest

final class ReaderImageActionsUITests: XCTestCase {
    // Grant photos-add and photos to the app on the test simulator before running.
    @MainActor func testInlineAndFullScreenImageMenus() {
        let app = launchApp()
        let unlinked = app.webViews.images["Fixture unlinked image"]
        assertLoaded(unlinked)
        openMenu(on: unlinked, in: app, inline: true)
        item("保存到相册", in: app).tap()
        XCTAssertTrue(app.staticTexts["已保存到相册"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["已保存到相册"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["关闭"].exists)

        unlinked.tap()
        let zoom = app.webViews.images["完整图片"]
        assertLoaded(zoom)
        openMenu(on: zoom, in: app, inline: false)
        item("保存到相册", in: app).tap()
        XCTAssertTrue(app.staticTexts["已保存到相册"].waitForExistence(timeout: 8))
        app.buttons["关闭"].tap()
        XCTAssertTrue(zoom.waitForNonExistence(timeout: 5))
    }

    @MainActor func testInlineAndFullScreenImageCopyAndShare() {
        let app = launchApp()
        let unlinked = app.webViews.images["Fixture unlinked image"]
        assertLoaded(unlinked)
        openMenu(on: unlinked, in: app, inline: true)
        item("拷贝图片", in: app).tap()
        XCTAssertTrue(app.staticTexts["已拷贝图片"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["已拷贝图片"].waitForNonExistence(timeout: 5))
        XCTAssertFalse(app.buttons["关闭"].exists)

        let linked = app.webViews.images["Fixture linked image"]
        assertLoaded(linked)
        openMenu(on: linked, in: app, inline: true)
        item("转发…", in: app).tap()
        dismissShare(in: app)
        XCTAssertFalse(app.buttons["关闭"].exists)

        unlinked.tap()
        let zoom = app.webViews.images["完整图片"]
        assertLoaded(zoom)
        openMenu(on: zoom, in: app, inline: false)
        item("拷贝图片", in: app).tap()
        XCTAssertTrue(app.staticTexts["已拷贝图片"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["已拷贝图片"].waitForNonExistence(timeout: 5))

        openMenu(on: zoom, in: app, inline: false)
        item("转发…", in: app).tap()
        dismissShare(in: app)
        // On versions that dismiss the sheet via a swipe, the same gesture can close the full-screen image.
        if app.buttons["关闭"].exists { app.buttons["关闭"].tap() }
        XCTAssertTrue(zoom.waitForNonExistence(timeout: 5))
    }

    @MainActor func testLightboxGesturesAndFullWindowHitTesting() {
        let app = launchApp()
        let inline = app.webViews.images["Fixture unlinked image"]
        assertLoaded(inline)
        let zoom = app.webViews.images["完整图片"]
        let close = app.buttons["关闭"]
        let window = app.windows.firstMatch
        let backdrop = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12))

        inline.tap()
        assertLoaded(zoom)
        XCTAssertEqual(zoom.frame.width, window.frame.width, accuracy: 2)
        XCTAssertEqual(zoom.frame.midY, window.frame.midY, accuracy: 2)
        zoom.doubleTap()
        XCTAssertTrue(close.exists)
        zoom.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))

        inline.tap()
        assertLoaded(zoom)
        backdrop.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))

        inline.tap()
        assertLoaded(zoom)
        let start = zoom.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 175)))
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))

        inline.tap()
        assertLoaded(zoom)
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
    }

    @MainActor private func launchApp() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MYRSS_IMAGE_ACTIONS_PROBE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        return app
    }

    @MainActor private func assertLoaded(_ image: XCUIElement) {
        let ready = NSPredicate { _, _ in image.exists && image.isHittable && image.frame.width > 100 }
        expectation(for: ready, evaluatedWith: nil)
        waitForExpectations(timeout: 15)
    }

    @MainActor private func item(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: label).firstMatch
    }

    @MainActor private func openMenu(on image: XCUIElement, in app: XCUIApplication, inline: Bool) {
        let share = item("转发…", in: app)
        XCTAssertTrue(share.waitForNonExistence(timeout: 5))
        image.press(forDuration: 1)
        if !share.waitForExistence(timeout: 5) {
            // WebKit can consume the first press while the previous native menu is dismissing.
            image.press(forDuration: 1)
            XCTAssertTrue(share.waitForExistence(timeout: 5), app.debugDescription)
        }
        XCTAssertTrue(item("保存到相册", in: app).exists)
        XCTAssertTrue(item("拷贝图片", in: app).exists)
        XCTAssertEqual(item("查看大图", in: app).exists, inline)
    }

    @MainActor private func dismissShare(in app: XCUIApplication) {
        let shareSheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 15) || app.sheets.firstMatch.waitForExistence(timeout: 1), app.debugDescription)
        if app.buttons["Done"].isHittable { app.buttons["Done"].tap() }
        else if shareSheet.buttons["关闭"].firstMatch.isHittable { shareSheet.buttons["关闭"].firstMatch.tap() }
        else { app.swipeDown() }
        XCTAssertTrue(shareSheet.waitForNonExistence(timeout: 8))
    }
}
