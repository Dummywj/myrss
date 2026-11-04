#if os(macOS)
import AppKit
import Foundation
import MyRSSKit
import Observation
import SwiftUI

private enum UpdateCheckError: LocalizedError {
    case invalidBuildInfo
    case wrongRepository
    case wrongBranch
    case invalidGitOutput
    case gitFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidBuildInfo: "此构建没有有效的 Git 信息，请从 feat/apple-client 仓库重新构建。"
        case .wrongRepository: "构建时的源码目录已移动或不是原来的仓库。"
        case .wrongBranch: "源码仓库当前不在 feat/apple-client 分支。"
        case .invalidGitOutput: "无法解析 Git 版本信息。"
        case .gitFailed(let operation): "Git \(operation) 失败，请检查网络、仓库和认证。"
        }
    }
}

private struct UpdateCheckResult: Sendable {
    let status: GitVersionComparison.Status
    let commits: [String]
}

private enum GitUpdateChecker {
    static let branch = "feat/apple-client"

    static func check(repo: URL, installedSHA: String) throws -> UpdateCheckResult {
        let root = try git(["rev-parse", "--show-toplevel"], in: repo)
        guard URL(fileURLWithPath: root).standardizedFileURL == repo.standardizedFileURL else {
            throw UpdateCheckError.wrongRepository
        }
        guard try git(["branch", "--show-current"], in: repo) == branch else {
            throw UpdateCheckError.wrongBranch
        }
        _ = try git(["cat-file", "-e", "\(installedSHA)^{commit}"], in: repo)
        _ = try git(["fetch", "origin", branch], in: repo)
        let remote = "refs/remotes/origin/\(branch)"
        _ = try git(["rev-parse", "--verify", "\(remote)^{commit}"], in: repo)
        let counts = try git(["rev-list", "--left-right", "--count", "\(installedSHA)...\(remote)"], in: repo)
        guard let comparison = GitVersionComparison.parse(counts) else {
            throw UpdateCheckError.invalidGitOutput
        }
        switch comparison.status {
        case .available:
            let rawLog = try git(["log", "-n", "5", "--format=%h %s", "\(installedSHA)..\(remote)"], in: repo)
            return UpdateCheckResult(status: comparison.status, commits: GitCommitLog.parse(rawLog))
        case .current, .diverged:
            return UpdateCheckResult(status: comparison.status, commits: [])
        }
    }

    private static func git(_ arguments: [String], in repo: URL) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", repo.path] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(["GIT_TERMINAL_PROMPT": "0"]) { _, new in new }
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() }
        catch { throw UpdateCheckError.gitFailed(arguments.first ?? "操作") }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateCheckError.gitFailed(arguments.first ?? "操作")
        }
        return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor @Observable
private final class UpdateModel {
    var title = "正在检查更新…"
    var detail = ""
    var commits: [String] = []
    var isChecking = false
    var canUpdate = false
    var alertMessage: String?
    private var repo: URL?

    func check() async {
        guard !isChecking else { return }
        isChecking = true
        canUpdate = false
        commits = []
        title = "正在检查更新…"
        detail = "正在获取 origin/feat/apple-client。"
        defer { isChecking = false }

        guard let sha = Bundle.main.object(forInfoDictionaryKey: "MyRSSGitCommit") as? String,
              sha.count == 40, sha.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 || $0 >= 65 && $0 <= 70 || $0 >= 97 && $0 <= 102 }),
              let branch = Bundle.main.object(forInfoDictionaryKey: "MyRSSGitBranch") as? String,
              branch == GitUpdateChecker.branch,
              let path = Bundle.main.object(forInfoDictionaryKey: "MyRSSGitRepoPath") as? String,
              path.hasPrefix("/") else {
            show(UpdateCheckError.invalidBuildInfo)
            return
        }

        let repo = URL(fileURLWithPath: path)
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try GitUpdateChecker.check(repo: repo, installedSHA: sha)
            }.value
            self.repo = repo
            commits = result.commits
            switch result.status {
            case .current:
                title = "已是最新版本"
                detail = "当前构建：\(sha.prefix(7))"
            case .available(let count):
                title = "有新版本 (\(count) 个提交)"
                detail = "当前构建：\(sha.prefix(7)) · 更新日志："
                canUpdate = true
            case .diverged:
                title = "无法自动更新"
                detail = "当前构建与远端分支已分叉，请手动检查仓库。"
            }
        } catch {
            show(error)
        }
    }

    func install() {
        guard canUpdate, let repo else { return }
        guard Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/MyRSS.app" else {
            alertMessage = "请先从 /Applications/MyRSS.app 启动应用，再运行更新。"
            return
        }
        guard let script = Bundle.main.url(forResource: "update", withExtension: "sh") else {
            alertMessage = "应用缺少更新脚本，请重新构建安装。"
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nohup")
        process.arguments = ["/bin/bash", script.path, repo.path,
                             "/Applications/MyRSS.app", "\(ProcessInfo.processInfo.processIdentifier)"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            NSApp.terminate(nil)
        } catch {
            alertMessage = "无法启动更新程序：\(error.localizedDescription)"
        }
    }

    private func show(_ error: Error) {
        title = "检查更新失败"
        detail = error.localizedDescription
        canUpdate = false
    }
}

struct UpdateView: View {
    @State private var model = UpdateModel()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(model.title).font(.title2.bold())
            Text(model.detail).foregroundStyle(.secondary)
            if !model.commits.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        ForEach(model.commits, id: \.self) { Text($0).font(.system(.body, design: .monospaced)) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
            Text("更新日志：~/Library/Logs/MyRSS/update.log")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("重新检查") { Task { await model.check() } }.disabled(model.isChecking)
                Spacer()
                Button("更新并重启") { model.install() }.disabled(!model.canUpdate)
            }
        }
        .padding(24)
        .frame(minWidth: 520, minHeight: 260)
        .task { await model.check() }
        .alert("更新失败", isPresented: Binding(
            get: { model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil } }
        )) {
            Button("好", role: .cancel) { model.alertMessage = nil }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}
#endif
