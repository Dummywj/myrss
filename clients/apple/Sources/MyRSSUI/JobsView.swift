import MyRSSKit
import SwiftUI

struct JobsView: View {
    @Environment(\.dismiss) private var dismiss
    let jobs: JobsModel
    let library: LibraryModel
    @State private var continueInBackground = false

    var body: some View {
        NavigationStack {
            List {
                if jobs.trackedJobs.isEmpty {
                    ContentUnavailableView("暂无任务", systemImage: "list.bullet.rectangle",
                                           description: Text("导入 OPML 或刷新订阅后，可在这里查看进度。"))
                }
                ForEach(jobs.trackedJobs) { state in
                    Section {
                        JobProgressCard(state: state, jobs: jobs, library: library)
                    }
                }
            }
            .navigationTitle("任务进度")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(jobs.activeCount > 0 ? "后台继续" : "完成") {
                        continueInBackground = true
                        dismiss()
                    }
                }
            }
        }
        .task { await jobs.loadPendingResults() }
        .onDisappear { if !continueInBackground { jobs.stopAll() } }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 640, maxWidth: .infinity,
               minHeight: 420, idealHeight: 520, maxHeight: .infinity)
        .background(ResizableWindow(minimum: CGSize(width: 520, height: 420)))
        #endif
    }
}

private struct JobProgressCard: View {
    @Environment(ConnectionModel.self) private var connection
    let state: JobTrackingState
    let jobs: JobsModel
    let library: LibraryModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(state.reference.type == .opmlImport ? "OPML 导入" : "订阅刷新").font(.headline)
                Spacer()
                Text((state.job?.status ?? state.reference.status).displayName).foregroundStyle(.secondary)
            }
            if let job = state.job {
                let progress = job.progress
                ProgressView(value: Double(progress.completed), total: Double(max(progress.total, 1)))
                    .accessibilityLabel("任务进度")
                    .accessibilityValue("\(progress.completed) / \(progress.total)")
                Text("已完成 \(progress.completed) / \(progress.total) · 成功 \(progress.succeeded) · 失败 \(progress.failed)")
                    .font(.callout)
                if job.type == .opmlImport {
                    Text("新增 \(job.result["created"]?.intValue ?? 0) · 已有 \(job.result["existing"]?.intValue ?? 0) · 重复 \(job.result["duplicates"]?.intValue ?? 0) · 无效 \(job.result["invalid"]?.intValue ?? 0)")
                        .font(.callout)
                    if job.result["refresh_job_id"]?.stringValue != nil {
                        Text("首次刷新将作为独立任务跟踪。").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let error = job.error {
                    ErrorBanner(message: error.message, retry: { Task { await jobs.restartJob(id: state.id) } })
                }
            } else if state.isPolling {
                ProgressView("正在等待任务进度…")
            }
            if let message = state.message {
                ErrorBanner(message: message, retry: { jobs.track(state.reference) })
            }
            if state.isLoadingItems { ProgressView("正在加载逐项结果…") }
            if let message = state.itemsMessage {
                ErrorBanner(message: message, retry: { Task { await jobs.loadItems(id: state.id) } })
            }
            if !state.failedItems.isEmpty {
                Text("失败子项").font(.headline)
                ForEach(state.failedItems) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(itemTitle(item)).font(.callout)
                        Text(item.error?.message ?? "该子项处理失败。")
                            .font(.callout).foregroundStyle(.orange)
                        if let error = item.error { Text(error.code).font(.caption).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if state.isTerminal, state.job?.status == .failed || state.job?.status == .partialFailed || !state.failedItems.isEmpty {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Button(jobs.restartLabel(id: state.id)) { Task { await jobs.restartJob(id: state.id) } }
                        .disabled(jobs.isSubmitting || !connection.requests.canRequest)
                }
            }
            if !state.isTerminal {
                HStack {
                    if state.isPolling {
                        Button("停止跟踪") { jobs.stopTracking(id: state.id) }
                    } else {
                        Text("跟踪已停止").font(.caption).foregroundStyle(.secondary)
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Button("继续跟踪") { jobs.track(state.reference) }
                                .disabled(!connection.requests.canRequest)
                        }
                    }
                }
                Text("停止跟踪仅停止本机查询，服务端任务仍会继续。").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8)
    }

    private func itemTitle(_ item: JobItem) -> String {
        if let id = item.subscriptionId, let subscription = library.subscriptions.first(where: { $0.id == id }) {
            return subscription.displayTitle
        }
        if let index = item.sourceIndex { return "导入第 \(index + 1) 项" }
        return "订阅子项 \(item.subscriptionId ?? item.id)"
    }
}

private extension JobStatus {
    var displayName: String {
        switch self {
        case .queued: return "排队中"
        case .running: return "处理中"
        case .succeeded: return "已完成"
        case .partialFailed: return "部分失败"
        case .failed: return "失败"
        default: return "处理中 / 未知状态"
        }
    }
}
