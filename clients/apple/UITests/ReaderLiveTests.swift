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

    @MainActor func testAnnotations() throws {
        let app = try openReader()
        let web = app.webViews.firstMatch
        let body = web.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Stargate Abilene")).firstMatch
        XCTAssertTrue(body.exists, web.debugDescription)
        body.doubleTap()
        if !app.buttons["高亮"].waitForExistence(timeout: 3) { body.press(forDuration: 1.2) }
        try shot("08-selection-attempt")
        XCTAssertTrue(app.buttons["高亮"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["高亮"].isHittable)
        let date = app.staticTexts["2026年11月8日 03:01"]
        XCTAssertLessThan(app.buttons["高亮"].frame.maxY, date.frame.minY)
        try shot("08-text-selected")
        app.buttons["高亮"].tap()
        let mark = web.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "标注：")).firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 10))
        XCTAssertTrue(mark.isHittable)
        try shot("08b-after-highlight")
        // Edit the saved highlight through the annotation panel.
        app.buttons["注释"].firstMatch.tap()
        XCTAssertTrue(app.cells.firstMatch.waitForExistence(timeout: 10))
        app.cells.firstMatch.press(forDuration: 1.2)
        app.buttons["编辑注释"].tap()
        let editor = app.textViews["注释内容"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap(); editor.typeText("Headless UI verification — remove after test")
        app.buttons["保存"].tap()
        XCTAssertTrue(app.staticTexts["Headless UI verification — remove after test"].waitForExistence(timeout: 10))
        try shot("09-annotation-panel")
        app.buttons["完成"].tap()
        web.swipeDown(velocity: .fast)
        app.buttons["查看原文"].firstMatch.tap()
        XCTAssertTrue(app.buttons["查看译文"].firstMatch.waitForExistence(timeout: 10))
        let original = web.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "Stargate")).firstMatch
        original.press(forDuration: 1.2)
        XCTAssertFalse(app.buttons["高亮"].exists)
        XCTAssertFalse(mark.exists)
        try shot("10-original-marks-hidden")
        app.buttons["查看译文"].firstMatch.tap()
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertTrue(mark.waitForExistence(timeout: 10))
        XCTAssertTrue(mark.isHittable)
        try shot("11-translation-marks-restored")
        app.buttons["注释"].firstMatch.tap()
        app.cells.firstMatch.press(forDuration: 1.2)
        app.buttons["编辑注释"].tap()
        XCTAssertTrue(app.buttons["删除注释"].waitForExistence(timeout: 10))
        app.buttons["删除注释"].tap()
        XCTAssertTrue(app.staticTexts["暂无注释"].waitForExistence(timeout: 10))
        try shot("11b-test-annotation-deleted")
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
