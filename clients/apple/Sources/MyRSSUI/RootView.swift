import MyRSSKit
import SwiftUI

/// App entry content. Shows connection settings until a server and token are configured.
public struct RootView: View {
    @Environment(ConnectionModel.self) private var connection
    @State private var showSettings = false

    public init() {}

    public var body: some View {
        #if os(macOS)
        GeometryReader { viewport in
            content
                .frame(width: viewport.size.width, height: viewport.size.height, alignment: .topLeading)
        }
        .frame(minWidth: 900, minHeight: 420)
        #else
        content
        #endif
    }

    private var content: some View {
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
                AppSettingsView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { showSettings = false }
                        }
                    }
            }
        }
        .onChange(of: connection.state) { _, state in
            if state == .unauthorized { showSettings = true }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if !connection.requests.isOnline {
                    Label("离线 · 已显示的内容仍可阅读，联网后自动重新查询", systemImage: "wifi.slash")
                        .font(.callout).padding(8).frame(maxWidth: .infinity).background(.regularMaterial)
                } else if connection.requests.remainingSeconds > 0 {
                    Label("请求过于频繁，\(connection.requests.remainingSeconds) 秒后可重试", systemImage: "clock")
                        .font(.callout).padding(8).frame(maxWidth: .infinity).background(.regularMaterial)
                }
            }
        }
    }
}
