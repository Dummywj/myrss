import MyRSSKit
import SwiftUI

public struct ConnectionSettingsView: View {
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    @State private var serverURL = ""
    @State private var token = ""
    @State private var testResult: ConnectionState?
    @State private var isWorking = false
    @State private var confirmClear = false

    public init() {}

    public var body: some View {
        let palette = theme.palette
        Form {
            Section {
                TextField("服务地址", text: $serverURL, prompt: Text("https://local.xinsuanzhiqing.com/myrss"))
                    .accessibilityIdentifier("serverURLField")
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .textContentType(.URL)
                    #endif
            } header: {
                Text("服务器")
            } footer: {
                Text("填写服务端根地址，无需包含 /api/v1。非本机地址必须使用 HTTPS；通过 SSH 隧道调试时可使用 http://127.0.0.1:8000。")
            }
            .listRowBackground(palette.cardBackgroundColor)

            Section {
                SecureField(
                    connection.hasToken ? "已保存令牌（留空则保持不变）" : "粘贴令牌",
                    text: $token
                )
                .accessibilityIdentifier("tokenField")
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                if connection.hasToken {
                    Button("清除已保存的令牌", role: .destructive) { confirmClear = true }
                        .disabled(isWorking)
                }
            } header: {
                Text("访问令牌")
            } footer: {
                #if os(macOS)
                Text("令牌由服务端管理员提供，保存在当前用户专用的本机凭据文件中。此 Mac 版本不使用钥匙串。")
                #else
                Text("令牌由服务端管理员提供，仅保存在本机钥匙串中。")
                #endif
            }
            .listRowBackground(palette.cardBackgroundColor)

            Section {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    HStack {
                        Button("测试连接") { Task { await runTest() } }
                            .disabled(isWorking || serverURL.isEmpty)
                        Spacer()
                        Button("保存") { Task { await runSave() } }
                            .keyboardShortcut(.defaultAction)
                            .disabled(isWorking || serverURL.isEmpty || (!connection.hasToken && token.isEmpty))
                    }
                    .disabled(!connection.requests.isOnline || connection.requests.remainingSeconds > 0)
                    if connection.requests.remainingSeconds > 0 {
                        Text("\(connection.requests.remainingSeconds) 秒后可重试").foregroundStyle(palette.secondaryTextColor)
                    }
                }
                if isWorking || connection.isAccessingCredentials {
                    ProgressView().controlSize(.small)
                }
                if let error = connection.settingsError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                }
                if let testResult {
                    ConnectionStatusLabel(state: testResult, prefix: "测试结果：")
                } else {
                    ConnectionStatusLabel(state: connection.state, prefix: "当前状态：")
                }
            }
            .listRowBackground(palette.cardBackgroundColor)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(palette.windowBackgroundColor)
        .themedToolbarBackground(palette.toolbarBackgroundColor)
        .disabled(connection.isAccessingCredentials)
        .navigationTitle("连接设置")
        .onAppear { serverURL = connection.endpoint?.displayString ?? serverURL }
        .onChange(of: connection.endpoint) { _, endpoint in
            if serverURL.isEmpty { serverURL = endpoint?.displayString ?? "" }
        }
        .confirmationDialog("清除令牌后需要重新输入才能访问服务器。", isPresented: $confirmClear) {
            Button("清除令牌", role: .destructive) {
                Task { await connection.clearToken(); testResult = nil }
            }
        }
    }

    private func runTest() async {
        isWorking = true
        defer { isWorking = false }
        testResult = .checking
        testResult = await connection.test(serverURL: serverURL, token: token)
    }

    private func runSave() async {
        isWorking = true
        defer { isWorking = false }
        testResult = nil
        if await connection.save(serverURL: serverURL, token: token) {
            token = ""
            serverURL = connection.endpoint?.displayString ?? serverURL
        }
    }
}

struct ConnectionStatusLabel: View {
    let state: ConnectionState
    var prefix = ""

    var body: some View {
        switch state {
        case .unconfigured:
            Label(prefix + "尚未配置", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .checking:
            Label(prefix + "正在检查…", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.secondary)
        case .connected(let report):
            VStack(alignment: .leading, spacing: 4) {
                Label(prefix + "已连接", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                if !report.ready {
                    Label("服务端数据库或迁移尚未就绪，部分功能可能不可用。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                Text("用户 ID：\(report.userId)").font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        case .unauthorized:
            Label(prefix + "令牌无效或已失效，请输入新令牌。", systemImage: "key.slash").foregroundStyle(.red)
        case .unavailable:
            Label(prefix + "暂时无法连接服务器，请检查网络或服务地址。", systemImage: "wifi.slash")
                .foregroundStyle(.secondary)
        case .failed(let message):
            Label(prefix + message, systemImage: "xmark.octagon").foregroundStyle(.red)
        }
    }
}
