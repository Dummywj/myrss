import MyRSSKit
import SwiftUI

public struct AppSettingsView<TimezoneSheetModifier: ViewModifier>: View {
    @Environment(ConnectionModel.self) private var connection
    @Environment(ClientPreferences.self) private var injectedPreferences: ClientPreferences?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.readerTheme) private var theme
    @State private var fallbackPreferences = ClientPreferences()

    private let timezoneSheetModifier: TimezoneSheetModifier

    private var preferences: ClientPreferences { injectedPreferences ?? fallbackPreferences }

    public init() where TimezoneSheetModifier == EmptyModifier {
        self.init(timezoneSheetModifier: EmptyModifier())
    }

    package init(timezoneSheetModifier: TimezoneSheetModifier) {
        self.timezoneSheetModifier = timezoneSheetModifier
    }

    public var body: some View {
        let palette = theme.palette
        TabView {
            AppearanceSettingsView(preferences: preferences, systemDark: colorScheme == .dark)
                .tabItem { Label("外观", systemImage: "paintpalette") }
            ConnectionSettingsView()
                .tabItem { Label("连接", systemImage: "network") }
            SwiftUI.Group {
                if let client = connection.client {
                    ScheduleSettingsView(client: client, connection: connection, timezoneSheetModifier: timezoneSheetModifier)
                        .id(ObjectIdentifier(client))
                } else {
                    ContentUnavailableView("请先设置连接", systemImage: "network",
                        description: Text("保存服务地址和令牌后可设置自动刷新。"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.windowBackgroundColor)
                }
            }
            .tabItem { Label("调度", systemImage: "clock") }
            StorageSettingsView()
                .tabItem { Label("存储", systemImage: "internaldrive") }
        }
        .background(palette.windowBackgroundColor)
        .themedToolbarBackground(palette.toolbarBackgroundColor)
        .navigationTitle("设置")
    }
}

private struct AppearanceSettingsView: View {
    @Environment(\.readerTheme) private var theme
    let preferences: ClientPreferences
    let systemDark: Bool

    var body: some View {
        let palette = theme.palette
        Form {
            Section("主题与阅读字号") {
                ReaderAppearanceControls(preferences, systemDark: systemDark)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .listRowBackground(palette.cardBackgroundColor)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(palette.windowBackgroundColor)
    }
}

private struct StorageSettingsView: View {
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    @State private var showingClear = false

    private var manager: OfflineCacheManager? { connection.offlineCache }
    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(manager?.totalBytes ?? 0), countStyle: .file)
    }
    private var formattedDate: String {
        guard let date = manager?.lastSyncedAt else { return "" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_Hans")
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter.string(from: date)
    }
    var body: some View {
        let palette = theme.palette
        if let manager {
            @Bindable var manager = manager
            Form {
                Section("概况") {
                    Text("已缓存：\(manager.cachedArticleCount) / \(manager.articleLimit) 篇")
                    Text("占用空间：\(formattedSize)（含正文与图片）")
                    if manager.lastSyncedAt != nil { Text("上次缓存：\(formattedDate)") }
                    if manager.isSyncing {
                        HStack { ProgressView(); Text("正在缓存… \(manager.syncCompleted) / \(manager.syncTotal)") }
                    } else if manager.lastSyncIncomplete {
                        Text("上次缓存未完成，联网后重试")
                    } else if manager.cachedArticleCount > 0 {
                        Text("已是最新")
                    } else if manager.autoPrecacheEnabled {
                        Text("还没有缓存内容。开启自动预缓存，或点「立即缓存」。")
                    } else { Text("自动预缓存已关闭。") }
                    if manager.pendingMutationCount > 0 {
                        Text("待同步：\(manager.pendingMutationCount) 条已读或收藏")
                    }
                }
                .listRowBackground(palette.cardBackgroundColor)
                Section {
                    Toggle("自动预缓存最新 100 篇", isOn: $manager.autoPrecacheEnabled)
                } footer: { Text("在后台保存最新文章，超出的较早文章会自动清理。") }
                .listRowBackground(palette.cardBackgroundColor)
                Section {
                    Button("立即缓存") { Task { await manager.syncNow() } }
                        .disabled(manager.isSyncing || !manager.client.requests.canRequest)
                    Button("清空缓存", role: .destructive) { showingClear = true }
                        .disabled(manager.cachedArticleCount == 0 && manager.totalBytes == 0)
                }
                .listRowBackground(palette.cardBackgroundColor)
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(palette.windowBackgroundColor)
            .task { await manager.refreshStats() }
            .confirmationDialog("清空离线缓存？", isPresented: $showingClear) {
                Button("取消", role: .cancel) {}
                Button("清空", role: .destructive) { Task { await manager.clearCache() } }
            } message: {
                Text("将删除已保存的正文和图片，释放 \(formattedSize)。不影响阅读进度和登录状态，联网后可重新缓存。" + (manager.pendingMutationCount > 0 ? "待同步的已读和收藏会保留。" : ""))
            }
        } else {
            ContentUnavailableView("请先设置连接", systemImage: "network", description: Text("保存服务地址和令牌后可管理离线缓存。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(palette.windowBackgroundColor)
        }
    }
}

private struct ScheduleSettingsView<TimezoneSheetModifier: ViewModifier>: View {
    @Environment(\.readerTheme) private var theme
    @State private var model: SettingsModel
    @State private var showTimezones = false

    let timezoneSheetModifier: TimezoneSheetModifier

    init(client: APIClient, connection: ConnectionModel, timezoneSheetModifier: TimezoneSheetModifier) {
        self.timezoneSheetModifier = timezoneSheetModifier
        _model = State(initialValue: SettingsModel(client: client, message: { [weak connection] error in
            guard connection?.client === client else { return error.localizedDescription }
            return connection?.message(for: error) ?? error.localizedDescription
        }))
    }

    var body: some View {
        @Bindable var draft = model
        let palette = theme.palette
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
            .listRowBackground(palette.cardBackgroundColor)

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
            .listRowBackground(palette.cardBackgroundColor)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(palette.windowBackgroundColor)
        .task { if model.saved == nil { await model.load() } }
        .sheet(isPresented: $showTimezones) {
            TimezonePicker(selected: $draft.timezone)
                .modifier(timezoneSheetModifier)
                .environment(\.readerTheme, theme)
                .tint(palette.accentColor)
                .preferredColorScheme(palette.swiftUIColorScheme)
        }
    }
}

private struct TimezonePicker: View {
    @Binding var selected: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.readerTheme) private var theme
    @State private var search = ""

    var body: some View {
        let palette = theme.palette
        NavigationStack {
            List(SettingsModel.timezones(matching: search), id: \.self) { timezone in
                Button {
                    selected = timezone
                    dismiss()
                } label: {
                    HStack {
                        Text(timezone).foregroundStyle(palette.primaryTextColor)
                        Spacer()
                        if selected == timezone {
                            Image(systemName: "checkmark").foregroundStyle(palette.accentColor)
                        }
                    }
                }
                .buttonStyle(.plain)
                .listRowBackground(selected == timezone ? palette.listSelectionColor : palette.listBackgroundColor)
                .themedListRowSeparator(palette.separatorColor)
            }
            .scrollContentBackground(.hidden)
            .background(palette.listBackgroundColor)
            .themedToolbarBackground(palette.toolbarBackgroundColor)
            .searchable(text: $search, prompt: "搜索 IANA 时区，例如 Asia")
            .navigationTitle("选择时区")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}
