import MyRSSKit
import SwiftUI

/// App entry content. Shows connection settings until a server and token are configured.
public struct RootView: View {
    @Environment(ConnectionModel.self) private var connection
    @State private var showSettings = false

    public init() {}

    public var body: some View {
        SwiftUI.Group {
            if let client = connection.client {
                MainView(client: client, connection: connection, showSettings: $showSettings)
                    .id(ObjectIdentifier(client))
            } else {
                NavigationStack { ConnectionSettingsView() }
            }
        }
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                ConnectionSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showSettings = false }
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 480, minHeight: 420)
            #endif
        }
        .onChange(of: connection.state) { _, state in
            if state == .unauthorized { showSettings = true }
        }
    }
}
