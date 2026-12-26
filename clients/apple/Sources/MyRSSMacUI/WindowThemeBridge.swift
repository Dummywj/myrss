import AppKit
import MyRSSKit
import MyRSSSharedUI
import SwiftUI

extension NSColor {
    static func myrssHex(_ hex: String) -> NSColor {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        let value = UInt64(digits, radix: 16) ?? 0
        if digits.count == 8 {
            return NSColor(
                srgbRed: CGFloat((value >> 24) & 0xff) / 255,
                green: CGFloat((value >> 16) & 0xff) / 255,
                blue: CGFloat((value >> 8) & 0xff) / 255,
                alpha: CGFloat(value & 0xff) / 255
            )
        }
        return NSColor(
            srgbRed: CGFloat((value >> 16) & 0xff) / 255,
            green: CGFloat((value >> 8) & 0xff) / 255,
            blue: CGFloat(value & 0xff) / 255,
            alpha: 1
        )
    }
}

/// Synchronizes NSWindow background, appearance, and split-view table chrome with the active theme palette.
struct MacWindowThemeBridge: NSViewRepresentable {
    let palette: AppThemePalette
    let preferredColorScheme: ColorScheme?
    var stylesTables = false

    func makeNSView(context: Context) -> BridgeView {
        BridgeView(palette: palette, preferredColorScheme: preferredColorScheme, stylesTables: stylesTables)
    }

    func updateNSView(_ view: BridgeView, context: Context) {
        view.palette = palette
        view.preferredColorScheme = preferredColorScheme
        view.stylesTables = stylesTables
        view.applyNowAndDeferred()
    }

    final class BridgeView: NSView {
        var palette: AppThemePalette
        var preferredColorScheme: ColorScheme?
        var stylesTables: Bool
        private var scheduled = false

        init(palette: AppThemePalette, preferredColorScheme: ColorScheme?, stylesTables: Bool) {
            self.palette = palette
            self.preferredColorScheme = preferredColorScheme
            self.stylesTables = stylesTables
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyNowAndDeferred()
        }

        override func layout() {
            super.layout()
            apply()
        }

        func applyNowAndDeferred() {
            apply()
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.apply()
            }
        }

        func apply() {
            guard let window else { return }
            let windowBG = NSColor.myrssHex(palette.windowBackground)
            if window.backgroundColor != windowBG {
                window.backgroundColor = windowBG
            }
            let targetAppearance: NSAppearance?
            switch preferredColorScheme {
            case .dark: targetAppearance = NSAppearance(named: .darkAqua)
            case .light: targetAppearance = NSAppearance(named: .aqua)
            case nil: targetAppearance = nil
            @unknown default: targetAppearance = nil
            }
            if window.appearance?.name != targetAppearance?.name {
                window.appearance = targetAppearance
            }
            guard stylesTables, let root = window.contentView else { return }
            MacWindowThemeBridge.styleTables(in: root)
        }
    }

    @MainActor
    static func styleTables(in view: NSView) {
        if let table = view as? NSTableView {
            if table.selectionHighlightStyle != .none {
                table.selectionHighlightStyle = .none
            }
            if table.backgroundColor.alphaComponent != 0 {
                table.backgroundColor = .clear
            }
            if table.usesAlternatingRowBackgroundColors {
                table.usesAlternatingRowBackgroundColors = false
            }
            if let scrollView = table.enclosingScrollView, scrollView.drawsBackground {
                scrollView.drawsBackground = false
            }
        }
        for child in view.subviews {
            styleTables(in: child)
        }
    }
}

/// Keeps enclosing window tables free of AppKit's default cold-gray/blue selection highlight and opaque background.
struct MacTableThemeBridge: NSViewRepresentable {
    func makeNSView(context: Context) -> StylerView { StylerView() }
    func updateNSView(_ view: StylerView, context: Context) {
        view.applyNowAndDeferred()
    }

    final class StylerView: NSView {
        private var scheduled = false

        init() {
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyNowAndDeferred()
        }

        override func layout() {
            super.layout()
            apply()
        }

        func applyNowAndDeferred() {
            apply()
            guard !scheduled else { return }
            scheduled = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduled = false
                self.apply()
            }
        }

        func apply() {
            guard let root = window?.contentView else { return }
            MacWindowThemeBridge.styleTables(in: root)
        }
    }
}

/// Applies the full-window unified theme (background, toolbar, accent, colorScheme, NSWindow chrome)
/// for standalone macOS windows such as Settings and Check for Updates.
public struct MacThemedWindowContainer<Content: View>: View {
    @Environment(ClientPreferences.self) private var injectedPreferences: ClientPreferences?
    @Environment(\.colorScheme) private var colorScheme
    @State private var fallbackPreferences = ClientPreferences()
    private let content: () -> Content

    public init(@ViewBuilder content: @escaping () -> Content) {
        self.content = content
    }

    private var preferences: ClientPreferences { injectedPreferences ?? fallbackPreferences }

    public var body: some View {
        let theme = preferences.effectiveTheme(systemDark: colorScheme == .dark)
        let palette = theme.palette
        content()
            .background(palette.windowBackgroundColor.ignoresSafeArea())
            .themedToolbarBackground(palette.toolbarBackgroundColor)
            .appTheme(theme, preferredColorScheme: preferences.preferredColorScheme)
            .background(MacWindowThemeBridge(palette: palette, preferredColorScheme: preferences.preferredColorScheme))
    }
}
