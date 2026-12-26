import MyRSSKit
import SwiftUI

package struct LibraryEditorView: View {
    package init(request: LibraryEditor, library: LibraryModel, jobs: JobsModel, onMove: @escaping () -> Void) {
        self.request = request
        self.library = library
        self.jobs = jobs
        self.onMove = onMove
    }
    @Environment(\.dismiss) private var dismiss
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.readerTheme) private var theme
    let request: LibraryEditor
    let library: LibraryModel
    let jobs: JobsModel
    let onMove: () -> Void
    @State private var name = ""
    @State private var feedURL = ""
    @State private var groupId: String?
    @State private var paused = false
    @State private var createdGroupId: String?

    package var body: some View {
        let palette = theme.palette
        NavigationStack {
            Form {
                if isSubscription {
                    if case .newSubscription = request {
                        TextField("订阅源地址（https://…）", text: $feedURL)
                            .autocorrectionDisabled()
                    }
                    TextField("显示名称", text: $name)
                    Picker("所属分组", selection: $groupId) { groupOptions }
                        .disabled(isManagedSubscription)
                    if isManagedSubscription {
                        Text("系统托管订阅固定在默认分组")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryTextColor)
                    }
                    if case .subscription = request { Toggle("暂停自动刷新", isOn: $paused) }
                } else {
                    Group {
                        TextField("分组名称", text: $name)
                        Picker("父分组", selection: $groupId) { groupOptions }
                    }
                    .disabled(createdGroupId != nil)
                }
                if let message = library.message { ErrorBanner(message: message, retry: { Task { await save() } }) }
                if library.isMutating { ProgressView("正在保存…") }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(palette.windowBackgroundColor)
            .themedToolbarBackground(palette.toolbarBackgroundColor)
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Button("保存") { Task { await save() } }
                            .disabled(!canSave || library.isMutating || !connection.requests.canRequest)
                    }
                }
            }
            .onAppear(perform: prepare)
        }
    }

    @ViewBuilder private var groupOptions: some View {
        Text(isSubscription ? "无分组" : "顶层分组").tag(String?.none)
        ForEach(availableGroups) { group in Text(group.name).tag(Optional(group.id)) }
    }

    private var availableGroups: [FeedGroup] {
        if isManagedSubscription { return library.groups.filter { $0.id == groupId } }
        let excluded: Set<String>
        if case .group(let group) = request { excluded = library.descendants(of: group.id) }
        else { excluded = [] }
        return library.groups.filter { !$0.managed && !excluded.contains($0.id) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var isSubscription: Bool {
        switch request { case .newSubscription, .subscription: return true; default: return false }
    }

    private var isManagedSubscription: Bool {
        guard case .subscription(let subscription) = request else { return false }
        return library.subscriptions.first(where: { $0.id == subscription.id })?.managed ?? subscription.managed
    }

    private var title: String {
        switch request {
        case .newSubscription: return "新增订阅"
        case .subscription: return "编辑订阅"
        case .newGroup: return "新建分组"
        case .group: return "编辑分组"
        }
    }

    private var canSave: Bool {
        if case .newSubscription = request { return !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func prepare() {
        library.clearMessage()
        switch request {
        case .newSubscription: break
        case .subscription(let subscription):
            name = subscription.displayTitle; groupId = subscription.groupId; paused = subscription.paused
        case .newGroup(let parent, _): groupId = parent
        case .group(let group): name = group.name; groupId = group.parentId
        }
    }

    private func save() async {
        guard !library.isMutating, connection.requests.canRequest else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let success: Bool
        switch request {
        case .newSubscription:
            if let created = await library.addSubscription(feedURL: feedURL, title: name, groupId: groupId) {
                jobs.trackInitialRefresh(id: created.initialRefreshJobId)
                success = true
            } else { success = false }
        case .subscription(let subscription):
            success = await library.updateSubscription(id: subscription.id, title: name, groupId: groupId, paused: paused)
        case .newGroup(_, let ids) where !ids.isEmpty:
            if createdGroupId == nil {
                guard let group = await library.createGroup(name: name, parentId: groupId) else { return }
                createdGroupId = group.id
            }
            // The group is already on the server if the move fails. Retry the move alone.
            guard let createdGroupId else { return }
            if ids.count == 1, let id = ids.first {
                success = await library.moveSubscription(id: id, toGroupId: createdGroupId)
            } else {
                success = await library.moveSubscriptions(ids: ids, toGroupId: createdGroupId)
            }
            if success { onMove() }
        case .newGroup:
            success = await library.addGroup(name: name, parentId: groupId)
        case .group(let group):
            success = await library.updateGroup(id: group.id, name: name, parentId: groupId)
        }
        if success { dismiss() }
    }
}
