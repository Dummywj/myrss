import MyRSSKit
import MyRSSSharedUI
import SwiftUI

/// App entry content. Shows connection settings until a server and token are configured.
public struct RootView: View {
    @Environment(ConnectionModel.self) private var connection
    @Environment(ClientPreferences.self) private var injectedPreferences: ClientPreferences?
    @Environment(\.colorScheme) private var colorScheme
    @State private var fallbackPreferences = ClientPreferences()
    @State private var showSettings = false

    public init() {}

    private var preferences: ClientPreferences { injectedPreferences ?? fallbackPreferences }

    public var body: some View {
        let theme = preferences.effectiveTheme(systemDark: colorScheme == .dark)
        let palette = theme.palette
        GeometryReader { viewport in
            content(theme: theme, palette: palette)
                .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
        .frame(minWidth: 900, minHeight: 420)
        .background(palette.windowBackgroundColor.ignoresSafeArea())
        .appTheme(theme, preferredColorScheme: preferences.preferredColorScheme)
        .background(MacWindowThemeBridge(palette: palette, preferredColorScheme: preferences.preferredColorScheme))
#if os(macOS)
        .background(MainWindowTitlebarZoom())
#endif
    }

    private func content(theme: ReaderTheme, palette: AppThemePalette) -> some View {
        SwiftUI.Group {
            if let client = connection.client {
                MainView(client: client, connection: connection, showSettings: $showSettings, preferences: preferences)
                    .id(ObjectIdentifier(client))
            } else {
                NavigationStack { ConnectionSettingsView() }
                    .background(palette.windowBackgroundColor.ignoresSafeArea())
                    .themedToolbarBackground(palette.toolbarBackgroundColor)
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                MacAppSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showSettings = false }
                        }
                    }
            }
            .environment(preferences)
            .background(palette.windowBackgroundColor.ignoresSafeArea())
            .themedToolbarBackground(palette.toolbarBackgroundColor)
            .appTheme(theme, preferredColorScheme: preferences.preferredColorScheme)
            .background(MacWindowThemeBridge(palette: palette, preferredColorScheme: preferences.preferredColorScheme))
        }
        .onChange(of: connection.state) { _, state in
            if state == .unauthorized { showSettings = true }
        }
    }
}
