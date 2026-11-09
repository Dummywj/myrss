import MyRSSKit
import SwiftUI

struct ArticleChatPanel: View {
    @State var model: ArticleChatModel
    let close: () -> Void
    @State private var operation: Task<Void, Never>?
    @State private var confirmsClear = false

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack {
                Text("问 AI").font(.headline)
                Spacer()
                Button("清空对话", role: .destructive) { confirmsClear = true }
                    .disabled(model.isBusy || !model.hasLoaded)
                Button(action: close) { Image(systemName: "xmark") }.accessibilityLabel("关闭对话")
            }.padding()
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if model.messages.isEmpty && model.hasLoaded && model.pendingQuestion == nil {
                            Text("针对当前文章提问，AI 将结合文章内容回答。")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(model.messages) { message in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(message.role == "user" ? "你" : "AI").font(.caption).foregroundStyle(.secondary)
                                if message.role == "assistant" {
                                    Text((try? AttributedString(markdown: message.content,
                                        options: .init(interpretedSyntax: .full))) ?? AttributedString(message.content))
                                        .textSelection(.enabled)
                                } else { Text(message.content).textSelection(.enabled) }
                            }.frame(maxWidth: .infinity, alignment: .leading).id(message.id)
                        }
                        if let pending = model.pendingQuestion {
                            Text(pending).textSelection(.enabled)
                            ProgressView("AI 正在回答，可能需要两分钟…")
                            Button("取消等待") { stop() }
                        } else if model.isBusy {
                            ProgressView(model.phase == .clearing ? "正在清空…" : "正在加载对话…")
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }.padding()
                }
                .onChange(of: model.messages.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: model.pendingQuestion) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
            if let error = model.errorMessage {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled).padding(.horizontal)
            }
            if let question = model.retryQuestion, !model.isBusy {
                if model.messages.last?.content != question {
                    Text(question).textSelection(.enabled).padding(.horizontal)
                }
                HStack {
                    Text("上次问题可重试").font(.caption).foregroundStyle(.secondary)
                    Button("重试问题") { run { await model.send(retry: true) } }
                }.padding(8)
            }
            if !model.hasLoaded && !model.isBusy {
                Button("重新加载对话") { run { await model.load() } }.padding(8)
            }
            Divider()
            VStack(alignment: .trailing, spacing: 8) {
                TextField("输入关于本文的问题", text: $model.draft, axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.roundedBorder)
                    #if os(macOS)
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) { return .ignored }
                        if model.canSend { run { await model.send() } }
                        return .handled
                    }
                    #endif
                HStack {
                    Text("\(model.draft.count)/2000").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("发送", systemImage: "paperplane") { run { await model.send() } }
                        .disabled(!model.canSend)
                }
            }.padding()
        }
        .background(.background)
        .task { await model.load() }
        .onDisappear { stop() }
        .confirmationDialog("清空当前文章的全部对话？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空对话", role: .destructive) { run { await model.clear() } }
            Button("取消", role: .cancel) {}
        } message: { Text("此操作无法撤销，下次提问会开始新的对话。") }
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        operation = Task { await action() }
    }
    private func stop() {
        operation?.cancel()
        model.cancel()
    }
}
