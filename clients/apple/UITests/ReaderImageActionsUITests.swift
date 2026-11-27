import XCTest

final class ReaderImageActionsUITests: XCTestCase {
    @MainActor func testInlineAndFullScreenImageMenus() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MYRSS_IMAGE_ACTIONS_PROBE"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()

        let unlinked = app.webViews.images["Fixture unlinked image"]
        let linked = app.webViews.images["Fixture linked image"]
        assertLoaded(unlinked)
        unlinked.press(forDuration: 1)
        assertMenu(in: app, inline: true)
        item("拷贝图片", in: app).tap()
        XCTAssertTrue(app.staticTexts["已拷贝图片"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["关闭"].exists)

        assertLoaded(linked)
        linked.press(forDuration: 1)
        assertMenu(in: app, inline: true)
        item("转发…", in: app).tap()
        dismissShare(in: app)
        XCTAssertFalse(app.buttons["关闭"].exists)

        unlinked.tap()
        let zoom = app.webViews.images["完整图片"]
        assertLoaded(zoom)
        zoom.press(forDuration: 1)
        assertMenu(in: app, inline: false)
        item("转发…", in: app).tap()
        dismissShare(in: app)
        zoom.press(forDuration: 1)
        assertMenu(in: app, inline: false)
        item("拷贝图片", in: app).tap()
        XCTAssertTrue(app.staticTexts["已拷贝图片"].waitForExistence(timeout: 5))
        app.buttons["关闭"].tap()
        XCTAssertFalse(zoom.exists)
    }

    @MainActor private func assertLoaded(_ image: XCUIElement) {
        let ready = NSPredicate { _, _ in image.exists && image.isHittable && image.frame.width > 100 }
        expectation(for: ready, evaluatedWith: nil)
        waitForExpectations(timeout: 15)
    }

    @MainActor private func item(_ label: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: label).firstMatch
    }

    @MainActor private func assertMenu(in app: XCUIApplication, inline: Bool) {
        let share = item("转发…", in: app)
        XCTAssertTrue(share.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(item("保存到相册", in: app).exists)
        XCTAssertTrue(item("拷贝图片", in: app).exists)
        XCTAssertEqual(item("查看大图", in: app).exists, inline)
    }

    @MainActor private func dismissShare(in app: XCUIApplication) {
        let shareSheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 15) || app.sheets.firstMatch.waitForExistence(timeout: 1), app.debugDescription)
        if app.buttons["Done"].exists { app.buttons["Done"].tap() }
        else if app.buttons["关闭"].exists { app.buttons["关闭"].tap() }
        else { app.swipeDown() }
    }
}
