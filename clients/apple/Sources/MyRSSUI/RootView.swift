import MyRSSKit
import SwiftUI

/// App entry content. Shows connection settings until a server and token are configured.
public struct RootView: View {
    @Environment(ConnectionModel.self) private var connection
    @State private var showSettings = false

    public init() {}

    public var body: some View {
        SwiftUI.Group {
            if connection.isConfigured {
                MainView(showSettings: $showSettings)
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

/// Stage-one shell: connection status. Feature screens replace this in later stages.
struct MainView: View {
    @Environment(ConnectionModel.self) private var connection
    @Binding var showSettings: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                ConnectionStatusLabel(state: connection.state)
                if let endpoint = connection.endpoint {
                    Text(endpoint.displayString).font(.callout).foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                HStack {
                    Button("重新检查") { connection.recheck() }
                    Button("连接设置") { showSettings = true }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("myrss")
        }
    }
}
