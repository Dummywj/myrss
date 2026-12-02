import Foundation
import MyRSSKit
import SwiftUI
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#endif

struct ArticleReaderView: View {
    let id: String
    @State private var model: ArticleDetailModel
    let library: LibraryModel
    @State private var preferences: ClientPreferences
    let closeImmersive: (() -> Void)?
    @State private var typographyPresented = false
    @State private var pageChromeVisible = true
    #if os(iOS)
    @State private var zoomImage: ZoomImage?
    #elseif os(macOS)
    @Environment(ConnectionModel.self) private var connection
    @ScaledMetric(relativeTo: .body) private var shareFontSize = 17.0
    @State private var shareTask: Task<Void, Never>?
    @State private var shareFeedback: String?
    @State private var shareAnchor = NSView()
    @State private var sharePicker: NSSharingServicePicker?
    #endif
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    @ScaledMetric(relativeTo: .title2) private var titleSize = 24.0
    @State private var translationOverride: (id: String, show: Bool)?
    @State private var chatPresented = false
    #if os(iOS)
    @State private var imageFeedback: ImageFeedbackToast.Message?
    #endif
    @State private var chrome = ReaderChromeTracker()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(macOS)
    static let barHeight: CGFloat = 40
    static let compactFindTopPadding = barHeight + 10
    #else
    @State private var findBarFrame: CGRect?
    #endif
    @State private var hasWebBody = false
    @State private var findSession = UUID()
    @State private var findPresented = false
    @State private var findQuery = ""
    @State private var findFocusRequest = 0
    @State private var webFindResult: ReaderFindResult?
    @State private var plainFindIndex = 1

    private var hasDistinctTranslation: Bool {
        model.detail.map(ArticlePresentation.hasDistinctTranslation(detail:)) ?? false
    }

    private var showingTranslation: Bool {
        guard hasDistinctTranslation else { return false }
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

    init(id: String, articles: ArticlesModel, library: LibraryModel,
         preferences: ClientPreferences = ClientPreferences(), closeImmersive: (() -> Void)? = nil) {
        self.id = id
        _model = State(initialValue: ArticleDetailModel(id: id, articles: articles))
        _preferences = State(initialValue: preferences)
        self.library = library
        self.closeImmersive = closeImmersive
    }

    private var paged: Bool { preferences.readingMode == .paged }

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
        #if os(iOS)
        .overlay(alignment: .top) { ImageFeedbackToast(message: $imageFeedback) }
        #elseif os(macOS)
        .overlay(alignment: .topTrailing) {
            MacShareAnchor(view: shareAnchor).frame(width: 1, height: 1).allowsHitTesting(false)
        }
        .task(id: shareFeedback) {
            guard shareFeedback != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { shareFeedback = nil }
        }
        #endif
        #if os(macOS)
        .focusedSceneValue(\.readerFindActions, canFind ? ReaderFindActions(
            open: openFind,
            next: canMoveFind ? { moveFind(1) } : nil,
            previous: canMoveFind ? { moveFind(-1) } : nil
        ) : nil)
        #endif
        .toolbar {
            #if os(iOS)
            if let closeImmersive {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: closeImmersive) { Label("返回", systemImage: "chevron.backward") }
                        .accessibilityIdentifier("readerImmersiveBack")
                }
            }
            #endif
            if !paged || pageChromeVisible {
                ToolbarItem { typographyButton }
                ToolbarItem {
                    Button {
                        if findPresented { closeFind() } else { openFind() }
                    } label: {
                        Label("查找", systemImage: "magnifyingglass")
                    }
                    .disabled(!canFind)
                }
                ToolbarItem {
                    Button { chatPresented.toggle() } label: { Label("问 AI", systemImage: "bubble.left.and.text.bubble.right") }
                }
                if paged, let article = model.article {
                    ToolbarItem {
                        Menu {
                            actions(article)
                            if hasDistinctTranslation { translationButton() }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("更多")
                    }
                }
            }
            #if os(macOS)
            ToolbarItem { shareMenu }
            #endif
        }
    }

    private var typographyButton: some View {
        Button { typographyPresented.toggle() } label: {
            Text("Aa")
        }
        .accessibilityIdentifier("readerTypography")
        .accessibilityLabel("阅读设置")
        .popover(isPresented: $typographyPresented, arrowEdge: .top) {
            @Bindable var preferences = preferences
            Picker("阅读模式", selection: $preferences.readingMode) {
                Text("滚动").tag(ReaderReadingMode.scroll)
                Text("翻页").tag(ReaderReadingMode.paged)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .padding()
            .frame(minWidth: 190)
            #if os(iOS)
            .presentationCompactAdaptation(.popover)
            #endif
        }
    }

    private func showImageFeedback(_ message: String) {
        #if os(iOS)
        imageFeedback = .init(text: message)
        #endif
    }

    private var chatPanel: some View {
        ArticleChatPanel(model: model.articles.chatModel(articleID: model.id), close: { chatPresented = false })
            .id(model.id)
    }

    private var reader: some View {
        let detail = model.detail
        let embed = model.article.flatMap { ArticleHTML.videoEmbed(for: $0.url) }
        let html = detail.flatMap { webHTML($0, embed: embed) }
        let showsWebBody = html != nil
        let lead = detail.flatMap {
            ArticleContent.lead($0, summary: ArticlePresentation.displaySummary(for: $0.article,
                                                                                showTranslation: showingTranslatedTitle))
        }
        let waitingForBody = detail == nil && model.message == nil
        let mountsWebBody = showsWebBody || (hasWebBody && waitingForBody)
        return VStack(spacing: 0) {
            if showsWebBody && (model.message != nil || model.stateMessage != nil) {
                errors
                    .frame(maxWidth: Theme.readerWidth, alignment: .leading)
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            ZStack {
                if mountsWebBody {
                    ArticleWebView(id: model.id, html: html ?? "", lead: lead, embed: embed,
                                   baseURL: ArticleHTML.browserURL(model.article?.url), active: showsWebBody,
                                   readingMode: preferences.readingMode,
                                   columnsPerSpread: ReaderPagination.columnsPerSpread(immersive: closeImmersive != nil,
                                                                                       mode: preferences.readingMode),
                                   pagedTitle: paged ? model.article.map(title) ?? "" : "",
                                   pagedMeta: paged ? model.article.map(pagedMetadata) ?? "" : "",
                                   onCenterTap: {
                                       #if os(iOS)
                                       pageChromeVisible.toggle()
                                       #endif
                                   },
                                   findSession: findPresented ? findSession : nil,
                                   findQuery: findQuery, onFindResult: { webFindResult = $0 },
                                   onScroll: { offset, maxOffset in updateChrome(offset: offset, maxOffset: maxOffset) },
                                   onImage: openImage, onImageFeedback: showImageFeedback) { layout in
                        if showsWebBody, let article = model.article { nativeHeader(article, layout: layout) }
                    }
                    #if os(macOS)
                    .overlay(alignment: .top) { if !paged { compactBar } }
                    #else
                    .environment(\.readerFindBarFrame, findPresented ? findBarFrame : nil)
                    #endif
                    // The native view's ideal size must not become the viewport's minimum.
                    .frame(minHeight: 0)
                    .onDisappear { ReaderWebHost.shared.flushPosition() }
                    .opacity(showsWebBody ? 1 : 0)
                    .allowsHitTesting(showsWebBody)
                    .accessibilityHidden(!showsWebBody)
                }
                if !showsWebBody { nonWebReader }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if paged && findPresented {
                    findBar
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .overlay(alignment: .topTrailing) {
                #if os(macOS)
                VStack(alignment: .trailing, spacing: 8) {
                    if !paged && findPresented { findBar }
                    shareStatus
                }
                .padding(.trailing, 16)
                .padding(.top, showsWebBody && compactBarVisible ? Self.compactFindTopPadding : ReaderFindBar.topPadding)
                #else
                if !paged && findPresented {
                    findBar
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { findBarFrame = $0 }
                        .padding(.horizontal, 12)
                        .padding(.top, ReaderFindBar.topPadding)
                }
                #endif
            }
        }
        .onChange(of: paged) {
            typographyPresented = false
            pageChromeVisible = true
            chrome.reset()
        }
        .onChange(of: findQuery) {
            webFindResult = nil
            plainFindIndex = 1
        }
        .onChange(of: showingTranslation) {
            webFindResult = nil
            plainFindIndex = 1
        }
        .onChange(of: showsWebBody, initial: true) { _, showsWebBody in
            // While a cold detail is loading, leave the same representable in its
            // slot under the loading UI. The outgoing DOM still owns its offset.
            if showsWebBody || !waitingForBody { hasWebBody = showsWebBody }
            if !showsWebBody {
                ReaderWebHost.shared.clearFind(session: findSession)
                webFindResult = nil
            }
        }
        .onChange(of: waitingForBody) { _, waiting in
            if !waiting && !showsWebBody { hasWebBody = false }
        }
        #if os(macOS)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !paged && model.article?.publishedAt != nil {
                publicationDate
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 8)
                    .background(Theme.readerBackground(colorScheme))
                    .overlay(alignment: .top) { Divider().opacity(0.5) }
            }
        }
        #endif
        .background(Theme.readerBackground(colorScheme))
        .navigationTitle("阅读")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(iOS)
        .toolbar { if webMode && !paged { readerToolbar } }
        #endif
        #if os(iOS)
        .fullScreenCover(item: $zoomImage) { ImageZoomView(source: $0.source) }
        #endif
        .onChange(of: scenePhase) { _, phase in
            ReaderWebHost.shared.sceneChanged(active: phase == .active, background: phase == .background)
        }
        .onChange(of: id) { _, id in
            closeFind()
            model.cancelLoading()
            chrome.reset()
            pageChromeVisible = true
            #if os(iOS)
            zoomImage = nil
            #elseif os(macOS)
            shareTask?.cancel()
            shareFeedback = nil
            #endif
            translationOverride = nil
            model = ArticleDetailModel(id: id, articles: model.articles)
        }
        .task(id: LoadKey(id: model.id, revision: model.articles.detailRevision)) { [model] in
            guard !Task.isCancelled else { return }
            model.cancelLoading()
            await model.load()
        }
        .onDisappear {
            closeFind()
            model.cancelLoading()
            #if os(macOS)
            shareTask?.cancel()
            #endif
        }
    }

    private var canFind: Bool { model.id == id && model.detail != nil }

    private var findBar: some View {
        ReaderFindBar(query: $findQuery, result: findResult, focusRequest: findFocusRequest,
                      move: moveFind, close: closeFind)
    }

    private var canMoveFind: Bool { findPresented && (findResult?.total ?? 0) > 0 }

    private var findResult: ReaderFindResult? {
        guard !findQuery.isEmpty else { return nil }
        if webMode { return webFindResult }
        let total = plainFind.total
        return total > 0 ? ReaderFindResult(current: min(plainFindIndex, total), total: total) : .empty
    }

    private var plainFind: ReaderPlainFind {
        ReaderPlainFind(sections: [plainLead, plainBody], query: findQuery)
    }

    private var introduction: ArticleContent.Introduction? {
        guard model.article.map(ArticlePresentation.isVideo) == true,
              model.detail.flatMap({ ArticlePresentation.readerHTML(detail: $0) }) == nil else { return nil }
        return ArticleContent.introduction(for: model.article?.url)
    }

    private var hasPlainText: Bool {
        guard let text = model.detail?.contentText else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var plainLead: String {
        guard introduction == nil, hasPlainText, let detail = model.detail else { return "" }
        return ArticleContent.lead(detail, summary: ArticlePresentation.displaySummary(for: detail.article,
                                   showTranslation: showingTranslatedTitle)) ?? ""
    }

    private var plainBody: String {
        guard let detail = model.detail else { return "" }
        if introduction != nil { return ArticleContent.introductionText(detail) }
        if hasPlainText, let text = detail.contentText { return text }
        return ArticlePresentation.displaySummary(for: detail.article, showTranslation: showingTranslatedTitle)
    }

    private func openFind() {
        guard canFind else { return }
        findPresented = true
        findFocusRequest += 1
    }

    private func closeFind() {
        ReaderWebHost.shared.clearFind(session: findSession)
        findPresented = false
        #if os(iOS)
        findBarFrame = nil
        #endif
        findQuery = ""
        webFindResult = nil
        plainFindIndex = 1
    }

    private func moveFind(_ direction: Int) {
        guard canMoveFind else { return }
        if webMode {
            ReaderWebHost.shared.moveFind(.init(session: findSession, articleID: model.id, query: findQuery), by: direction)
        } else if var result = findResult {
            result.move(by: direction)
            plainFindIndex = result.current
        }
    }

    private var nonWebReader: some View {
        let find = plainFind
        let active = min(plainFindIndex, find.total)
        return ScrollView {
            VStack(alignment: .leading, spacing: introduction == nil ? 24 : 16) {
                headerContent
                if model.message != nil || model.stateMessage != nil { errors }
                if let introduction {
                    Divider()
                    Text(introduction.title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    if !plainBody.isEmpty {
                        find.highlight(plainBody, section: 1, active: active)
                            .font(.system(size: 16)).lineSpacing(5).textSelection(.enabled)
                    } else if model.detail == nil, model.isLoading {
                        ProgressView("正在加载简介…")
                    }
                } else if model.detail != nil {
                    if !plainLead.isEmpty {
                        find.highlight(plainLead, section: 0, active: active)
                            .font(.callout).foregroundStyle(.secondary).lineSpacing(5).textSelection(.enabled)
                        Divider()
                    }
                    if !plainBody.isEmpty {
                        find.highlight(plainBody, section: 1, active: active)
                            .font(.body).lineSpacing(6).textSelection(.enabled)
                    }
                    if !hasPlainText {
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

    private struct LoadKey: Equatable {
        let id: String
        let revision: UUID
    }

    private func openImage(_ source: String) {
        guard let resolved = ReaderImageActions.resolveSource(source) else { return }
        let imageSource = resolved.fallbackVariantSource ?? resolved.canonicalSource
        #if os(macOS)
        MacImageViewer.shared.open(source: imageSource, client: connection.client)
        #elseif os(iOS)
        zoomImage = ZoomImage(source: imageSource)
        #endif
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

    private func headerModel(_ article: Article) -> ReaderHeaderView.Model {
        .init(title: title(article), meta: metaLine(article), badge: ArticlePresentation.typeBadge(for: article),
              isRead: article.isRead, isStarred: article.isStarred,
              canOpen: ArticlePresentation.sourceURL(for: article) != nil,
              translationLabel: hasDistinctTranslation ? (showingTranslation ? "查看原文" : "查看译文") : nil)
    }

    private func nativeHeader(_ article: Article, layout: ReaderLayout) -> some View {
        ReaderHeaderView(
            model: headerModel(article),
            layout: layout, titleSize: titleSize,
            onRead: { Task { await model.articles.setRead(id: article.id, isRead: !article.isRead) } },
            onStar: { Task { await model.articles.setStarred(id: article.id, isStarred: !article.isStarred) } },
            onOpen: { if let sourceURL = ArticlePresentation.sourceURL(for: article) { openURL(sourceURL) } },
            onTranslate: { translationOverride = (model.id, !showingTranslation) })
    }

    private func translationButton() -> some View {
        Button(showingTranslation ? "查看原文" : "查看译文") { translationOverride = (model.id, !showingTranslation) }
            .accessibilityHint("切换当前文章的正文语言")
    }

    #if os(macOS)
    private enum ShareAction { case copy, save, share }

    private var shareMenu: some View {
        let hasContent = model.detail.map {
            MacArticleShareDocument.hasContent($0, showingTranslation: showingTranslation,
                                               showingTranslatedTitle: showingTranslatedTitle)
        } ?? false
        return Menu {
            Button { exportArticle(.copy) } label: { Label("拷贝长图", systemImage: "doc.on.doc") }
            Button { exportArticle(.save) } label: { Label("存储长图…", systemImage: "square.and.arrow.down") }
            Button { exportArticle(.share) } label: { Label("系统分享…", systemImage: "square.and.arrow.up") }
        } label: {
            Label("分享图片", systemImage: "square.and.arrow.up")
        }
        .disabled(shareTask != nil || !hasContent)
    }

    @ViewBuilder private var shareStatus: some View {
        if shareTask != nil || shareFeedback != nil {
            HStack(spacing: 8) {
                if shareTask != nil {
                    ProgressView().controlSize(.small)
                    Text("正在生成长图…")
                } else if let shareFeedback {
                    Text(shareFeedback)
                }
            }
            .font(.caption)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.regularMaterial, in: Capsule())
            .allowsHitTesting(false)
        }
    }

    private func exportArticle(_ action: ShareAction) {
        guard shareTask == nil, let detail = model.detail, let article = model.article,
              let document = MacArticleShareDocument(detail: detail, showingTranslation: showingTranslation,
                  showingTranslatedTitle: showingTranslatedTitle, header: headerModel(article),
                  fontSize: shareFontSize, titleSize: titleSize, dark: colorScheme == .dark, locale: locale)
        else { return }
        shareFeedback = nil
        let client = connection.client
        shareTask = Task {
            defer { shareTask = nil }
            do {
                let png = try await MacArticleShareImage.render(document, client: client).png
                try Task.checkCancellation()
                let filename = MacArticleShareImage.filename(for: document.title)
                switch action {
                case .copy:
                    try MacArticleShareImage.copy(png, to: .general)
                    shareFeedback = "已拷贝长图"
                case .save:
                    try await saveArticleImage(png, filename: filename)
                case .share:
                    guard shareAnchor.window != nil else { throw MacArticleShareImage.Failure.shareAnchor }
                    let file = try MacArticleShareImage.temporaryFile(png, filename: filename)
                    let picker = NSSharingServicePicker(items: [file])
                    sharePicker = picker
                    picker.show(relativeTo: shareAnchor.bounds, of: shareAnchor, preferredEdge: .minY)
                }
            } catch {
                if !Task.isCancelled { shareFeedback = "生成长图失败" }
            }
        }
    }

    private func saveArticleImage(_ png: Data, filename: String) async throws {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = filename
        let response: NSApplication.ModalResponse
        if let window = shareAnchor.window {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        try Task.checkCancellation()
        if response == .OK, let url = panel.url { try png.write(to: url, options: .atomic) }
    }

    private var compactBarVisible: Bool { chrome.isVisible && chrome.showsTitle }

    private var compactBar: some View {
        let shown = compactBarVisible
        return HStack(spacing: 14) {
            Text(model.article.map(title) ?? "")
                .font(.subheadline.weight(.semibold)).lineLimit(1).truncationMode(.tail)
                .opacity(chrome.showsTitle ? 1 : 0)
            Spacer(minLength: 8)
            // The full row lives under the meta line; the bar repeats it icon-only once that has scrolled away.
            if let article = model.article, chrome.showsTitle {
                actions(article).labelStyle(.iconOnly)
                if hasDistinctTranslation { translationButton().font(.caption) }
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
                if hasDistinctTranslation {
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
        if paged && embed == nil && !plainBody.isEmpty {
            return plainBody.components(separatedBy: "\n\n").map { "<p>\(ArticleHTML.escape($0))</p>" }.joined()
        }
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
                        #if os(macOS)
                        .textSelection(.enabled)
                        #endif
                    if let badge = ArticlePresentation.typeBadge(for: article) { TypeBadge(text: badge) }
                }
                .font(.subheadline).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { actions(article) }
                    VStack(alignment: .leading, spacing: 12) { actions(article) }
                }
                .buttonStyle(.borderless).controlSize(.small)
                .font(.caption).foregroundStyle(.secondary)
                if hasDistinctTranslation {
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
        let attribution = [author, source].filter { !$0.isEmpty }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        #if os(iOS)
        if let publishedAt = article.publishedAt {
            return (attribution + [publishedAt.formatted(ArticleDate.fullFormat.locale(locale))]).joined(separator: " · ")
        }
        #endif
        return attribution.joined(separator: " · ")
    }

    private func pagedMetadata(_ article: Article) -> String {
        #if os(macOS)
        let date = article.publishedAt?.formatted(ArticleDate.fullFormat.locale(locale))
        return [metaLine(article), date].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        #else
        return metaLine(article)
        #endif
    }

    #if os(macOS)
    @ViewBuilder private var publicationDate: some View {
        if let article = model.article, article.publishedAt != nil {
            ArticleDate(article: article)
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
    #endif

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
        let sourceURL = ArticlePresentation.sourceURL(for: article)
        Button {
            Task { await model.articles.setRead(id: article.id, isRead: !article.isRead) }
        } label: { Label(article.isRead ? "标记未读" : "标记已读", systemImage: article.isRead ? "envelope" : "envelope.open") }
        Button {
            Task { await model.articles.setStarred(id: article.id, isStarred: !article.isStarred) }
        } label: { Label(article.isStarred ? "取消收藏" : "收藏", systemImage: article.isStarred ? "star.fill" : "star") }
        Button {
            if let sourceURL { openURL(sourceURL) }
        } label: { Label("打开原文", systemImage: "arrow.up.right.square") }
        .disabled(sourceURL == nil)
    }
}

#if os(macOS)
private struct MacShareAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
#endif
