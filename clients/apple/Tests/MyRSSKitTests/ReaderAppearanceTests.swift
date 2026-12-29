import Foundation
import Testing
@testable import MyRSSKit
#if os(macOS)
import AppKit
import SwiftUI
@testable import MyRSSMacUI
#endif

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

    @Test func liquidGlassNavigationKeepsAutomaticBackgroundVisibility() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let appearance = try String(
            contentsOf: sources.appendingPathComponent("MyRSSSharedUI/ReaderAppearance.swift"),
            encoding: .utf8
        )
        // The macOS test runner can guard the modifier; the title itself renders in UIKit.
        let liquidGlass = try #require(appearance.range(of: "if #available(iOS 26.0, *) {"))
        let olderIOS = try #require(appearance.range(of: "} else if #available(iOS 18.0, *) {",
                                                     range: liquidGlass.upperBound..<appearance.endIndex))
        let modifier = appearance[liquidGlass.upperBound..<olderIOS.lowerBound]
        #expect(modifier.contains("toolbarBackground(color, for: .navigationBar)"))
        #expect(!modifier.contains(".visible"))
    }

    @Test(arguments: ReaderTheme.allCases)
    func selectionAndPersistence(theme: ReaderTheme) throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = ClientPreferences(defaults: defaults)
        #expect(prefs.readerFollowsSystemAppearance)
        #expect(prefs.preferredThemeColorScheme == nil)
        #expect(prefs.effectiveTheme(systemDark: false) == .original)
        #expect(prefs.effectiveTheme(systemDark: true) == .charcoal)
        prefs.selectTheme(.sepia, systemDark: false)
        prefs.selectTheme(.black, systemDark: true)
        prefs.selectTheme(theme, systemDark: theme.isDark)
        #expect(prefs.readerFollowsSystemAppearance)
        #expect(prefs.preferredThemeColorScheme == nil)
        #expect(prefs.readerTheme == theme)
        #expect(prefs.effectiveTheme(systemDark: theme.isDark) == theme)
        prefs.selectTheme(theme, systemDark: !theme.isDark)
        let saved = ClientPreferences(defaults: defaults)
        #expect(!saved.readerFollowsSystemAppearance)
        #expect(saved.preferredThemeColorScheme == theme.colorScheme)
        #expect(saved.effectiveTheme(systemDark: !theme.isDark) == theme)
        saved.followSystem(true, systemDark: !theme.isDark)
        #expect(saved.preferredThemeColorScheme == nil)
        #expect(saved.effectiveTheme(systemDark: false) == (theme.isDark ? .sepia : theme))
        #expect(saved.effectiveTheme(systemDark: true) == (theme.isDark ? theme : .black))
        let visible = saved.effectiveTheme(systemDark: !theme.isDark)
        saved.followSystem(false, systemDark: !theme.isDark)
        #expect(saved.preferredThemeColorScheme == visible.colorScheme)
        #expect(saved.effectiveTheme(systemDark: theme.isDark) == visible)
    }

    @Test(arguments: ReaderTheme.allCases)
    func unifiedPaletteTokensHierarchyAndContrast(theme: ReaderTheme) throws {
        let palette = theme.palette
        #expect(palette.colorScheme == (theme.isDark ? .dark : .light))
        #expect(palette.readerBackground == theme.background)
        #expect(palette.allHexTokens.count == 19)
        for (name, hex) in palette.allHexTokens {
            #expect(ThemeColorMetrics.rgbComponents(hex: hex) != nil, "Invalid hex for \(theme.rawValue).\(name): \(hex)")
        }

        // Three-column depth hierarchy: distinct tones across sidebar, list, and reader.
        #expect(palette.sidebarBackground != palette.listBackground)
        #expect(palette.listBackground != palette.readerBackground)
        #expect(palette.sidebarBackground != palette.readerBackground)
        #expect(palette.sidebarSelection != palette.sidebarBackground)
        #expect(palette.sidebarBatchSelection != palette.sidebarSelection)
        #expect(palette.listSelection != palette.listBackground)
        #expect(palette.rowHover != palette.listBackground)

        let sidebarL = try #require(ThemeColorMetrics.relativeLuminance(hex: palette.sidebarBackground))
        let listL = try #require(ThemeColorMetrics.relativeLuminance(hex: palette.listBackground))
        let readerL = try #require(ThemeColorMetrics.relativeLuminance(hex: palette.readerBackground))
        if theme.isDark {
            #expect(sidebarL < 0.05 && listL < 0.05 && readerL < 0.05)
        } else {
            #expect(sidebarL < listL && listL < readerL)
        }

        // WCAG contrast checks for primary, secondary, and tertiary text on chrome and selection surfaces.
        let mainSurfaces = [
            palette.sidebarBackground,
            palette.listBackground,
            palette.readerBackground,
            palette.sidebarSelection,
            palette.listSelection,
            palette.cardBackground,
        ]
        for surface in mainSurfaces {
            let primaryContrast = try #require(ThemeColorMetrics.contrastRatio(foreground: palette.primaryText, background: surface))
            #expect(primaryContrast >= 7.0, "Low primary text contrast \(primaryContrast) in \(theme.rawValue) on \(surface)")
            let secondaryContrast = try #require(ThemeColorMetrics.contrastRatio(foreground: palette.secondaryText, background: surface))
            #expect(secondaryContrast >= 4.5, "Low secondary text contrast \(secondaryContrast) in \(theme.rawValue) on \(surface)")
        }
        for surface in [palette.readerBackground, palette.listBackground] {
            let tertiaryContrast = try #require(ThemeColorMetrics.contrastRatio(foreground: palette.tertiaryText, background: surface))
            #expect(tertiaryContrast >= 3.0, "Low tertiary text contrast \(tertiaryContrast) in \(theme.rawValue) on \(surface)")
        }
    }

    @Test(arguments: ReaderTheme.allCases)
    func imageViewerPaletteFollowsReaderSurfaceAndKeepsControlsLegible(theme: ReaderTheme) throws {
        let reader = theme.palette
        let viewer = theme.imageViewerPalette
        #expect(viewer.background == reader.readerBackground)
        #expect(viewer.controlBackground == reader.cardSubtleBackground)
        #expect(viewer.controlForeground == reader.primaryText)
        #expect(viewer.controlBorder == reader.separator)
        #expect(viewer.feedbackBackground == reader.controlBackground)
        #expect(viewer.feedbackForeground == reader.primaryText)
        #expect(viewer.colorScheme == reader.colorScheme)

        for surface in [viewer.controlBackground, viewer.feedbackBackground] {
            let contrast = try #require(ThemeColorMetrics.contrastRatio(
                foreground: viewer.controlForeground, background: surface))
            #expect(contrast >= 4.5, "Low image viewer control contrast \(contrast) in \(theme.rawValue)")
        }
    }

    @Test func sizeHalfPointSteppingFormattingAndLegacyIntCompatibility() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let prefs = ClientPreferences(defaults: defaults)
        #expect(prefs.readerFontSize == 17)
        #expect(ReaderLayout.fontSizeStep == 0.5)

        // Boundary clamping and 0.5pt stepping from minimum.
        prefs.readerFontSize = 5
        #expect(prefs.readerFontSize == 14)
        prefs.changeReaderSize(by: -1)
        #expect(prefs.readerFontSize == 14)
        prefs.changeReaderSize(by: 1)
        #expect(prefs.readerFontSize == 14.5)
        #expect(ClientPreferences(defaults: defaults).readerFontSize == 14.5)
        prefs.changeReaderSize(by: 1)
        #expect(prefs.readerFontSize == 15)

        // Full sweep up to 26pt and back down to 14pt with exact 0.5pt precision.
        prefs.readerFontSize = 14
        for step in 1...24 {
            prefs.changeReaderSize(by: 1)
            #expect(prefs.readerFontSize == 14.0 + Double(step) * 0.5)
        }
        #expect(prefs.readerFontSize == 26)
        prefs.changeReaderSize(by: 1)
        #expect(prefs.readerFontSize == 26)
        prefs.changeReaderSize(by: -1)
        #expect(prefs.readerFontSize == 25.5)

        // Reset, floating-point snap, and non-finite fallback.
        prefs.changeReaderSize(by: 0)
        #expect(prefs.readerFontSize == 17)
        #expect(ReaderLayout.clamp(16.5000000001) == 16.5)
        #expect(ReaderLayout.clamp(16.24) == 16.0)
        #expect(ReaderLayout.clamp(16.25) == 16.5)
        prefs.readerFontSize = .nan
        #expect(prefs.readerFontSize == 17)

        // Concise display formatting.
        #expect(ReaderLayout.formattedFontSize(16) == "16 pt")
        #expect(ReaderLayout.formattedFontSize(16.5) == "16.5 pt")
        #expect(ReaderLayout.formattedFontSize(17) == "17 pt")
        #expect(ReaderLayout.formattedFontSize(25.5) == "25.5 pt")
        #expect(ReaderLayout.formattedFontSize(16.5000000001) == "16.5 pt")

        // Backward compatibility with legacy Int values stored in UserDefaults.
        defaults.set(18 as Int, forKey: "myrss.prefs.readerFontSize")
        let fromLegacyInt = ClientPreferences(defaults: defaults)
        #expect(fromLegacyInt.readerFontSize == 18)
        fromLegacyInt.changeReaderSize(by: -1)
        #expect(fromLegacyInt.readerFontSize == 17.5)
        #expect(ClientPreferences(defaults: defaults).readerFontSize == 17.5)

        // Corrupt Bool/String values fall back safely to default 17pt.
        defaults.set(true, forKey: "myrss.prefs.readerFontSize")
        #expect(ClientPreferences(defaults: defaults).readerFontSize == 17)
        defaults.set("invalid", forKey: "myrss.prefs.readerFontSize")
        #expect(ClientPreferences(defaults: defaults).readerFontSize == 17)

        for size in [14.0, 16.5, 17, 25.5, 26] {
            #expect(ReaderLayout.titleSize(fontSize: size) == 24 * size / 17)
            #expect(ReaderLayout.bodyEm(viewportWidth: 390, fontSize: size) == size)
            #expect(ReaderLayout.bodyEm(viewportWidth: 900, fontSize: size) == size * 1.0588)
        }
    }

    @Test(arguments: ReaderTheme.allCases)
    func paintAndReflow(theme: ReaderTheme) {
        let html = ArticleHTML.document(body: "", fontSize: 16.5, theme: theme)
        let script = ArticleHTML.appearanceScript(theme: theme)
        #expect(html.contains("--fs: 16.5px;"))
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
        let halfSize = ArticleHTML.fontSizeScript(16.5)
        #expect(halfSize.contains("setProperty('--fs', '16.5px')"))
        let size = ArticleHTML.fontSizeScript(27)
        #expect(size.contains("setProperty('--fs', '26.0px')"))
        #expect(size.contains("scrollBy"))
        #expect(!size.contains("innerHTML"))
    }

    #if os(macOS)
    @Test func macWindowAppliesUnifiedThemeChromeAndHidesNativeTableSelection() async throws {
        try await withSharedHost {
            _ = NSApplication.shared
            let fixture = ArticleHTTPFixture { request in
                switch request.url?.path {
                case "/api/v1/articles": return json(200, articlePage([articleJSON()]))
                default: return json(404, "{}")
                }
            }
            let suiteName = "app.myrss.mac-theme.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }

            let preferences = ClientPreferences(defaults: defaults)
            preferences.selectTheme(.sepia, systemDark: true) // Locks to explicit light sepia

            let connection = ConnectionModel(tokenStore: InMemoryTokenStore())
            let client = APIClient(endpoint: testEndpoint, token: "test-token", session: fixture.session, maxNetworkRetries: 0)
            let navigation = MacNavigationState(selection: .all)
            let controller = NSHostingController(rootView: MainView(client: client, connection: connection,
                                                                     showSettings: .constant(false), preferences: preferences,
                                                                     macNavigation: navigation)
                .environment(connection))
            let frame = NSRect(x: -20000, y: -20000, width: 1100, height: 700)
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = controller
            window.setContentSize(frame.size)
            window.setFrameOrigin(frame.origin)

            @MainActor func allViews(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews(in:)) }
            @MainActor func waitUntil(_ description: String, _ predicate: () -> Bool) async throws {
                let clock = ContinuousClock()
                let deadline = clock.now + .seconds(4)
                repeat {
                    controller.view.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    if predicate() { return }
                    try await Task.sleep(for: .milliseconds(25))
                } while clock.now < deadline
                try #require(predicate(), Comment(rawValue: description))
            }

            do {
                let expectedSepia = NSColor.myrssHex(ReaderTheme.sepia.palette.windowBackground)
                let deadline = ContinuousClock.now + .seconds(4)
                while ContinuousClock.now < deadline {
                    controller.view.layoutSubtreeIfNeeded()
                    window.displayIfNeeded()
                    let tables = allViews(in: controller.view).compactMap { $0 as? NSTableView }
                    if window.backgroundColor == expectedSepia
                        && window.appearance?.name == .aqua
                        && tables.count >= 2
                        && tables.allSatisfy({ $0.selectionHighlightStyle == .none && $0.backgroundColor.alphaComponent == 0 }) {
                        break
                    }
                    try await Task.sleep(for: .milliseconds(25))
                }
                let tables = allViews(in: controller.view).compactMap { $0 as? NSTableView }
                #expect(window.backgroundColor == expectedSepia)
                #expect(window.appearance?.name == .aqua)
                #expect(tables.count >= 2)
                for table in tables {
                    #expect(table.selectionHighlightStyle == .none)
                    #expect(table.backgroundColor.alphaComponent == 0)
                }

                preferences.selectTheme(.black, systemDark: false)
                let expectedBlack = NSColor.myrssHex(ReaderTheme.black.palette.windowBackground)
                try await waitUntil("black dark window background and darkAqua appearance") {
                    window.backgroundColor == expectedBlack && window.appearance?.name == .darkAqua
                }

                preferences.followSystem(true, systemDark: false)
                try await waitUntil("follow-system clears explicit NSWindow appearance override") {
                    window.appearance == nil
                }
            }

            window.contentViewController = nil
            window.close()
            try? await Task.sleep(for: .milliseconds(100))
            fixture.close()
        }
    }
    #endif
}
