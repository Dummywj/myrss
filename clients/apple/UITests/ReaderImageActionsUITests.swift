import XCTest

final class ReaderImageActionsUITests: XCTestCase {
    @MainActor func testInlineAndFullScreenImageMenus() {
        let app = launchApp()
        let unlinked = app.webViews.images["Fixture unlinked image"]
        assertLoaded(unlinked)
        unlinked.tap()
        let zoom = app.images["完整图片"]
        let close = app.buttons["关闭"]
        assertLoaded(zoom)
        captureScreen("White canvas and dark status bar")
        openViewerMenu(on: zoom, in: app)
        captureScreen("Full-screen image action menu")
        item("保存到相册", in: app).tap()
        let photosPermission = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch
        if photosPermission.waitForExistence(timeout: 3) {
            captureScreen("Photos permission over the viewer")
            photosPermission.buttons.matching(NSPredicate(format: "label IN %@", ["Allow", "OK", "允许", "好"])).firstMatch.tap()
        }
        XCTAssertTrue(app.staticTexts["已保存到相册"].waitForExistence(timeout: 8), app.debugDescription)
        captureScreen("Save confirmation over the viewer")

        let fitted = zoom.frame
        zoom.doubleTap()
        XCTAssertGreaterThan(zoom.frame.height, fitted.height)
        zoom.doubleTap()
        XCTAssertEqual(zoom.frame.height, fitted.height, accuracy: 2)
        zoom.pinch(withScale: 2, velocity: 1)
        let pinched = zoom.frame
        XCTAssertGreaterThan(pinched.height, fitted.height)
        let zoomCenter = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        zoomCenter.press(forDuration: 0.05, thenDragTo: zoomCenter.withOffset(CGVector(dx: -90, dy: 0)))
        XCTAssertTrue(close.isHittable)
        XCTAssertLessThan(zoom.frame.midX, pinched.midX - 10)
        zoom.doubleTap()
        XCTAssertEqual(zoom.frame.height, fitted.height, accuracy: 2)
        zoom.tap()
        XCTAssertTrue(zoom.waitForNonExistence(timeout: 5))
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(unlinked.isHittable)

        let link = app.webViews.links["Fixture ordinary link"]
        XCTAssertTrue(link.isHittable)
        let windowOrigin = app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
        let linkOffset = CGVector(dx: link.frame.midX, dy: link.frame.midY)
        unlinked.tap()
        assertLoaded(zoom)
        windowOrigin.withOffset(linkOffset).tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(link.isHittable)

        unlinked.tap()
        assertLoaded(zoom)
        let center = zoom.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.press(forDuration: 0.05, thenDragTo: center.withOffset(CGVector(dx: 0, dy: 175)))
        XCTAssertTrue(close.waitForNonExistence(timeout: 5))
        XCTAssertTrue(unlinked.isHittable)

        unlinked.tap()
        assertLoaded(zoom)
        openViewerMenu(on: zoom, in: app)
        item("转发…", in: app).tap()
        assertShareSheet(in: app)
    }

    @MainActor private func captureScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func openViewerMenu(on image: XCUIElement, in app: XCUIApplication) {
        let share = item("转发…", in: app)
        XCTAssertTrue(share.waitForNonExistence(timeout: 5))
        image.press(forDuration: 1)
        let save = item("保存到相册", in: app)
        let actionsVisible = NSPredicate { _, _ in share.isHittable && save.isHittable }
        expectation(for: actionsVisible, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        XCTAssertTrue(item("拷贝图片", in: app).exists)
        XCTAssertFalse(item("查看大图", in: app).exists)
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
        let zoom = app.images["完整图片"]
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
        let zoom = app.images["完整图片"]
        let close = app.buttons["关闭"]
        let window = app.windows.firstMatch
        let backdrop = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12))

        inline.tap()
        assertLoaded(zoom)
        XCTAssertEqual(zoom.frame.width, window.frame.width, accuracy: 2)
        XCTAssertEqual(zoom.frame.midY, window.frame.midY, accuracy: 2)
        zoom.swipeLeft()
        assertLoaded(zoom)
        XCTAssertEqual(zoom.value as? String, "2 / 2")
        zoom.swipeRight()
        assertLoaded(zoom)
        XCTAssertEqual(zoom.value as? String, "1 / 2")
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

    @MainActor @discardableResult private func assertShareSheet(in app: XCUIApplication) -> XCUIElement {
        let shareSheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssertTrue(shareSheet.waitForExistence(timeout: 15) || app.sheets.firstMatch.waitForExistence(timeout: 1), app.debugDescription)
        captureScreen("System share sheet")
        return shareSheet
    }

    @MainActor private func dismissShare(in app: XCUIApplication) {
        let shareSheet = assertShareSheet(in: app)
        if app.buttons["Done"].isHittable { app.buttons["Done"].tap() }
        else if shareSheet.buttons["关闭"].firstMatch.isHittable { shareSheet.buttons["关闭"].firstMatch.tap() }
        else { app.swipeDown() }
        XCTAssertTrue(shareSheet.waitForNonExistence(timeout: 8))
    }
}
