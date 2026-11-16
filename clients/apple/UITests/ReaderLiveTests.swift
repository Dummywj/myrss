import XCTest
import UIKit

/// Opt-in integration tests: never use a fixture or bypass the connection screen.
final class ReaderLiveTests: XCTestCase {
    @MainActor func shot(_ name: String) throws {
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        // Simulator runner cannot write host /tmp; export attachments after the run.
    }

    @MainActor func openReader() throws -> XCUIApplication {
        guard ProcessInfo.processInfo.environment["TEST_RUNNER_MYRSS_LIVE_TOKEN"] != nil else {
            throw XCTSkip("Use scripts/run-live-ui.py for production integration verification")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        if app.textFields["serverURLField"].waitForExistence(timeout: 10) {
            let token = try XCTUnwrap(ProcessInfo.processInfo.environment["TEST_RUNNER_MYRSS_LIVE_TOKEN"])
            let url = app.textFields["serverURLField"]
            url.tap()
            url.typeText("https://api.yuweijie101.top")
            let field = app.secureTextFields["tokenField"]
            field.tap()
            UIPasteboard.general.string = token
            field.press(forDuration: 1.2)
            app.menuItems["粘贴"].tap()
            UIPasteboard.general.string = ""
            app.buttons["保存"].tap()
        }
        XCTAssertTrue(app.staticTexts["全部订阅"].waitForExistence(timeout: 30), app.debugDescription)
        try shot("01-connected")
        app.staticTexts["全部订阅"].tap()
        let title = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Stargate")).firstMatch
        for _ in 0..<45 {
            if title.exists && title.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(title.exists, app.debugDescription)
        title.tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 30))
        if app.buttons["Not Now"].exists { app.buttons["Not Now"].tap() }
        if app.buttons["以后"].exists { app.buttons["以后"].tap() }
        try shot("02-reader")
        return app
    }


    @MainActor func testBodyVisibleAcrossArticlesAndResume() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MYRSS_BODY_PROBE"] = "1"
        app.launchEnvironment["MYRSS_POSITION_TRACE"] = "/tmp/myrss-body-trace.jsonl"
        app.launch()
        let metric = app.staticTexts["bodyMetrics"]
        XCTAssertTrue(metric.waitForExistence(timeout: 20))
        func values() -> [String: Double] {
            Dictionary(uniqueKeysWithValues: metric.label.split(separator: ",").compactMap {
                let pair = $0.split(separator: "=")
                guard pair.count == 2, let value = Double(pair[1]) else { return nil }
                return (String(pair[0]), value)
            })
        }
        func assertVisible(_ index: Int) {
            let ready = NSPredicate { _, _ in
                let v = values()
                return v["index"] == Double(index) && v["hidden"] == 0 && (v["length"] ?? 0) > 100
                    && (v["header"] ?? 0) > 50
            }
            expectation(for: ready, evaluatedWith: nil)
            waitForExpectations(timeout: 15)
            let v = values()
            print("BODY_VISIBILITY \(metric.label)")
            XCTAssertGreaterThan(v["alpha"] ?? 0, 0)
            XCTAssertGreaterThan(v["width"] ?? 0, 0)
            XCTAssertGreaterThan(v["height"] ?? 0, 0)
            XCTAssertGreaterThanOrEqual(v["nativeTop"] ?? -1, (v["header"] ?? 0) + (v["inset"] ?? 0) - 1)
            XCTAssertLessThan(v["nativeTop"] ?? 9999, v["height"] ?? 0)
            XCTAssertGreaterThan(v["bottom"] ?? 0, v["top"] ?? 0)
            XCTAssertTrue(app.webViews.firstMatch.staticTexts.firstMatch.isHittable)
        }
        for index in 0..<5 {
            assertVisible(index)
            let before = values()
            XCUIDevice.shared.press(.home)
            app.activate()
            assertVisible(index)
            let after = values()
            XCTAssertEqual(before["mutations"], after["mutations"])
            XCTAssertEqual(before["restores"], after["restores"])
            if index < 4 { app.buttons["nextFixture"].tap() }
        }
    }

    @MainActor func testHiddenHeaderClearsStatusAndNavigationPixels() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["MYRSS_BODY_PROBE"] = "1"
        app.launchEnvironment["MYRSS_HEADER_PIXEL_PROBE"] = "1"
        app.launch()
        let metric = app.staticTexts["bodyMetrics"]
        XCTAssertTrue(metric.waitForExistence(timeout: 20))
        func values() -> [String: Double] {
            Dictionary(uniqueKeysWithValues: metric.label.split(separator: ",").compactMap {
                let pair = $0.split(separator: "=")
                guard pair.count == 2, let value = Double(pair[1]) else { return nil }
                return (String(pair[0]), value)
            })
        }
        func waitFor(_ predicate: @escaping ([String: Double]) -> Bool) {
            expectation(for: NSPredicate { _, _ in predicate(values()) }, evaluatedWith: nil)
            waitForExpectations(timeout: 15)
        }
        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.8)) }
        waitFor { ($0["length"] ?? 0) > 100 && $0["visible"] == 1 }
        let title = app.staticTexts["Reader visibility fixture"]
        XCTAssertTrue(title.exists)
        print("HEADER_SHOWN \(metric.label)")
        let web = app.webViews.firstMatch
        web.swipeUp()
        waitFor { $0["visible"] == 0 }
        settle()
        XCTAssertFalse(title.isHittable)
        XCTAssertLessThanOrEqual(values()["headerBottom"] ?? 999, 0.5)
        let chromeBottom = app.navigationBars.firstMatch.frame.maxY
        let hidden = XCUIScreen.main.screenshot()
        app.buttons["referenceHeader"].tap()
        waitFor { ($0["header"] ?? -1) < 1 }
        settle()
        let reference = XCUIScreen.main.screenshot()
        func pixels(_ shot: XCUIScreenshot) throws -> [UInt8] {
            let image = try XCTUnwrap(shot.image.cgImage)
            let scale = Double(image.width) / app.frame.width
            let crop = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: 0, width: image.width,
                                                              height: Int(chromeBottom * scale))))
            var bytes = [UInt8](repeating: 0, count: crop.width * crop.height * 4)
            let context = try XCTUnwrap(CGContext(data: &bytes, width: crop.width, height: crop.height,
                                                  bitsPerComponent: 8, bytesPerRow: crop.width * 4,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
            return bytes
        }
        let a = try pixels(hidden), b = try pixels(reference)
        XCTAssertEqual(a.count, b.count)
        var total = 0.0, changed = 0
        for index in a.indices where index % 4 != 3 {
            let difference = abs(Int(a[index]) - Int(b[index]))
            total += Double(difference)
            if difference > 20 { changed += 1 }
        }
        let channels = Double(a.count / 4 * 3)
        let mean = total / channels, fraction = Double(changed) / channels
        print("HIDDEN_HEADER_PIXELS mean=\(mean) changedFraction=\(fraction) chromeBottom=\(chromeBottom)")
        XCTAssertLessThan(mean, 1.2)
        XCTAssertLessThan(fraction, 0.005)
        for (name, shot) in [("hidden-header", hidden), ("no-header-reference", reference)] {
            let attachment = XCTAttachment(screenshot: shot)
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        }
        app.buttons["referenceHeader"].tap()
        waitFor { ($0["header"] ?? 0) > 50 }
        web.swipeDown()
        waitFor { $0["visible"] == 1 }
        settle()
        XCTAssertTrue(title.exists)
        let v = values()
        XCTAssertEqual((v["headerBottom"] ?? 0) - (v["header"] ?? 0), v["inset"] ?? -1, accuracy: 1)
    }

    @MainActor func testResumeKeepsLiveDocumentAndFullHeader() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["MYRSS_NAVIGATION_PROBE"] = "1"
        app.launchEnvironment["MYRSS_RESUME_PROBE"] = "1"
        app.launchEnvironment["MYRSS_POSITION_TRACE"] = "/tmp/myrss-resume-trace.jsonl"
        app.launch()
        let metric = app.staticTexts["resumeMetrics"]
        XCTAssertTrue(metric.waitForExistence(timeout: 20))
        func values() -> [Double] {
            metric.label.split(separator: ",").compactMap { Double($0.split(separator: "=").last ?? "") }
        }
        let ready = NSPredicate { _, _ in values().count == 3 && values()[0] > 10000 }
        expectation(for: ready, evaluatedWith: nil)
        waitForExpectations(timeout: 20)
        let before = values()
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(metric.waitForExistence(timeout: 10))
        // Allow lifecycle callbacks and any delayed restore work to finish.
        let settled = Date().addingTimeInterval(2)
        while Date() < settled { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        let after = values()
        XCTAssertEqual(after[0], before[0], accuracy: 1)
        XCTAssertEqual(after[1], before[1])
        XCTAssertEqual(after[2], before[2])
        print("RESUME before=\(before) after=\(after)")
        // Pull Notification Center over the reader, then dismiss it without leaving the app.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.01))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
            .press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)))
        app.activate()
        XCTAssertTrue(metric.waitForExistence(timeout: 10))
        let inactiveSettled = Date().addingTimeInterval(2)
        while Date() < inactiveSettled { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
        let resumed = values()
        print("INACTIVE before=\(after) after=\(resumed)")
        XCTAssertEqual(resumed[0], after[0], accuracy: 1)
        XCTAssertEqual(resumed[1], after[1])
        XCTAssertEqual(resumed[2], after[2])
        let web = app.webViews.firstMatch
        web.swipeUp()
        XCTAssertFalse(app.staticTexts["Reader lifecycle fixture"].isHittable)
        web.swipeDown()
        XCTAssertTrue(app.staticTexts["Reader lifecycle fixture"].isHittable)
        XCTAssertFalse(app.navigationBars.staticTexts["Reader lifecycle fixture"].exists)
        XCTAssertTrue(app.buttons["问 AI"].exists)
    }

    @MainActor func testSummaryAndImage() throws {
        let app = try openReader()
        let web = app.webViews.firstMatch
        let summary = web.staticTexts["Haiku 总结"]
        XCTAssertTrue(summary.exists)
        for _ in 0..<30 {
            if summary.isHittable { break }
            web.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(summary.isHittable)
        try shot("03-haiku-summary")
        for _ in 0..<30 {
            if app.buttons["查看原文"].firstMatch.isHittable { break }
            web.swipeDown(velocity: .fast)
        }
        app.buttons["查看原文"].firstMatch.tap()
        XCTAssertTrue(app.buttons["查看译文"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(web.staticTexts["Haiku 总结"].exists)
        try shot("04-original-no-summary")
        app.buttons["查看译文"].firstMatch.tap()
        let image = web.images.firstMatch
        for _ in 0..<5 {
            if image.isHittable { break }
            web.swipeUp()
        }
        image.tap()
        XCTAssertTrue(app.buttons["关闭"].waitForExistence(timeout: 10))
        let full = app.webViews.images["完整图片"]
        XCTAssertTrue(full.waitForExistence(timeout: 10))
        let loaded = NSPredicate { _, _ in full.frame.height > 100 && full.frame.width > 100 }
        expectation(for: loaded, evaluatedWith: nil)
        waitForExpectations(timeout: 45)
        try shot("05-image-viewer")
        let before = full.frame
        full.doubleTap()
        let expanded = NSPredicate { _, _ in full.frame.width > before.width * 1.5 || full.frame.height > before.height * 1.5 }
        expectation(for: expanded, evaluatedWith: nil)
        waitForExpectations(timeout: 5)
        try shot("06-image-zoomed")
        app.buttons["关闭"].tap()
        XCTAssertFalse(app.webViews.images["完整图片"].exists)
        try shot("07-image-closed")
    }

    @MainActor func testChat() throws {
        let app = try openReader()
        app.buttons["问 AI"].tap()
        let prompt = app.descendants(matching: .any).matching(identifier: "输入关于本文的问题").firstMatch
        XCTAssertTrue(prompt.waitForExistence(timeout: 15))
        prompt.tap(); prompt.typeText("用三句话概括本文的主要发现。")
        app.buttons["发送"].tap()
        XCTAssertTrue(app.staticTexts["思考中…"].waitForExistence(timeout: 10))
        try shot("12-chat-thinking")
        let answer = app.staticTexts["chatAnswer"].firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: 150), app.debugDescription)
        try shot("13-chat-revealing")
        let initial = answer.label
        let grows = NSPredicate { _, _ in answer.label.count > initial.count }
        expectation(for: grows, evaluatedWith: nil)
        waitForExpectations(timeout: 10)
        try shot("13b-chat-more-answer")
        // Finish reveal using the visible answer, then clear through the UI.
        answer.tap()
        app.buttons["清空对话"].tap()
        app.buttons.matching(identifier: "清空对话").allElementsBoundByIndex.last!.tap()
        XCTAssertTrue(app.staticTexts["针对当前文章提问，AI 将结合文章内容回答。"].waitForExistence(timeout: 15))
        try shot("14-chat-cleared")
    }
}
