import UIKit
import XCTest

final class PadAdaptiveLayoutUITests: XCTestCase {
    @MainActor func testGlobalSearchMarkedTextAndReaderBack() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchEnvironment["MYRSS_PAD_LAYOUT_PROBE"] = "1"
        app.launchEnvironment["MYRSS_ARTICLE_SEARCH_PROBE"] = "1"
        app.launch()

        let trigger = app.buttons["articleSearchTrigger"]
        let searchField = app.descendants(matching: .any)["articleSearchInput"].firstMatch
        let cancel = app.buttons["取消"]
        XCTAssertTrue(trigger.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        app.swipeUp()
        XCTAssertFalse(trigger.isHittable)
        app.typeKey("k", modifierFlags: .command)
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), app.debugDescription)
        cancel.tap()
        XCTAssertFalse(trigger.isHittable)
        for _ in 0..<3 where !trigger.isHittable { app.swipeDown() }
        XCTAssertTrue(trigger.isHittable, app.debugDescription)
        trigger.tap()
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), app.debugDescription)
        app.buttons["Mark search text"].tap()
        let counter = app.staticTexts["searchProbeCount"]
        XCTAssertTrue(counter.wait(for: \.label, toEqual: "marked 0", timeout: 5), app.debugDescription)
        XCTAssertFalse(counter.wait(for: \.label, toEqual: "marked 1", timeout: 1))
        app.buttons["Commit search text"].tap()
        XCTAssertTrue(counter.wait(for: \.label, toEqual: "marked 1", timeout: 5), app.debugDescription)

        let result = app.buttons.containing(.staticText, identifier: "Fixture Article 1 中文标题").firstMatch
        let row = result.exists ? result : app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Fixture Article 1 中文标题")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
        row.tap()
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10), app.debugDescription)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(searchField.isHittable)
        XCTAssertTrue(cancel.isHittable)
        cancel.tap()

        trigger.tap()
        let history = app.buttons["Fixture中文"]
        XCTAssertTrue(history.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
        history.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
        cancel.tap()

        XCUIDevice.shared.orientation = .landscapeLeft
        let articleListBar = app.navigationBars["Fixture Feed 1"]
        XCTAssertTrue(articleListBar.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertTrue(trigger.isHittable)
        trigger.tap()
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "articleSearchInput").count, 1)
        XCTAssertLessThan(searchField.frame.maxX, app.frame.midX)
        cancel.tap()
        articleListBar.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["myrss"].waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(trigger.isHittable)
        trigger.tap()
        XCTAssertTrue(searchField.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "articleSearchInput").count, 1)
        cancel.tap()
    }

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

    @MainActor func testFindInArticleInPortraitAndLandscape() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = openReader(orientation: .portrait)
        let field = app.textFields["在文章中查找"]
        let find = app.buttons["查找"]
        let close = app.buttons["关闭查找"]
        let next = app.buttons["下一处"]
        let previous = app.buttons["上一处"]

        find.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertGreaterThanOrEqual(field.frame.minY, navigationBar(over: field.frame.midX, in: app).frame.maxY)
        field.typeText("paragraph")
        XCTAssertTrue(app.staticTexts["第 1/85 处"].waitForExistence(timeout: 5), app.debugDescription)
        next.tap()
        XCTAssertTrue(app.staticTexts["第 2/85 处"].waitForExistence(timeout: 5), app.debugDescription)
        previous.tap()
        XCTAssertTrue(app.staticTexts["第 1/85 处"].waitForExistence(timeout: 5), app.debugDescription)
        close.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Article 1 body paragraph 1."].exists)

        XCUIDevice.shared.orientation = .landscapeLeft
        XCTAssertTrue(row(2, in: app).wait(for: \.isHittable, toEqual: true, timeout: 10), app.debugDescription)
        find.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertGreaterThanOrEqual(field.frame.minY, navigationBar(over: field.frame.midX, in: app).frame.maxY)
        field.typeText("body paragraph 3")
        XCTAssertTrue(app.staticTexts["第 1/11 处"].waitForExistence(timeout: 5), app.debugDescription)
        row(2, in: app).tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.webViews.firstMatch.staticTexts["Article 2 body paragraph 1."].waitForExistence(timeout: 5))
    }

    @MainActor func testReaderHeaderActionsInPortrait() throws {
        continueAfterFailure = false
        let app = openReader(orientation: .portrait)
        exerciseHeaderActions(article: 1, in: app)
        scrollHeaderPartway(article: 1, in: app)
        exerciseHeaderActions(article: 1, in: app)
        exerciseBodyAndToolbar(article: 1, in: app)
    }

    @MainActor func testReaderHeaderActionsInLandscapeAndAfterSwitchingArticles() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = openReader(orientation: .landscapeLeft)
        exerciseHeaderActions(article: 1, in: app)
        row(2, in: app).tap()
        exerciseHeaderActions(article: 2, in: app)
        scrollHeaderPartway(article: 2, in: app)
        exerciseHeaderActions(article: 2, in: app)
        exerciseBodyAndToolbar(article: 2, in: app)
    }

    @MainActor func testReaderHeaderTextSelectionAndDragScroll() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad)
        continueAfterFailure = false
        defer { XCUIDevice.shared.orientation = .portrait }
        let app = openReader(orientation: .portrait)

        let title = "Fixture Article 1 中文标题"
        let headerTitle = readerHeaderTitle(article: 1, in: app)
        let headerByline = app.textViews["readerHeaderByline"]
        XCTAssertTrue(headerByline.waitForExistence(timeout: 5), app.debugDescription)
        let bylineText = (headerByline.value as? String) ?? headerByline.label
        XCTAssertTrue(bylineText.contains("Fixture Feed 1"), app.debugDescription)

        // (a) Title supports native partial selection and system Copy menu.
        let titleStart = CGPoint(x: headerTitle.frame.minX + 24, y: headerTitle.frame.midY)
        coordinate(at: titleStart, in: app).doubleTap()
        waitForCopyMenuItem(in: app).tap()
        let copiedTitle = pastedClipboardText(in: app)
        XCTAssertFalse(copiedTitle.isEmpty, "Expected non-empty copied title text")
        XCTAssertTrue(title.contains(copiedTitle), "Expected copied title substring from \(title), got: \(copiedTitle)")

        // Byline also supports native selection and system Copy menu.
        let bylineStart = CGPoint(x: headerByline.frame.minX + 20, y: headerByline.frame.midY)
        coordinate(at: bylineStart, in: app).doubleTap()
        waitForCopyMenuItem(in: app).tap()
        let copiedByline = pastedClipboardText(in: app)
        XCTAssertFalse(copiedByline.isEmpty, "Expected non-empty copied byline text")
        XCTAssertTrue(bylineText.contains(copiedByline), "Expected copied byline substring from \(bylineText), got: \(copiedByline)")

        // Dismiss selection before verifying drag scrolling from title and byline.
        let body = app.webViews.firstMatch.staticTexts["Article 1 body paragraph 1."]
        coordinate(at: CGPoint(x: body.frame.midX, y: body.frame.midY), in: app).tap()

        // (b) Dragging upward starting over the byline scrolls the WKWebView smoothly.
        let action = app.buttons["readerHeaderOpenSource"]
        let beforeBylineDrag = action.frame.minY
        dragUp(from: headerByline.frame, distance: 50, in: app)
        XCTAssertLessThan(action.frame.minY, beforeBylineDrag - 4,
                          "A drag starting over the byline must scroll the web view")

        // Scroll back to the top so the full title is clear of the navigation bar, then verify title drag.
        let webFrame = app.webViews.firstMatch.frame
        let safeMidpoint = CGRect(x: webFrame.midX, y: webFrame.midY, width: 0, height: 0)
        dragUp(from: safeMidpoint, distance: -140, in: app)
        scrollHeaderPartway(article: 1, in: app)
    }

    @MainActor func testDigestOpensTrendingWithoutTranslationToggle() throws {
        continueAfterFailure = false
        let app = openReader(orientation: .portrait, article: 3)
        XCTAssertTrue(app.buttons["readerHeaderOpenSource"].isEnabled)
        XCTAssertFalse(app.buttons["查看原文"].exists)
        XCTAssertFalse(app.buttons["查看译文"].exists)
        assertOpens("https://github.com/trending?since=weekly", in: app)
    }

    @MainActor private func openReader(orientation: UIDeviceOrientation, article: Int = 1) -> XCUIApplication {
        XCUIDevice.shared.orientation = orientation
        let app = XCUIApplication()
        app.launchEnvironment["MYRSS_PAD_LAYOUT_PROBE"] = "1"
        if article == 3 { app.launchEnvironment["MYRSS_PAD_LAYOUT_DIGEST"] = "1" }
        app.launch()
        if orientation == .portrait {
            let feed = app.buttons["Fixture Feed 1"]
            XCTAssertTrue(feed.waitForExistence(timeout: 15), app.debugDescription)
            feed.tap()
        }
        let articleRow = row(article, in: app)
        XCTAssertTrue(articleRow.wait(for: \.isHittable, toEqual: true, timeout: 10), app.debugDescription)
        articleRow.tap()
        let body = app.webViews.firstMatch.staticTexts["Article \(article) body paragraph 1."]
        XCTAssertTrue(body.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        return app
    }

    @MainActor private func exerciseHeaderActions(article: Int, in app: XCUIApplication) {
        let web = app.webViews.firstMatch
        let translated = web.staticTexts["Article \(article) body paragraph 1."]
        let original = web.staticTexts["Article \(article) English paragraph 1."]
        XCTAssertTrue(translated.wait(for: \.isHittable, toEqual: true, timeout: 15), app.debugDescription)
        XCTAssertEqual(web.frame.minY, app.frame.minY, accuracy: 2)
        XCTAssertEqual(web.frame.maxY, app.frame.maxY, accuracy: 2)

        let patched = app.staticTexts["lastPatchedState"]
        for (label, changedLabel, isRead, isStarred) in [
            ("标记未读", "标记已读", false, false),
            ("添加收藏", "取消收藏", false, true),
            ("标记已读", "标记未读", true, true),
            ("取消收藏", "添加收藏", true, false),
        ] {
            tapVisualCenter(app.buttons[label], in: app)
            XCTAssertTrue(app.buttons[changedLabel].waitForExistence(timeout: 5), app.debugDescription)
            let state = "pad-fixture-article-\(article),\(isRead),\(isStarred)"
            XCTAssertTrue(patched.wait(for: \.label, toEqual: state, timeout: 5), app.debugDescription)
        }
        tapVisualCenter(app.buttons["查看原文"], in: app)
        XCTAssertTrue(original.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
        tapVisualCenter(app.buttons["查看译文"], in: app)
        XCTAssertTrue(translated.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
        XCTAssertTrue(app.buttons["查看原文"].exists)
        assertOpens("https://pad-layout-fixture.invalid/document/\(article)", in: app)
    }

    @MainActor private func assertOpens(_ url: String, in app: XCUIApplication) {
        assertOpenURL(url, in: app) { tapVisualCenter(app.buttons["readerHeaderOpenSource"], in: app) }
    }

    @MainActor private func assertOpenURL(_ url: String, in app: XCUIApplication, after action: () -> Void) {
        let opened = app.staticTexts["lastOpenedURL"]
        let previous = (opened.value as? String).flatMap(Int.init) ?? 0
        action()
        XCTAssertTrue(opened.wait(for: \.label, toEqual: url, timeout: 5), app.debugDescription)
        XCTAssertEqual(opened.value as? String, String(previous + 1))
    }

    @MainActor private func scrollHeaderPartway(article: Int, in app: XCUIApplication) {
        let web = app.webViews.firstMatch
        let webFrame = web.frame
        let barBottom = navigationBar(over: webFrame.midX, in: app).frame.maxY
        let header = readerHeaderTitle(article: article, in: app)
        let action = app.buttons["readerHeaderOpenSource"]
        let startY = action.frame.minY
        let distance: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 60 : 34
        dragUp(from: header.frame, distance: distance, in: app)
        let scrolledY = action.frame.minY
        XCTAssertLessThan(scrolledY, startY - 4, "A drag starting over the title must scroll the web view")
        if scrolledY < barBottom {
            // A simulator drag can carry the full header past the bar. Bring the native actions
            // back into view before the next set of taps.
            let safeMidpoint = CGRect(x: webFrame.midX, y: webFrame.midY, width: 0, height: 0)
            dragUp(from: safeMidpoint, distance: -(barBottom - scrolledY + 45), in: app)
        }
        XCTAssertGreaterThanOrEqual(action.frame.minY, barBottom)
    }

    @MainActor private func readerHeaderTitle(article: Int, in app: XCUIApplication) -> XCUIElement {
        let webFrame = app.webViews.firstMatch.frame
        let barBottom = navigationBar(over: webFrame.midX, in: app).frame.maxY
        let title = "Fixture Article \(article) 中文标题"
        let header = app.textViews.matching(identifier: "readerHeaderTitle").allElementsBoundByIndex.first {
            let frame = $0.frame
            return frame.minX >= webFrame.minX && frame.minY >= barBottom
                && ($0.label == title || ($0.value as? String) == title)
        }
        guard let header else {
            XCTFail("Reader title is missing: \(app.debugDescription)")
            return app.textViews["readerHeaderTitle"]
        }
        return header
    }

    @MainActor private func waitForCopyMenuItem(in app: XCUIApplication, timeout: TimeInterval = 5) -> XCUIElement {
        waitForEditMenuItem(labels: ["Copy", "拷贝"], in: app, timeout: timeout)
    }

    @MainActor private func waitForEditMenuItem(labels: [String], in app: XCUIApplication, timeout: TimeInterval = 5) -> XCUIElement {
        let predicate = NSPredicate(format: "label IN %@", labels)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let menuItem = app.menuItems.matching(predicate).firstMatch
            if menuItem.exists && menuItem.isHittable { return menuItem }
            let button = app.buttons.matching(predicate).firstMatch
            if button.exists && button.isHittable { return button }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        let fallback = app.menuItems.matching(predicate).firstMatch
        XCTFail("Expected native edit menu item \(labels) to appear: \(app.debugDescription)")
        return fallback
    }

    @MainActor private func pastedClipboardText(in app: XCUIApplication) -> String {
        let find = app.buttons["查找"]
        let field = app.textFields["在文章中查找"]
        let close = app.buttons["关闭查找"]
        find.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.tap()
        waitForEditMenuItem(labels: ["Paste", "粘贴"], in: app).tap()
        let deadline = Date().addingTimeInterval(3)
        var pasted = ""
        while Date() < deadline {
            if let value = field.value as? String, !value.isEmpty, value != "在文章中查找" {
                pasted = value
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        close.tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 5), app.debugDescription)
        return pasted
    }

    @MainActor private func exerciseBodyAndToolbar(article: Int, in app: XCUIApplication) {
        let web = app.webViews.firstMatch
        let link = web.links["Fixture body link"]
        assertOpenURL("https://pad-layout-fixture.invalid/related/\(article)", in: app) {
            tapVisualCenter(link, in: app)
        }
        let body = web.staticTexts["Article \(article) body paragraph 1."]
        let startY = body.frame.minY
        let bodyStart = web.staticTexts["Article \(article) body paragraph 4."]
        XCTAssertTrue(bodyStart.isHittable)
        dragUp(from: bodyStart.frame, distance: 180, in: app)
        XCTAssertLessThan(body.frame.minY, startY - 100, "A drag starting over the article body must scroll the web view")
        let compactOpen = app.navigationBars.buttons["打开原文"]
        XCTAssertTrue(compactOpen.wait(for: \.isHittable, toEqual: true, timeout: 5), app.debugDescription)
        assertOpenURL("https://pad-layout-fixture.invalid/document/\(article)", in: app) {
            let frame = compactOpen.frame
            coordinate(at: CGPoint(x: frame.midX, y: frame.midY), in: app).tap()
        }
    }

    @MainActor private func dragUp(from frame: CGRect, distance: CGFloat, in app: XCUIApplication) {
        let start = CGPoint(x: frame.midX, y: frame.midY)
        let end = CGPoint(x: start.x, y: start.y - distance)
        coordinate(at: start, in: app).press(forDuration: 0.05, thenDragTo: coordinate(at: end, in: app),
                                           withVelocity: .slow, thenHoldForDuration: 0.25)
    }

    @MainActor private func tapVisualCenter(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), app.debugDescription)
        let frame = element.frame
        XCTAssertGreaterThanOrEqual(frame.minY, navigationBar(over: frame.midX, in: app).frame.maxY)
        coordinate(at: CGPoint(x: frame.midX, y: frame.midY), in: app).tap()
    }

    @MainActor private func navigationBar(over x: CGFloat, in app: XCUIApplication) -> XCUIElement {
        // The first bar belongs to the feed column in landscape and can have a large title.
        app.navigationBars.allElementsBoundByIndex.first { bar in
            let frame = bar.frame
            return x >= frame.minX && x < frame.maxX
        } ?? app.navigationBars.firstMatch
    }

    @MainActor private func coordinate(at point: CGPoint, in app: XCUIApplication) -> XCUICoordinate {
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: point.x, dy: point.y))
    }

    @MainActor private func row(_ index: Int, in app: XCUIApplication) -> XCUIElement {
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Fixture Article \(index)")).firstMatch
    }
}
