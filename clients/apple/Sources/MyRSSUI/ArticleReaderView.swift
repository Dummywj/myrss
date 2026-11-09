import Foundation
import MyRSSKit
import SwiftUI

struct ArticleReaderView: View {
    @State private var model: ArticleDetailModel
    let library: LibraryModel
    @State private var notes: AnnotationsModel
    @State private var selectionAnchor: AnnotationAnchor?
    @State private var draft: AnnotationDraft?
    @State private var zoomImage: ZoomImage?
    @State private var showNotes = false
    @State private var targetAnnotation: Annotation?
    @State private var showEditor = false
    @State private var savingMark = false
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme

    @ScaledMetric(relativeTo: .title2) private var titleSize = 24.0
    @State private var translationOverride: (id: String, show: Bool)?
    @State private var chatPresented = false
    @State private var chrome = ReaderChromeTracker()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(macOS)
    private static let barHeight = 40.0
    #endif

    private var showingTranslation: Bool {
        guard model.detail?.availableChineseHTML != nil else { return false }
        if let translationOverride, translationOverride.id == model.id { return translationOverride.show }
        return true
    }

    /// Chinese by default; only the reader's 查看原文 switches this article to the original. Titles do not wait for the detail.
    private var showingTranslatedTitle: Bool {
        if let translationOverride, translationOverride.id == model.id { return translationOverride.show }
        return true
    }

    private func title(_ article: Article) -> String {
        let title = ArticlePresentation.displayTitle(for: article, showTranslation: showingTranslatedTitle)
        return title.isEmpty ? "无标题" : title
    }

    init(id: String, articles: ArticlesModel, library: LibraryModel, targetAnnotation: Annotation? = nil) {
        _model = State(initialValue: ArticleDetailModel(id: id, articles: articles))
        self.library = library
        _notes = State(initialValue: AnnotationsModel(client: articles.client))
        _targetAnnotation = State(initialValue: targetAnnotation)
    }

    var body: some View {
        Group {
            #if os(macOS)
            HStack(spacing: 0) {
                reader.frame(maxWidth: .infinity)
                if chatPresented {
                    Divider()
                    chatPanel.frame(width: 360)
                }
            }
            #else
            reader.sheet(isPresented: $chatPresented) {
                chatPanel
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            }
            #endif
        }
        .toolbar {
            ToolbarItem {
                Button { chatPresented.toggle() } label: { Label("问 AI", systemImage: "bubble.left.and.text.bubble.right") }
                    #if os(macOS)
                    .keyboardShortcut("j", modifiers: .command)
                    #endif
            }
        }
    }

    private var chatPanel: some View {
        ArticleChatPanel(model: model.articles.chatModel(articleID: model.id), close: { chatPresented = false })
            .id(model.id)
    }

    @ViewBuilder private var reader: some View {
        let embed = model.article.flatMap { ArticleHTML.videoEmbed(for: $0.url) }
        VStack(spacing: 0) {
            if let detail = model.detail, let html = webHTML(detail, embed: embed) {
                // WebKit owns the HTML scroll area, preserving feed links, lists, tables and images.
                // The title block is native and follows the document's scroll offset; the compact bar hides while reading down.
                if model.message != nil || model.stateMessage != nil {
                    errors
                        .frame(maxWidth: Theme.readerWidth, alignment: .leading)
                        .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                // A representable's ideal/native size must never become the
                // viewport's minimum. Allocate the remaining height explicitly.
                ArticleWebView(id: model.id, html: html, lead: ArticleContent.lead(detail,
                    summary: ArticlePresentation.displaySummary(for: detail.article, showTranslation: showingTranslatedTitle)), embed: embed,
                               baseURL: ArticleHTML.browserURL(model.article?.url),
                               onScroll: { offset, maxOffset in updateChrome(offset: offset, maxOffset: maxOffset) },
                               annotations: notes.items.filter { $0.articleID == model.id }, annotationEnabled: showingTranslation,
                               targetAnnotation: targetAnnotation, onInteraction: interaction) { layout in
                    if let article = model.article { nativeHeader(article, layout: layout) }
                }
                #if os(macOS)
                .overlay(alignment: .top) { compactBar }
                #endif
                .frame(minHeight: 0)
            } else if let introduction = ArticleContent.introduction(for: model.article?.url),
               model.article.map(ArticlePresentation.isVideo) == true,
               model.detail.flatMap({ ArticlePresentation.readerHTML(detail: $0) }) == nil {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerContent
                        if model.message != nil || model.stateMessage != nil { errors }
                        Divider()
                        Text(introduction.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                        if let detail = model.detail {
                            let text = ArticleContent.introductionText(detail)
                            if !text.isEmpty {
                                Text(text).font(.system(size: 16)).lineSpacing(5).textSelection(.enabled)
                            }
                        } else if model.isLoading {
                            ProgressView("正在加载简介…")
                        }
                    }
                    .frame(maxWidth: Theme.readerWidth, alignment: .leading)
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        headerContent
                        if model.message != nil || model.stateMessage != nil { errors }
                        if let detail = model.detail {
                            if let text = detail.contentText, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                if let lead = ArticleContent.lead(detail,
                                    summary: ArticlePresentation.displaySummary(for: detail.article, showTranslation: showingTranslatedTitle)) {
                                    Text(lead).font(.callout).foregroundStyle(.secondary).lineSpacing(5).textSelection(.enabled)
                                    Divider()
                                }
                                Text(text).font(.body).lineSpacing(6).textSelection(.enabled)
                            } else {
                                let summary = ArticlePresentation.displaySummary(for: detail.article, showTranslation: showingTranslatedTitle)
                                if !summary.isEmpty {
                                    Text(summary).font(.body).lineSpacing(6).textSelection(.enabled)
                                }
                                ContentUnavailableView("此文章没有正文", systemImage: "doc.text",
                                    description: Text("可以通过“打开原文”阅读来源网站。"))
                            }
                        } else if model.isLoading {
                            ProgressView("正在加载正文…").frame(maxWidth: .infinity)
                        }
                    }
                    .frame(maxWidth: Theme.readerWidth, alignment: .leading)
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .center)
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if showingTranslation, let anchor = selectionAnchor {
                    HStack {
                        Button("下划线") { beginDraft(anchor, style: .underline) }
                        Button("高亮") { beginDraft(anchor, style: .highlight) }
                        Button("注释") { beginDraft(anchor, style: .highlight, addNote: true) }
                    }.buttonStyle(.bordered).padding(8).disabled(savingMark)
                }
                if model.article?.publishedAt != nil {
                    publicationDate
                        .padding(.horizontal, Theme.readerInset).padding(.vertical, 8)
                        .background(Theme.readerBackground(colorScheme))
                        .overlay(alignment: .top) { Divider().opacity(0.5) }
                }
            }
        }
        .background(Theme.readerBackground(colorScheme))
        .navigationTitle("阅读")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(iOS)
        .toolbar { if webMode { readerToolbar } }
        #endif
        .toolbar { ToolbarItem { Button { showNotes = true } label: { Label("注释", systemImage: "note.text") } } }
        .sheet(isPresented: $showNotes, onDismiss: {
            Task { await notes.load(articleID: model.id) }
        }) { NotesBrowser(articles: model.articles, library: library, articleID: model.id) }
        .sheet(isPresented: $showEditor) {
            if let value = draft { AnnotationEditor(model: notes, articleID: model.id, draft: $draft, value: value) }
        }
        #if os(iOS)
        .fullScreenCover(item: $zoomImage) { ImageZoomView(source: $0.source) }
        #else
        .sheet(item: $zoomImage) { ImageZoomView(source: $0.source) }
        #endif
        .onAppear {
            if let targetAnnotation {
                ReaderWebHost.shared.lastAnnotationJumpID = nil

            }
        }
        .onChange(of: showingTranslation) { _, _ in selectionAnchor = nil }
        .task(id: model.id) {
            await notes.load(articleID: model.id)
            while notes.nextCursor != nil, notes.message == nil { await notes.loadMore() }
            if let targetAnnotation, targetAnnotation.orphaned {
                draft = AnnotationDraft(existing: targetAnnotation, anchor: targetAnnotation.anchor, style: targetAnnotation.style, note: targetAnnotation.note ?? "")
                showEditor = true
            }
        }
        .onChange(of: model.id) { _, _ in chrome.reset() }
        .task(id: model.articles.detailRevision) {
            model.cancelLoading()
            await model.load()
        }
        .onDisappear { model.cancelLoading(); ReaderWebHost.shared.flushPosition() }
    }

    private func beginDraft(_ anchor: AnnotationAnchor, style: AnnotationStyle, addNote: Bool = false) {
        if draft != nil { showEditor = true; return }
        draft = AnnotationDraft(anchor: anchor, style: style)
        if addNote { showEditor = true; return }
        savingMark = true
        Task {
            defer { savingMark = false }
            if await notes.save(articleID: model.id, id: nil, style: style, note: nil, anchor: anchor) {
                draft = nil; selectionAnchor = nil
            } else { showEditor = true }
        }
    }

    private func interaction(_ value: [String: Any]) {
        switch value["kind"] as? String {
        case "image":
            guard let source = value["source"] as? String, let c = URLComponents(string: source), c.scheme == "myrss-image",
                  let original = c.queryItems?.first(where: { $0.name == "url" })?.value else { return }
            zoomImage = ZoomImage(source: ImageVariants.original(original))
        case "selection":
            guard showingTranslation else { selectionAnchor = nil; return }
            selectionAnchor = (value["anchor"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
                .flatMap { try? JSONCoding.decoder().decode(AnnotationAnchor.self, from: $0) }
        case "annotation":
            guard showingTranslation, let item = notes.items.first(where: { $0.id == value["id"] as? String }) else { return }
            if draft == nil { draft = AnnotationDraft(existing: item, anchor: item.anchor, style: item.style, note: item.note ?? "") }
            showEditor = true
        default: break
        }
    }

    private var webMode: Bool {
        guard let detail = model.detail else { return false }
        return webHTML(detail, embed: model.article.flatMap { ArticleHTML.videoEmbed(for: $0.url) }) != nil
    }

    private func updateChrome(offset: Double, maxOffset: Double?) {
        var next = chrome
        next.update(offset: offset, maxOffset: maxOffset, headerHeight: ReaderWebHost.shared.headHeight)
        guard next != chrome else { return }
        // Only the two flags are observable; skip redundant re-renders of the reader on every scroll tick.
        let flagsChanged = next.isVisible != chrome.isVisible || next.showsTitle != chrome.showsTitle
        if flagsChanged, !reduceMotion {
            withAnimation(.easeInOut(duration: 0.2)) { chrome = next }
        } else {
            chrome = next
        }
    }

    private func nativeHeader(_ article: Article, layout: ReaderLayout) -> some View {
        ReaderHeaderView(
            model: .init(title: title(article), meta: metaLine(article), badge: ArticlePresentation.typeBadge(for: article),
                         isRead: article.isRead, isStarred: article.isStarred,
                         canOpen: ArticleHTML.browserURL(article.url) != nil,
                         translationLabel: model.detail?.availableChineseHTML != nil ? (showingTranslation ? "查看原文" : "查看译文") : nil),
            layout: layout, titleSize: titleSize,
            onRead: { Task { await model.articles.setRead(id: article.id, isRead: !article.isRead) } },
            onStar: { Task { await model.articles.setStarred(id: article.id, isStarred: !article.isStarred) } },
            onOpen: { if let url = ArticleHTML.browserURL(article.url) { openURL(url) } },
            onTranslate: { translationOverride = (model.id, !showingTranslation) })
    }

    private func translationButton() -> some View {
        Button(showingTranslation ? "查看原文" : "查看译文") { translationOverride = (model.id, !showingTranslation) }
            .accessibilityHint("切换当前文章的正文语言")
    }

    #if os(macOS)
    private var compactBar: some View {
        let shown = chrome.isVisible && chrome.showsTitle
        return HStack(spacing: 14) {
            Text(model.article.map(title) ?? "")
                .font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                .opacity(chrome.showsTitle ? 1 : 0)
            Spacer(minLength: 8)
            // The full row lives under the meta line; the bar repeats it icon-only once that has scrolled away.
            if let article = model.article, chrome.showsTitle {
                actions(article).labelStyle(.iconOnly)
                if model.detail?.availableChineseHTML != nil { translationButton().font(.caption) }
            }
        }
        .buttonStyle(.borderless).controlSize(.small)
        .padding(.horizontal, Theme.readerInset)
        .frame(height: Self.barHeight)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider().opacity(chrome.showsTitle ? 0.6 : 0) }
        .offset(y: shown ? 0 : -Self.barHeight)
        .opacity(shown ? 1 : 0)
        .allowsHitTesting(shown)
    }
    #else
    @ToolbarContentBuilder private var readerToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Text(model.article.map(title) ?? "")
                .font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                .opacity(chrome.showsTitle ? 1 : 0)
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if let article = model.article, chrome.showsTitle {
                actions(article).labelStyle(.iconOnly)
                if model.detail?.availableChineseHTML != nil {
                    Button { translationOverride = (model.id, !showingTranslation) } label: {
                        Label(showingTranslation ? "查看原文" : "查看译文", systemImage: "translate")
                    }
                }
            }
        }
    }
    #endif

    private func webHTML(_ detail: ArticleDetail, embed: VideoEmbed?) -> String? {
        if let html = ArticlePresentation.readerHTML(detail: detail, showTranslation: showingTranslation) { return html }
        guard embed != nil else { return nil }
        // Videos without a collected body still show the player, with the description below it.
        let text = ArticleContent.introductionText(detail)
        return text.isEmpty ? "" : "<p>\(ArticleHTML.escape(text))</p>"
    }

    @ViewBuilder private var headerContent: some View {
        if let article = model.article {
            VStack(alignment: .leading, spacing: 12) {
                Text(title(article))
                    .font(.system(size: titleSize, weight: .bold)).lineSpacing(4).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(metaLine(article)).lineLimit(2)
                    if let badge = ArticlePresentation.typeBadge(for: article) { TypeBadge(text: badge) }
                }
                .font(.subheadline).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { actions(article) }
                    VStack(alignment: .leading, spacing: 12) { actions(article) }
                }
                .buttonStyle(.borderless).controlSize(.small)
                .font(.caption).foregroundStyle(.secondary)
                if model.detail?.availableChineseHTML != nil {
                    Button(showingTranslation ? "查看原文" : "查看译文") {
                        translationOverride = (model.id, !showingTranslation)
                    }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
                    .accessibilityHint("切换当前文章的正文语言")
                }
            }
        }
    }

    private func metaLine(_ article: Article) -> String {
        let source = library.subscriptions.first { $0.id == article.subscriptionId }?.displayTitle
            ?? ArticleHTML.browserURL(article.url)?.host ?? ""
        let author = article.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return [author, source].filter { !$0.isEmpty }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .joined(separator: " · ")
    }

    @ViewBuilder private var publicationDate: some View {
        if let article = model.article, article.publishedAt != nil {
            ArticleDate(article: article)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var errors: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = model.message {
                ErrorBanner(message: message, retry: { Task { await model.load() } })
            }
            if let message = model.stateMessage {
                ErrorBanner(message: message, retry: { Task { await model.articles.retryState(id: model.id) } })
            }
        }
    }

    @ViewBuilder private func actions(_ article: Article) -> some View {
        Button {
            Task { await model.articles.setRead(id: article.id, isRead: !article.isRead) }
        } label: { Label(article.isRead ? "标记未读" : "标记已读", systemImage: article.isRead ? "envelope" : "envelope.open") }
        Button {
            Task { await model.articles.setStarred(id: article.id, isStarred: !article.isStarred) }
        } label: { Label(article.isStarred ? "取消收藏" : "收藏", systemImage: article.isStarred ? "star.fill" : "star") }
        Button {
            if let url = ArticleHTML.browserURL(article.url) { openURL(url) }
        } label: { Label("打开原文", systemImage: "arrow.up.right.square") }
        .disabled(ArticleHTML.browserURL(article.url) == nil)
    }
}
