import Foundation
import Testing
@testable import MyRSSKit

@MainActor
struct ReaderAppearanceTests {
    // The macOS package test runner cannot instantiate UIKit's WKWebView.
    @Test func iosReaderUsesCustomFillWithNativeHandlesAndManualIndicatorInsets() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let host = try String(contentsOf: sources.appendingPathComponent("MyRSSiOSUI/Reader/ReaderWebHost.swift"),
                              encoding: .utf8)
        #expect(host.components(separatedBy: "WKUserScript(source: ArticleHTML.selectionScript").count == 2)
        #expect(host.contains("UITextSelectionDisplayInteraction"))
        #expect(host.contains("TransparentHighlight: UIView, UITextSelectionHighlightView"))
        #expect(host.contains("highlight.backgroundColor = .clear"))
        #expect(host.contains("display.highlightView = highlight"))
        #expect(!host.contains("tintColor = .clear"))
        #expect(!host.contains("display.handleViews ="))
        #expect(host.contains("scrollView.contentInsetAdjustmentBehavior = .never"))
        #expect(host.contains("scrollView.automaticallyAdjustsScrollIndicatorInsets = false"))
        #expect(host.contains("scrollView.contentInset = insets"))
        #expect(host.contains("scrollView.verticalScrollIndicatorInsets = insets"))
    }

    @Test(arguments: ReaderTheme.allCases)
    func selectionAndPersistence(theme: ReaderTheme) throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = ClientPreferences(defaults: defaults)
        #expect(prefs.readerFollowsSystemAppearance)
        #expect(prefs.effectiveTheme(systemDark: false) == .original)
        #expect(prefs.effectiveTheme(systemDark: true) == .charcoal)
        prefs.selectTheme(.sepia, systemDark: false)
        prefs.selectTheme(.black, systemDark: true)
        prefs.selectTheme(theme, systemDark: theme.isDark)
        #expect(prefs.readerFollowsSystemAppearance)
        #expect(prefs.readerTheme == theme)
        #expect(prefs.effectiveTheme(systemDark: theme.isDark) == theme)
        prefs.selectTheme(theme, systemDark: !theme.isDark)
        let saved = ClientPreferences(defaults: defaults)
        #expect(!saved.readerFollowsSystemAppearance)
        #expect(saved.effectiveTheme(systemDark: !theme.isDark) == theme)
        saved.followSystem(true, systemDark: !theme.isDark)
        #expect(saved.effectiveTheme(systemDark: false) == (theme.isDark ? .sepia : theme))
        #expect(saved.effectiveTheme(systemDark: true) == (theme.isDark ? theme : .black))
        let visible = saved.effectiveTheme(systemDark: !theme.isDark)
        saved.followSystem(false, systemDark: !theme.isDark)
        #expect(saved.effectiveTheme(systemDark: theme.isDark) == visible)
    }

    @Test func sizeAndScale() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = ClientPreferences(defaults: defaults)
        #expect(prefs.readerFontSize == 17)
        prefs.readerFontSize = 5
        prefs.changeReaderSize(by: -1)
        #expect(prefs.readerFontSize == 14)
        prefs.changeReaderSize(by: 1)
        #expect(ClientPreferences(defaults: defaults).readerFontSize == 15)
        prefs.readerFontSize = 99
        prefs.changeReaderSize(by: 1)
        #expect(prefs.readerFontSize == 26)
        prefs.changeReaderSize(by: -1)
        #expect(prefs.readerFontSize == 25)
        prefs.changeReaderSize(by: 0)
        #expect(prefs.readerFontSize == 17)
        prefs.readerFontSize = .nan
        #expect(prefs.readerFontSize == 17)
        for size in [14.0, 17, 26] {
            #expect(ReaderLayout.titleSize(fontSize: size) == 24 * size / 17)
            #expect(ReaderLayout.bodyEm(viewportWidth: 390, fontSize: size) == size)
            #expect(ReaderLayout.bodyEm(viewportWidth: 900, fontSize: size) == size * 1.0588)
        }
    }

    @Test(arguments: ReaderTheme.allCases)
    func paintAndReflow(theme: ReaderTheme) {
        let html = ArticleHTML.document(body: "", fontSize: 17, theme: theme)
        let script = ArticleHTML.appearanceScript(theme: theme)
        for (key, value) in theme.colors {
            #expect(html.contains("--\(key): \(value);"))
            #expect(script.contains("setProperty('--\(key)',\"\(value)\")"))
        }
        #expect(html.contains("::selection { background: var(--selection)"))
        #expect(html.contains("line-height: 1.85"))
        #expect(html.contains("line-height: 1.75"))
        for mutation in ["innerHTML", "scroll", "--head", "--fs"] {
            #expect(!script.contains(mutation))
        }
        let size = ArticleHTML.fontSizeScript(27)
        #expect(size.contains("setProperty('--fs', '26.0px')"))
        #expect(size.contains("scrollBy"))
        #expect(!size.contains("innerHTML"))
    }
}
