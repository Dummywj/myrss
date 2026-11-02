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
        #endif

        #if os(macOS)
        Settings {
            NavigationStack { ConnectionSettingsView() }
                .environment(connection)
                .frame(width: 520, height: 460)
        }
        #endif
    }
}
