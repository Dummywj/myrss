import UIKit
import XCTest

final class BottomInsetTests: XCTestCase {
    @MainActor func testBottomInsets() async throws {
        let fixture = try XCTUnwrap(URL(string: "http://127.0.0.1:18753"))
        let status = URLRequest(url: fixture.appendingPathComponent("fixture/status"), timeoutInterval: 2)
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let (data, _) = try? await URLSession.shared.data(for: status),
              String(decoding: data, as: UTF8.self).contains("myrss-bottom-inset") else {
            throw XCTSkip("Run scripts/bottom-inset-fixture.py and use a disposable iPhone simulator")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launchEnvironment["MYRSS_READING_POSITIONS_FILE"] = "/tmp/myrss-bottom-inset-fixture-\(UUID()).json"
        app.launch()
        let fixtureGroup = app.staticTexts["Fixture group"]
        if app.textFields["serverURLField"].waitForExistence(timeout: 5) {
            let url = app.textFields["serverURLField"]
            url.tap()
            url.typeText(fixture.absoluteString)
            let token = app.secureTextFields["tokenField"]
            token.tap()
            token.typeText("simulator-fixture")
            app.buttons["保存"].tap()
            XCTAssertTrue(fixtureGroup.waitForExistence(timeout: 25), app.debugDescription)
            // Relaunch after saving the fixture connection to dismiss any system AutoFill prompt.
            app.terminate()
            app.launch()
        }

        XCTAssertTrue(fixtureGroup.waitForExistence(timeout: 25), app.debugDescription)
        try assertContinuousBottomBackground(in: shot("01-library"), frame: app.frame)

        let (_, response) = try await URLSession.shared.data(from: fixture.appendingPathComponent("fixture/fail"))
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        app.buttons["添加与导入"].tap()
        app.buttons["同步"].tap()
        let message = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "（500）")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 10), app.debugDescription)
        shot("02-error")
        XCTAssertTrue(message.isHittable)
        XCTAssertGreaterThanOrEqual(app.frame.maxY - message.frame.maxY, 34 + 12)
        app.buttons["重试"].tap()
        XCTAssertTrue(message.waitForNonExistence(timeout: 10))
        try assertContinuousBottomBackground(in: shot("03-error-cleared"), frame: app.frame)

        app.staticTexts["全部订阅"].tap()
        let undated = app.staticTexts["Fixture undated"]
        XCTAssertTrue(undated.waitForExistence(timeout: 15), app.debugDescription)
        try assertContinuousBottomBackground(in: shot("04-article-list"), frame: app.frame)
        undated.tap()
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.staticTexts["Body paragraph 1 for layout verification."].waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(web.frame.maxY, app.frame.maxY, accuracy: 1)
        try assertContinuousBottomBackground(in: shot("05-reader-undated"), frame: app.frame)

        app.navigationBars.buttons.firstMatch.tap()
        let dated = app.staticTexts["Fixture dated"]
        XCTAssertTrue(dated.waitForExistence(timeout: 10))
        dated.tap()
        XCTAssertTrue(web.staticTexts["Body paragraph 1 for layout verification."].waitForExistence(timeout: 15))
        XCTAssertEqual(web.frame.maxY, app.frame.maxY, accuracy: 1)
        let stamp = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-02T08:00:00Z"))
        let localizedDate = stamp.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "zh_CN")))
        let dateLabels = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", localizedDate))
        let meta = dateLabels["example.invalid · \(localizedDate)"]
        XCTAssertTrue(meta.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(dateLabels.count, 1, "The publication date should appear only in the scrolling header")
        XCTAssertLessThan(meta.frame.maxY, web.staticTexts["Body paragraph 1 for layout verification."].frame.minY)
        shot("06-reader-dated-header")

        scrollBodyUp(in: app)
        let midBody = shot("07-reader-dated-mid-body")
        XCTAssertLessThanOrEqual(meta.frame.maxY, web.frame.minY)
        XCTAssertEqual(web.frame.maxY, app.frame.maxY, accuracy: 1)
        let lastParagraph = web.staticTexts["Body paragraph 35 for layout verification."]
        XCTAssertGreaterThan(lastParagraph.frame.minY, app.frame.maxY, "The screenshot should show the middle of the article")
        try assertContinuousBottomBackground(in: midBody, frame: app.frame)

        for _ in 0..<4 { scrollBodyUp(in: app) }
        XCTAssertTrue(lastParagraph.isHittable)
        XCTAssertGreaterThanOrEqual(app.frame.maxY - lastParagraph.frame.maxY, 34)
        shot("08-reader-dated-end")

        app.navigationBars.buttons.firstMatch.tap()
        let plain = app.staticTexts["Fixture plain"]
        XCTAssertTrue(plain.waitForExistence(timeout: 10))
        plain.tap()
        XCTAssertTrue(meta.waitForExistence(timeout: 10))
        let plainBody = app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Plain paragraph 1")).firstMatch
        XCTAssertTrue(plainBody.waitForExistence(timeout: 15))
        XCTAssertFalse(web.exists)
        scrollBodyUp(in: app)
        try assertContinuousBottomBackground(in: shot("09-reader-plain-mid-body"), frame: app.frame)
    }

    @MainActor private func scrollBodyUp(in app: XCUIApplication) {
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.85))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.27))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
    }

    @MainActor @discardableResult
    private func shot(_ name: String) -> XCUIScreenshot {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return screenshot
    }

    @MainActor private func assertContinuousBottomBackground(in screenshot: XCUIScreenshot, frame: CGRect) throws {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let scale = CGFloat(image.height) / frame.height
        let x = (18 * scale).rounded()
        // Sample the left gutter on either side of the home-indicator safe area.
        func rgb(pointsFromBottom: CGFloat) throws -> [UInt8] {
            let y = CGFloat(image.height) - (pointsFromBottom * scale).rounded()
            let pixel = try XCTUnwrap(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                  bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            return [data[0], data[1], data[2]]
        }
        XCTAssertEqual(try rgb(pointsFromBottom: 52), try rgb(pointsFromBottom: 17),
                       "A bottom inset changes the background color in the home-indicator area")
    }
}
