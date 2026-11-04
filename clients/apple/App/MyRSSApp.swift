import MyRSSKit
import MyRSSUI
import SwiftUI

@main
struct MyRSSApp: App {
    @State private var connection = ConnectionModel()
    #if os(macOS)
    @Environment(\.openWindow) private var openWindow
    #endif

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(connection)
                .task { await connection.load() }
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { openWindow(id: "myrss-update") }
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") { openWindow(id: "myrss-settings") }
                    .keyboardShortcut(",")
            }
        }
        #endif

        #if os(macOS)
        Window("设置", id: "myrss-settings") {
            NavigationStack { AppSettingsView() }
                .environment(connection)
        }
        .defaultSize(width: 560, height: 560)
        .windowResizability(.contentMinSize)

        Window("检查更新", id: "myrss-update") {
            UpdateView()
        }
        .windowResizability(.contentMinSize)
        #endif
    }
}
