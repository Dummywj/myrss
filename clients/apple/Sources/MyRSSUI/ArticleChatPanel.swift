import MyRSSKit
import SwiftUI
#if os(macOS)
import AppKit
#endif

struct ArticleChatPanel: View {
    @State var model: ArticleChatModel
    let close: () -> Void
    @State private var operation: Task<Void, Never>?
    @State private var confirmsClear = false
    #if os(macOS)
    @State private var draftEditorAnchor = NSView()
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                                    Text((try? AttributedString(markdown: model.displayedContent(for: message),
                                        options: .init(interpretedSyntax: .full))) ?? AttributedString(model.displayedContent(for: message)))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                                        .padding(12)
                                        .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            if model.reveal?.messageID == message.id { model.finishReveal() }
                                        }
                                        .accessibilityIdentifier("chatAnswer")
                                        .accessibilityAction(named: "显示完整回答") { model.finishReveal() }
                                } else { Text(message.content).textSelection(.enabled) }
                            }.frame(maxWidth: .infinity, alignment: .leading).id(message.id)
                        }
                        if let pending = model.pendingQuestion {
                            Text(pending).textSelection(.enabled)
                            VStack(alignment: .leading, spacing: 6) {
                                Text("AI").font(.caption).foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    if !reduceMotion { ProgressView().controlSize(.small) }
                                    Text("思考中…").foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                                Text("回答可能需要两分钟").font(.caption).foregroundStyle(.secondary)
                            }
                            Button("取消等待") { stop() }
                        } else if model.isBusy && model.phase != .sending {
                            ProgressView(model.phase == .clearing ? "正在清空…" : "正在加载对话…")
                        }
                        if let error = model.errorMessage {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("AI").font(.caption).foregroundStyle(.secondary)
                                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }.padding()
                }
                .onChange(of: model.messages.count) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: model.reveal?.visibleCount) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: model.pendingQuestion) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
                .onChange(of: model.errorMessage) { _, _ in proxy.scrollTo("bottom", anchor: .bottom) }
            }
            if let question = model.retryQuestion, !model.isBusy {
                if model.messages.last?.content != question {
                    Text(question).textSelection(.enabled).padding(.horizontal)
                }
                HStack {
                    Text("上次问题可重试").font(.caption).foregroundStyle(.secondary)
                    Button("重试问题") { run { await model.send(retry: true, reduceMotion: reduceMotion) } }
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
                    .background(DraftEditorAnchor(view: draftEditorAnchor)
                        .frame(width: 0, height: 0).accessibilityHidden(true))
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.shift) {
                            // A vertical TextField still commits on Shift+Return by default.
                            // Use its own window's field editor so insertion preserves the caret/selection.
                            guard let editor = draftEditorAnchor.window?.firstResponder as? NSTextView else { return .ignored }
                            editor.insertNewlineIgnoringFieldEditor(nil)
                            return .handled
                        }
                        if model.canSend { run { await model.send(reduceMotion: reduceMotion) } }
                        return .handled
                    }
                    #endif
                HStack {
                    Text("\(model.draft.count)/2000").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("发送", systemImage: "paperplane") { run { await model.send(reduceMotion: reduceMotion) } }
                        .disabled(!model.canSend)
                }
            }.padding()
        }
        .background(.background)
        .task { await model.load() }
        .task(id: model.reveal?.id) {
            guard model.reveal != nil else { return }
            if reduceMotion { model.finishReveal(); return }
            await model.animateReveal()
        }
        .onChange(of: reduceMotion) { _, enabled in if enabled { model.finishReveal() } }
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

#if os(macOS)
/// Finds the field editor's owning window without replacing the SwiftUI TextField or its delegate.
private struct DraftEditorAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
#endif
