import MyRSSKit
import SwiftUI

public struct AppSettingsView: View {
    @Environment(ConnectionModel.self) private var connection

    public init() {}

    public var body: some View {
        TabView {
            ConnectionSettingsView()
                .tabItem { Label("连接", systemImage: "network") }
            SwiftUI.Group {
                if let client = connection.client {
                    ScheduleSettingsView(client: client, connection: connection)
                        .id(ObjectIdentifier(client))
                } else {
                    ContentUnavailableView("请先设置连接", systemImage: "network",
                        description: Text("保存服务地址和令牌后可设置自动刷新。"))
                }
            }
            .tabItem { Label("调度", systemImage: "clock") }
            ReaderSettingsView()
                .tabItem { Label("阅读", systemImage: "text.book.closed") }
        }
        .navigationTitle("设置")
        #if os(macOS)
        // Keep the grouped forms' scroll areas flexible in both the window and sheet.
        .frame(minWidth: 480, idealWidth: 560, maxWidth: .infinity,
               minHeight: 320, idealHeight: 560, maxHeight: .infinity)
        .background(ResizableWindow(minimum: CGSize(width: 480, height: 320)))
        #endif
    }
}

private struct ScheduleSettingsView: View {
    @State private var model: SettingsModel
    @State private var showTimezones = false

    init(client: APIClient, connection: ConnectionModel) {
        _model = State(initialValue: SettingsModel(client: client, message: { [weak connection] error in
            guard connection?.client === client else { return error.localizedDescription }
            return connection?.message(for: error) ?? error.localizedDescription
        }))
    }

    var body: some View {
        @Bindable var draft = model
        Form {
            Section {
                Toggle("每日自动刷新", isOn: $draft.refreshEnabled)
                TextField("每日时间（HH:mm）", text: $draft.dailyRefreshTime)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .keyboardType(.numbersAndPunctuation)
                    .textInputAutocapitalization(.never)
                    #endif
                TextField("IANA 时区", text: $draft.timezone)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Button("搜索时区…") { showTimezones = true }
                Button("使用设备时区：\(TimeZone.current.identifier)") { model.timezone = TimeZone.current.identifier }
            } header: {
                Text("刷新计划")
            } footer: {
                Text("服务端按每日时间自动采集文章；客户端同步服务端已有的数据。暂停的订阅不参与自动采集。时区最终以服务端校验为准。")
            }
            .disabled(model.isLoading || model.isSaving || model.saved == nil)

            Section {
                if let validation = model.validationMessage { Text(validation).foregroundStyle(.orange) }
                if let message = model.message {
                    ErrorBanner(message: message, retry: {
                        Task { if model.saved == nil { await model.load() } else { await model.save() } }
                    })
                }
                if model.didSave { Label("调度设置已保存", systemImage: "checkmark.circle").foregroundStyle(.green) }
                if model.isLoading || model.isSaving { ProgressView(model.isSaving ? "正在保存…" : "正在加载…") }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    HStack {
                        Button("重新加载") { Task { await model.load() } }
                            .disabled(model.isLoading || model.isSaving || model.hasChanges || !model.requests.canRequest)
                        Spacer()
                        Button("保存") { Task { await model.save() } }
                            .disabled(!model.canSave)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { if model.saved == nil { await model.load() } }
        .sheet(isPresented: $showTimezones) {
            TimezonePicker(selected: $draft.timezone)
        }
    }
}

private struct TimezonePicker: View {
    @Binding var selected: String
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        NavigationStack {
            List(SettingsModel.timezones(matching: search), id: \.self) { timezone in
                Button {
                    selected = timezone
                    dismiss()
                } label: {
                    HStack {
                        Text(timezone)
                        Spacer()
                        if selected == timezone { Image(systemName: "checkmark") }
                    }
                }
                .buttonStyle(.plain)
            }
            .searchable(text: $search, prompt: "搜索 IANA 时区，例如 Asia")
            .navigationTitle("选择时区")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
        #if os(macOS)
        .frame(minWidth: 360, idealWidth: 480, maxWidth: .infinity,
               minHeight: 300, idealHeight: 460, maxHeight: .infinity)
        .background(ResizableWindow(minimum: CGSize(width: 360, height: 300)))
        #endif
    }
}

private struct ReaderSettingsView: View {
    @AppStorage(ReaderPreferences.showTranslationKey) private var showTranslation = true

    var body: some View {
        Form {
            Section {
                Toggle("英文文章显示中文译文", isOn: $showTranslation)
            } footer: {
                Text("英文文章提供完整中文译文时，优先显示译文正文；可在文章标题下切换查看原文。没有译文时显示原文。")
            }
        }
        .formStyle(.grouped)
    }
}
