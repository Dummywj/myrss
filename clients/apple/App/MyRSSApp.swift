import MyRSSKit
import MyRSSUI
import SwiftUI

@main
struct MyRSSApp: App {
    @State private var connection = ConnectionModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(connection)
                .task { connection.load() }
        }
        #if os(macOS)
        .defaultSize(width: 1100, height: 720)
        .windowResizability(.contentMinSize)
        #endif

        #if os(macOS)
        Settings {
            NavigationStack { AppSettingsView() }
                .environment(connection)
        }
        .defaultSize(width: 560, height: 560)
        .windowResizability(.contentMinSize)
        #endif
    }
}
