import MyRSSKit
import SwiftUI

package struct ArticleChatPanel<DraftKeys: ViewModifier>: View {
    @State private var model: ArticleChatModel
    private let close: () -> Void
    private let draftKeys: (Bool, @escaping () -> Void) -> DraftKeys

    package init(model: ArticleChatModel, close: @escaping () -> Void,
                 draftKeys: @escaping (Bool, @escaping () -> Void) -> DraftKeys) {
        _model = State(initialValue: model)
        self.close = close
        self.draftKeys = draftKeys
    }
    @State private var operation: Task<Void, Never>?
    @State private var confirmsClear = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.readerTheme) private var theme

    package var body: some View {
        @Bindable var model = model
        let palette = theme.palette
        VStack(spacing: 0) {
            HStack {
                Text("问 AI").font(.headline).foregroundStyle(palette.primaryTextColor)
                Spacer()
                Button("清空对话", role: .destructive) { confirmsClear = true }
                    .disabled(model.isBusy || !model.hasLoaded)
                Button(action: close) { Image(systemName: "xmark") }.accessibilityLabel("关闭对话")
            }.padding()
            ThemeDivider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        if model.messages.isEmpty && model.hasLoaded && model.pendingQuestion == nil {
                            Text("针对当前文章提问，AI 将结合文章内容回答。")
                                .foregroundStyle(palette.secondaryTextColor)
                        }
                        ForEach(model.messages) { message in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(message.role == "user" ? "你" : "AI")
                                    .font(.caption)
                                    .foregroundStyle(palette.secondaryTextColor)
                                if message.role == "assistant" {
                                    Text((try? AttributedString(markdown: model.displayedContent(for: message),
                                        options: .init(interpretedSyntax: .full))) ?? AttributedString(model.displayedContent(for: message)))
                                        .foregroundStyle(palette.primaryTextColor)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                                        .padding(12)
                                        .background(palette.cardBackgroundColor, in: RoundedRectangle(cornerRadius: 12))
                                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(palette.separatorColor.opacity(0.6)))
                                        .contentShape(Rectangle())
                                        .onTapGesture {
                                            if model.reveal?.messageID == message.id { model.finishReveal() }
                                        }
                                        .accessibilityIdentifier("chatAnswer")
                                        .accessibilityAction(named: "显示完整回答") { model.finishReveal() }
                                } else {
                                    Text(message.content)
                                        .foregroundStyle(palette.primaryTextColor)
                                        .textSelection(.enabled)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).id(message.id)
                        }
                        if let pending = model.pendingQuestion {
                            Text(pending)
                                .foregroundStyle(palette.primaryTextColor)
                                .textSelection(.enabled)
                            VStack(alignment: .leading, spacing: 6) {
                                Text("AI").font(.caption).foregroundStyle(palette.secondaryTextColor)
                                HStack(spacing: 8) {
                                    if !reduceMotion { ProgressView().controlSize(.small) }
                                    Text("思考中…").foregroundStyle(palette.secondaryTextColor)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.cardBackgroundColor, in: RoundedRectangle(cornerRadius: 12))
                                Text("回答可能需要两分钟").font(.caption).foregroundStyle(palette.secondaryTextColor)
                            }
                            Button("取消等待") { stop() }
                        } else if model.isBusy && model.phase != .sending {
                            ProgressView(model.phase == .clearing ? "正在清空…" : "正在加载对话…")
                        }
                        if let error = model.errorMessage {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("AI").font(.caption).foregroundStyle(palette.secondaryTextColor)
                                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(palette.cardBackgroundColor, in: RoundedRectangle(cornerRadius: 12))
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
                    Text(question).foregroundStyle(palette.primaryTextColor).textSelection(.enabled).padding(.horizontal)
                }
                HStack {
                    Text("上次问题可重试").font(.caption).foregroundStyle(palette.secondaryTextColor)
                    Button("重试问题") { run { await model.send(retry: true, reduceMotion: reduceMotion) } }
                }.padding(8)
            }
            if !model.hasLoaded && !model.isBusy {
                Button("重新加载对话") { run { await model.load() } }.padding(8)
            }
            ThemeDivider()
            VStack(alignment: .trailing, spacing: 8) {
                TextField("输入关于本文的问题", text: $model.draft, axis: .vertical)
                    .lineLimit(2...6).textFieldStyle(.roundedBorder)
                    .modifier(draftKeys(model.canSend) { run { await model.send(reduceMotion: reduceMotion) } })
                HStack {
                    Text("\(model.draft.count)/2000").font(.caption).foregroundStyle(palette.tertiaryTextColor)
                    Spacer()
                    Button("发送", systemImage: "paperplane") { run { await model.send(reduceMotion: reduceMotion) } }
                        .disabled(!model.canSend)
                }
            }.padding()
        }
        .foregroundStyle(palette.primaryTextColor)
        .background(palette.listBackgroundColor)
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

package extension ArticleChatPanel where DraftKeys == EmptyModifier {
    init(model: ArticleChatModel, close: @escaping () -> Void) {
        self.init(model: model, close: close, draftKeys: { _, _ in EmptyModifier() })
    }
}
