import MyRSSKit
import SwiftUI
import UniformTypeIdentifiers

enum LibrarySelection: Hashable {
    case all
    case group(String)
    case subscription(String)
}

enum LibraryEditor: Identifiable {
    case newSubscription
    case subscription(Subscription)
    case newGroup(String?)
    case group(FeedGroup)

    var id: String {
        switch self {
        case .newSubscription: return "new-subscription"
        case .subscription(let item): return "subscription-" + item.id
        case .newGroup(let parent): return "new-group-" + (parent ?? "root")
        case .group(let group): return "group-" + group.id
        }
    }
}

struct LibraryDeletion: Identifiable {
    let id: String
    let name: String
    let isGroup: Bool
}

struct MainView: View {
    @Environment(ConnectionModel.self) private var connection
    @Binding var showSettings: Bool
    @State private var library: LibraryModel
    @State private var jobs: JobsModel
    @State private var selection: LibrarySelection? = .all
    @State private var editor: LibraryEditor?
    @State private var deletion: LibraryDeletion?
    @State private var showImport = false
    @State private var showJobs = false
    @State private var fileMessage: String?

    init(client: APIClient, connection: ConnectionModel, showSettings: Binding<Bool>) {
        _showSettings = showSettings
        let message: (Error) -> String = { [weak connection] error in
            connection?.message(for: error) ?? error.localizedDescription
        }
        let library = LibraryModel(client: client, message: message)
        _library = State(initialValue: library)
        _jobs = State(initialValue: JobsModel(client: client, library: library, message: message))
    }

    var body: some View {
        navigation
            .toolbar { mainToolbar }
            .safeAreaInset(edge: .bottom, spacing: 0) { messages }
            .sheet(item: $editor) { request in
                LibraryEditorView(request: request, library: library, jobs: jobs)
            }
            .sheet(isPresented: $showJobs) { JobsView(jobs: jobs, library: library) }
            .fileImporter(isPresented: $showImport, allowedContentTypes: importTypes) { result in
                switch result {
                case .success(let url):
                    fileMessage = nil
                    Task {
                        do {
                            let data = try await Task.detached { try OPMLMultipart.readFile(at: url) }.value
                            if await jobs.importOPML(data: data, filename: url.lastPathComponent) != nil { showJobs = true }
                        } catch { fileMessage = error.localizedDescription }
                    }
                case .failure(let error): fileMessage = error.localizedDescription
                }
            }
            .confirmationDialog(deletion?.isGroup == true ? "删除分组？" : "退订此源？",
                                isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
                                presenting: deletion) { item in
                Button(item.isGroup ? "删除分组" : "退订", role: .destructive) {
                    Task {
                        let success = item.isGroup ? await library.deleteGroup(id: item.id)
                            : await library.deleteSubscription(id: item.id)
                        if success { selection = .all }
                    }
                }
            } message: { item in
                Text(item.isGroup ? "仅可删除空分组“\(item.name)”。" : "将退订“\(item.name)”，之后可重新添加。")
            }
            .task { jobs.resume(); await library.load() }
            .onDisappear { jobs.stopAll() }
    }

    @ViewBuilder private var navigation: some View {
        #if os(macOS)
        NavigationSplitView {
            libraryList
                .navigationSplitViewColumnWidth(min: 240, ideal: 300)
        } detail: {
            scope(selection ?? .all)
        }
        #else
        NavigationStack {
            libraryList
                .navigationDestination(for: LibrarySelection.self) { scope($0) }
        }
        #endif
    }

    private var libraryList: some View {
        List(selection: $selection) {
            NavigationLink(value: LibrarySelection.all) {
                Label { HStack { Text("全部订阅"); Spacer(); Text(library.unreadCount, format: .number).foregroundStyle(.secondary) } }
                    icon: { Image(systemName: "tray.full") }
            }
            Section("分组与订阅") {
                ForEach(library.groupTree) { node in
                    LibraryGroupBranch(node: node, library: library, edit: { editor = $0 },
                                       remove: { deletion = $0 }, refresh: refresh)
                }
                ForEach(library.subscriptions(in: nil)) { subscription in subscriptionLink(subscription) }
            }
            if library.subscriptions.isEmpty && library.groups.isEmpty && !library.isLoading {
                Text(library.isIncomplete ? "订阅加载失败，请重试。" : "暂无订阅，请添加订阅或导入 OPML。")
                    .foregroundStyle(.secondary)
            }
            if library.isLoading { ProgressView("正在加载订阅…") }
        }
        .navigationTitle("myrss")
        .refreshable { await library.load() }
    }

    @ViewBuilder private func scope(_ selected: LibrarySelection) -> some View {
        switch selected {
        case .subscription(let id):
            ArticlePlaceholder(subscription: library.subscriptions.first { $0.id == id })
        case .all, .group:
            let groupId: String? = { if case .group(let id) = selected { return id }; return nil }()
            let items = groupId.map { library.subscriptions(in: $0, includingDescendants: true) } ?? library.subscriptions
            List {
                ForEach(items) { subscription in subscriptionLink(subscription) }
                if items.isEmpty {
                    ContentUnavailableView("暂无订阅", systemImage: "tray", description: Text("可以添加订阅或导入 OPML 文件。"))
                }
            }
            .navigationTitle(groupId.flatMap { id in library.groups.first { $0.id == id }?.name } ?? "全部订阅")
            #if os(macOS)
            .navigationDestination(for: LibrarySelection.self) { selected in
                if case .subscription(let id) = selected {
                    ArticlePlaceholder(subscription: library.subscriptions.first { $0.id == id })
                }
            }
            #endif
        }
    }

    private func subscriptionLink(_ subscription: Subscription) -> some View {
        SubscriptionLink(subscription: subscription, library: library,
                         edit: { editor = .subscription(subscription) },
                         remove: { deletion = LibraryDeletion(id: subscription.id, name: subscription.displayTitle, isGroup: false) },
                         refresh: { refresh([subscription.id]) })
    }

    private func refresh(_ ids: [String]?) {
        Task { if await jobs.refresh(subscriptionIds: ids) != nil { showJobs = true } }
    }

    @ToolbarContentBuilder private var mainToolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button { showSettings = true } label: { Label("连接设置", systemImage: "gearshape") }
            Button { refresh(nil) } label: { Label("刷新全部", systemImage: "arrow.clockwise") }
                .disabled(jobs.isSubmitting)
            Button { showJobs = true } label: { Label("任务（\(jobs.activeCount)）", systemImage: "list.bullet.rectangle") }
            Menu {
                Button("新增订阅", systemImage: "plus") { editor = .newSubscription }
                Button("新增分组", systemImage: "folder.badge.plus") { editor = .newGroup(nil) }
                Button("导入 OPML", systemImage: "square.and.arrow.down") { fileMessage = nil; showImport = true }
                Button("重新加载列表", systemImage: "arrow.triangle.2.circlepath") { Task { await library.load() } }
            } label: { Label("添加与导入", systemImage: "plus") }
            .disabled(library.isMutating || jobs.isSubmitting)
        }
    }

    @ViewBuilder private var messages: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = library.message {
                ErrorBanner(message: message, retry: { Task { await library.load() } })
                if let id = library.duplicateSubscriptionId {
                    Button("查看已有订阅") { selection = .subscription(id); library.clearMessage() }
                }
            }
            if let message = jobs.message {
                ErrorBanner(message: message, retry: jobs.canRetrySubmission ? {
                    Task { if await jobs.retrySubmission() != nil { showJobs = true } }
                } : nil)
            }
            if let fileMessage { ErrorBanner(message: fileMessage, retry: nil) }
            if case .failed(let message) = connection.state { Text(message).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(library.message != nil || jobs.message != nil || fileMessage != nil ? 12 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
    }

    private var importTypes: [UTType] {
        [.xml, UTType(filenameExtension: "opml") ?? .xml]
    }
}

private struct LibraryGroupBranch: View {
    let node: GroupNode
    let library: LibraryModel
    let edit: (LibraryEditor) -> Void
    let remove: (LibraryDeletion) -> Void
    let refresh: ([String]?) -> Void
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ForEach(node.children) { child in
                LibraryGroupBranch(node: child, library: library, edit: edit, remove: remove, refresh: refresh)
            }
            ForEach(library.subscriptions(in: node.id)) { subscription in
                SubscriptionLink(subscription: subscription, library: library,
                                 edit: { edit(.subscription(subscription)) },
                                 remove: { remove(LibraryDeletion(id: subscription.id, name: subscription.displayTitle, isGroup: false)) },
                                 refresh: { refresh([subscription.id]) })
            }
        } label: {
            NavigationLink(value: LibrarySelection.group(node.id)) { Label(node.group.name, systemImage: "folder") }
                .contextMenu {
                    Button("新增子分组") { edit(.newGroup(node.id)) }
                    Button("改名") { edit(.group(node.group)) }
                    Button("移动分组") { edit(.group(node.group)) }
                    Button("删除分组", role: .destructive) { remove(LibraryDeletion(id: node.id, name: node.group.name, isGroup: true)) }
                }
                .swipeActions {
                    Button("删除", role: .destructive) { remove(LibraryDeletion(id: node.id, name: node.group.name, isGroup: true)) }
                    Button("编辑") { edit(.group(node.group)) }.tint(.blue)
                }
        }
    }
}

struct SubscriptionLink: View {
    let subscription: Subscription
    let library: LibraryModel
    let edit: () -> Void
    let remove: () -> Void
    let refresh: () -> Void

    var body: some View {
        NavigationLink(value: LibrarySelection.subscription(subscription.id)) { SubscriptionRow(subscription: subscription) }
            .contextMenu {
                Button("改名", action: edit)
                Button("移动到分组", action: edit)
                Button(subscription.paused ? "恢复订阅" : "暂停订阅", action: togglePause)
                Button("刷新此源", action: refresh)
                Button("退订", role: .destructive, action: remove)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("退订", role: .destructive, action: remove)
                Button("编辑", action: edit).tint(.blue)
            }
            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                Button(subscription.paused ? "恢复" : "暂停", action: togglePause).tint(.orange)
                Button("刷新", action: refresh).tint(.blue)
            }
    }

    private func togglePause() {
        Task { await library.updateSubscription(id: subscription.id, title: subscription.displayTitle,
                                                groupId: subscription.groupId, paused: !subscription.paused) }
    }
}

struct SubscriptionRow: View {
    let subscription: Subscription

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: subscription.paused ? "pause.circle" : (subscription.lastError == nil ? "dot.radiowaves.left.and.right" : "exclamationmark.triangle"))
                .foregroundStyle(subscription.lastError == nil ? Color.secondary : .orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(subscription.displayTitle)
                Text(subscription.paused ? "已暂停 · \(subscription.refreshStatus.displayName)" : subscription.refreshStatus.displayName)
                    .font(.caption).foregroundStyle(.secondary)
                if let error = subscription.lastError {
                    Text(error.message).font(.caption).foregroundStyle(.orange).lineLimit(2)
                }
            }
            Spacer()
            Text(subscription.unreadCount, format: .number).foregroundStyle(.secondary)
                .accessibilityLabel("\(subscription.unreadCount) 篇未读")
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ArticlePlaceholder: View {
    let subscription: Subscription?
    var body: some View {
        ContentUnavailableView(subscription?.displayTitle ?? "订阅不存在", systemImage: "doc.text",
                               description: Text(subscription == nil ? "订阅可能已被删除，请重新加载列表。" : "文章列表将在后续版本提供。"))
            .navigationTitle(subscription?.displayTitle ?? "订阅")
    }
}

struct ErrorBanner: View {
    let message: String
    let retry: (() -> Void)?
    var body: some View {
        HStack(alignment: .top) {
            Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            Spacer()
            if let retry { Button("重试", action: retry) }
        }
        .font(.callout)
        .accessibilityElement(children: .contain)
    }
}

private extension RefreshStatus {
    var displayName: String {
        switch self {
        case .neverFetched: return "尚未刷新"
        case .ok: return "刷新正常"
        case .error: return "刷新失败"
        case .requiresLogin: return "需要登录"
        case .requiresAttention: return "需要处理"
        default: return "未知更新状态"
        }
    }
}
