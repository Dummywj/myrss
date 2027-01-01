import Foundation
import MyRSSSharedUI
import MyRSSKit
import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// Preparing the lead scans the whole article. Keep it out of reader chrome updates.
@MainActor
private final class ReaderBodyCache {
    struct Value {
        let html: String?
        let lead: String?
        let embed: VideoEmbed?
        let hasTranslation: Bool
    }

    private var last: (detail: ArticleDetail, translated: Bool, url: String?, value: Value)?

    func value(for detail: ArticleDetail, translated: Bool, url: String?) -> Value {
        if let last, last.translated == translated, last.url == url, last.detail == detail { return last.value }
        let hasTranslation = ArticlePresentation.hasDistinctTranslation(detail: detail)
        let embed = ArticleHTML.videoEmbed(for: url)
        var html = ArticlePresentation.readerHTML(detail: detail, showTranslation: hasTranslation && translated)
        if html == nil, embed != nil {
            let text = ArticleContent.introductionText(detail)
            html = text.isEmpty ? "" : "<p>\(ArticleHTML.escape(text))</p>"
        }
        let lead = html.flatMap { _ in
            ArticleContent.lead(detail, summary: ArticlePresentation.displaySummary(for: detail.article,
                                                                                     showTranslation: translated))
        }
        let value = Value(html: html, lead: lead, embed: embed, hasTranslation: hasTranslation)
        last = (detail, translated, url, value)
        return value
    }
}

struct ArticleReaderView: View {
    static let findTopPadding: CGFloat = 12

    let id: String
    @State private var model: ArticleDetailModel
    let library: LibraryModel
    @Environment(ConnectionModel.self) private var connection
    @State private var shareTask: Task<Void, Never>?
    @State private var shareFeedback: String?
    @State private var shareAnchor = NSView()
    @State private var sharePicker: NSSharingServicePicker?
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    @ScaledMetric(relativeTo: .title2) private var baseTitleSize = 24.0
    private let preferences: ClientPreferences
    @State private var appearancePresented = false
    private var theme: ReaderTheme { preferences.effectiveTheme(systemDark: colorScheme == .dark) }
    private var titleSize: Double { ReaderLayout.titleSize(fontSize: preferences.readerFontSize, base: baseTitleSize) }
    @State private var translationOverride: (id: String, show: Bool)?
    @State private var chatPresented = false
    @State private var chrome = ReaderChromeState()
    @State private var bodyCache = ReaderBodyCache()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let barHeight: CGFloat = 40
    static let compactFindTopPadding = barHeight + 10
    static let tocTopPadding: CGFloat = 16
    static let compactTOCTopPadding = barHeight + 12
    static let tocScrollClearance = Double(barHeight) + 16
    @State private var hasWebBody = false
    @State private var readerViewportHeight: CGFloat = 0
    @State private var findSession = UUID()
    @State private var findPresented = false
    @State private var findQuery = ""
    @State private var findFocusRequest = 0
    @State private var webFindResult: ReaderFindResult?
    @State private var plainFindIndex = 1

    private var hasDistinctTranslation: Bool {
        webBody?.hasTranslation ?? false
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

    init(id: String, articles: ArticlesModel, library: LibraryModel, preferences: ClientPreferences = ClientPreferences()) {
        self.preferences = preferences
        self.id = id
        _model = State(initialValue: ArticleDetailModel(id: id, articles: articles))
        self.library = library
    }

    var body: some View {
        let palette = theme.palette
        Group {
            HStack(spacing: 0) {
                reader.readerAppearance(theme, size: preferences.readerFontSize).frame(maxWidth: .infinity)
                if chatPresented {
                    ThemeDivider(axis: .vertical)
                    chatPanel.frame(width: 360)
                }
            }
        }
        .themedToolbarBackground(palette.toolbarBackgroundColor)
        .overlay(alignment: .topTrailing) {
            MacShareAnchor(view: shareAnchor).frame(width: 1, height: 1).allowsHitTesting(false)
        }
        .task(id: shareFeedback) {
            guard shareFeedback != nil else { return }
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { shareFeedback = nil }
        }
        .focusedSceneValue(\.readerFindActions, canFind ? ReaderFindActions(
            resize: preferences.changeReaderSize,
            open: openFind,
            next: canMoveFind ? { moveFind(1) } : nil,
            previous: canMoveFind ? { moveFind(-1) } : nil
        ) : nil)
        .toolbar {
            ToolbarItem {
                Button { appearancePresented.toggle() } label: {
                    MainToolbarLabel("显示设置", systemImage: "textformat.size")
                }
                .popover(isPresented: $appearancePresented) {
                    ReaderAppearanceControls(preferences, systemDark: colorScheme == .dark)
                        .frame(width: 360)
                        .presentationBackground(palette.cardSubtleBackgroundColor)
                        .preferredColorScheme(preferences.preferredColorScheme)
                }
            }
            ToolbarItem {
                Button {
                    if findPresented { closeFind() } else { openFind() }
                } label: {
                    MainToolbarLabel("查找", systemImage: "magnifyingglass")
                }
                .disabled(!canFind)
            }
            ToolbarItem {
                Button { chatPresented.toggle() } label: { MainToolbarLabel("问 AI", systemImage: "bubble.left.and.text.bubble.right") }
            }
            ToolbarItem { shareMenu }
        }
    }

    private var chatPanel: some View {
        ArticleChatPanel(model: model.articles.chatModel(articleID: model.id), close: { chatPresented = false }) { canSend, send in
            MacChatDraftKeys(canSend: canSend, send: send)
        }
        .id(model.id)
    }

    private var reader: some View {
        let detail = model.detail
        let body = webBody
        let html = body?.html
        let showsWebBody = html != nil
        let waitingForBody = detail == nil && model.message == nil
        let mountsWebBody = showsWebBody || (hasWebBody && waitingForBody)
        let presentation = readerPresentation(
            html: html, body: body, showsWebBody: showsWebBody,
            mountsWebBody: mountsWebBody, waitingForBody: waitingForBody
        )
        .onChange(of: scenePhase) { _, phase in
            ReaderWebHost.shared.sceneChanged(active: phase == .active, background: phase == .background)
        }
        .onChange(of: id) { _, id in
            closeFind()
            ReaderWebHost.shared.toc.reset()
            model.cancelLoading()
            chrome.reset()
            shareTask?.cancel()
            shareFeedback = nil
            translationOverride = nil
            model = ArticleDetailModel(id: id, articles: model.articles)
        }

        let loadKey = LoadKey(id: model.id, revision: model.articles.detailRevision,
                              online: !connection.requests.prefersCachedContent)
        let loadingReader = presentation.task(id: loadKey) { [model] in
            await loadReaderDetail(model)
        }
        return loadingReader.onDisappear {
            closeFind()
            model.cancelLoading()
            shareTask?.cancel()
        }
    }

    private func loadReaderDetail(_ model: ArticleDetailModel) async {
        guard !Task.isCancelled else { return }
        model.cancelLoading()
        await model.load()
        if !Task.isCancelled, model.detail != nil {
            model.articles.scheduleDetailWarmup(after: model.id)
        }
    }

    private func readerPresentation(
        html: String?, body: ReaderBodyCache.Value?, showsWebBody: Bool,
        mountsWebBody: Bool, waitingForBody: Bool
    ) -> some View {
        readerLayout(html: html, body: body, showsWebBody: showsWebBody, mountsWebBody: mountsWebBody)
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
                ReaderWebHost.shared.toc.reset()
                webFindResult = nil
            }
        }
        .onChange(of: waitingForBody) { _, waiting in
            if !waiting && !showsWebBody { hasWebBody = false }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.article?.publishedAt != nil {
                publicationDate
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 8)
                    .background(theme.palette.readerBackgroundColor)
                    .overlay(alignment: .top) { ThemeDivider(opacity: 0.75) }
            }
        }
        .background(theme.palette.readerBackgroundColor)
        .navigationTitle("阅读")
    }

    private func readerLayout(
        html: String?, body: ReaderBodyCache.Value?, showsWebBody: Bool, mountsWebBody: Bool
    ) -> some View {
        VStack(spacing: 0) {
            if showsWebBody && (model.message != nil || model.stateMessage != nil) {
                errors
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            ZStack {
                if mountsWebBody {
                    ArticleWebView(id: model.id, html: html ?? "", lead: body?.lead, embed: body?.embed,
                                   baseURL: ArticleHTML.browserURL(model.article?.url), active: showsWebBody,
                                   findSession: findPresented ? findSession : nil,
                                   findQuery: findQuery, onFindResult: { webFindResult = $0 },
                                   onScroll: { offset, maxOffset in updateChrome(offset: offset, maxOffset: maxOffset) },
                                   onImage: openImage) { layout in
                        if showsWebBody, let article = model.article { nativeHeader(article, layout: layout) }
                    }
                    .overlay(alignment: .top) { compactBar }
                    // The native view's ideal size must not become the viewport's minimum.
                    .frame(minHeight: 0)
                    .onDisappear { ReaderWebHost.shared.flushPosition() }
                    .opacity(showsWebBody ? 1 : 0)
                    .allowsHitTesting(showsWebBody)
                    .accessibilityHidden(!showsWebBody)
                }
                if !showsWebBody { nonWebReader }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { readerViewportHeight = $0 }
            .overlay(alignment: .topLeading) {
                if showsWebBody {
                    ReaderTOCOverlay(
                        state: ReaderWebHost.shared.toc,
                        topPadding: compactBarVisible ? Self.compactTOCTopPadding : Self.tocTopPadding,
                        availableHeight: readerViewportHeight,
                        onSelect: { item in
                            ReaderWebHost.shared.scrollToTOCItem(
                                item,
                                clearance: Self.tocScrollClearance,
                                animated: !reduceMotion
                            )
                        }
                    )
                    .animation(chromeAnimation, value: compactBarVisible)
                }
            }
            .overlay(alignment: .topTrailing) {
                VStack(alignment: .trailing, spacing: 8) {
                    if findPresented { findBar }
                    shareStatus
                }
                .padding(.trailing, 16)
                .padding(.top, showsWebBody && compactBarVisible ? Self.compactFindTopPadding : Self.findTopPadding)
                .animation(chromeAnimation, value: compactBarVisible)
            }
        }
    }

    private var canFind: Bool { model.id == id && model.detail != nil }

    private var findBar: some View {
        ReaderFindBar(query: $findQuery, result: findResult, move: moveFind, close: closeFind) {
            MacReaderFindField(query: $findQuery, focusRequest: findFocusRequest, move: moveFind, close: closeFind)
                .frame(maxWidth: .infinity)
        }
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
        let palette = theme.palette
        return ScrollView {
            VStack(alignment: .leading, spacing: introduction == nil ? 24 : 16) {
                headerContent
                if model.message != nil || model.stateMessage != nil { errors }
                if let introduction {
                    ThemeDivider()
                    Text(introduction.title).font(.subheadline.weight(.semibold)).foregroundStyle(palette.secondaryTextColor)
                    if !plainBody.isEmpty {
                        find.highlight(plainBody, section: 1, active: active)
                            .font(.system(size: preferences.readerFontSize)).lineSpacing(5).textSelection(.enabled)
                    } else if model.detail == nil, model.isLoading {
                        ProgressView("正在加载简介…")
                    }
                } else if model.detail != nil {
                    if !plainLead.isEmpty {
                        find.highlight(plainLead, section: 0, active: active)
                            .font(.system(size: preferences.readerFontSize * 0.98)).foregroundStyle(palette.secondaryTextColor).lineSpacing(5).textSelection(.enabled)
                        ThemeDivider()
                    }
                    if !plainBody.isEmpty {
                        find.highlight(plainBody, section: 1, active: active)
                            .font(.system(size: preferences.readerFontSize)).lineSpacing(6).textSelection(.enabled)
                    }
                    if !hasPlainText {
                        ContentUnavailableView("此文章没有正文", systemImage: "doc.text",
                            description: Text("可以通过“打开原文”阅读来源网站。"))
                    }
                } else if model.isLoading {
                    ProgressView("正在加载正文…").frame(maxWidth: .infinity)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
        }
    }

    private struct LoadKey: Equatable {
        let id: String
        let revision: UUID
        let online: Bool
    }

    private func openImage(_ gallery: ReaderImageGallery) {
        MacImageViewer.shared.open(source: gallery.source, client: connection.client, gallery: gallery)
    }

    private var webMode: Bool { webBody?.html != nil }

    private var webBody: ReaderBodyCache.Value? {
        guard let detail = model.detail else { return nil }
        return bodyCache.value(for: detail, translated: showingTranslatedTitle, url: model.article?.url)
    }

    private func updateChrome(offset: Double, maxOffset: Double?) {
        chrome.update(offset: offset, maxOffset: maxOffset, headerHeight: ReaderWebHost.shared.headHeight,
                      animated: false)
    }

    private func headerModel(_ article: Article) -> ReaderHeaderView.Model {
        .init(title: title(article), meta: metaLine(article), badge: ArticlePresentation.typeBadge(for: article),
              isRead: article.isRead, isStarred: article.isStarred,
              canOpen: ArticlePresentation.sourceURL(for: article) != nil,
              translationLabel: hasDistinctTranslation ? (showingTranslation ? "查看原文" : "查看译文") : nil)
    }

    private func nativeHeader(_ article: Article, layout: ReaderLayout) -> some View {
        let headerModelName = ArticlePresentation.readerHeaderModel(
            detail: model.detail, showingTranslation: showingTranslation)
        return ReaderHeaderView(
            model: headerModel(article),
            layout: layout, titleSize: titleSize, translationModel: headerModelName,
            onRead: { Task { await model.articles.setRead(id: article.id, isRead: !article.isRead) } },
            onStar: { Task { await model.articles.setStarred(id: article.id, isStarred: !article.isStarred) } },
            onOpen: { if let sourceURL = ArticlePresentation.sourceURL(for: article) { openURL(sourceURL) } },
            onTranslate: { translationOverride = (model.id, !showingTranslation) })
    }

    private func translationButton() -> some View {
        Button(showingTranslation ? "查看原文" : "查看译文") { translationOverride = (model.id, !showingTranslation) }
            .accessibilityHint("切换当前文章的正文语言")
    }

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
            MainToolbarLabel("分享图片", systemImage: "square.and.arrow.up")
        }
        .disabled(shareTask != nil || !hasContent)
    }

    @ViewBuilder private var shareStatus: some View {
        let palette = theme.palette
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
            .foregroundStyle(palette.primaryTextColor)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(palette.cardBackgroundColor, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.separatorColor))
            .allowsHitTesting(false)
        }
    }

    private func exportArticle(_ action: ShareAction) {
        guard shareTask == nil, let detail = model.detail, let article = model.article,
              let document = MacArticleShareDocument(detail: detail, showingTranslation: showingTranslation,
                  showingTranslatedTitle: showingTranslatedTitle, header: headerModel(article),
                  fontSize: preferences.readerFontSize, titleSize: titleSize, theme: theme, locale: locale)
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
    private var chromeAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.2) }

    private var compactBar: some View {
        let shown = compactBarVisible
        let palette = theme.palette
        return HStack(spacing: 14) {
            Text(model.article.map(title) ?? "")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.primaryTextColor)
                .lineLimit(1).truncationMode(.tail)
                .opacity(chrome.showsTitle ? 1 : 0)
            Spacer(minLength: 8)
            // The full row lives under the meta line; the bar repeats it icon-only once that has scrolled away.
            if let article = model.article, chrome.showsTitle {
                actions(article).labelStyle(.iconOnly)
                if hasDistinctTranslation { translationButton().font(.caption) }
            }
        }
        .buttonStyle(.borderless).controlSize(.small)
        .foregroundStyle(palette.secondaryTextColor)
        .padding(.horizontal, Theme.readerInset)
        .frame(height: Self.barHeight)
        .background(palette.toolbarBackgroundColor.opacity(0.96))
        .overlay(alignment: .bottom) { ThemeDivider(opacity: chrome.showsTitle ? 0.9 : 0) }
        .offset(y: shown ? 0 : -Self.barHeight)
        .opacity(shown ? 1 : 0)
        .animation(chromeAnimation, value: shown)
        .allowsHitTesting(shown)
    }

    @ViewBuilder private var headerContent: some View {
        if let article = model.article {
            VStack(alignment: .leading, spacing: 12) {
                Text(title(article))
                    .font(.system(size: titleSize, weight: .bold)).lineSpacing(4).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(metaLine(article)).lineLimit(2)
                        .textSelection(.enabled)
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
        return ArticlePresentation.readerMetaLine(sourceTitle: source, author: article.author)
    }

    @ViewBuilder private var publicationDate: some View {
        if let article = model.article, article.publishedAt != nil {
            ArticleDate(article: article)
                .font(.caption).foregroundStyle(theme.palette.tertiaryTextColor)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private var errors: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let message = model.message {
                if model.isMissingOffline {
                    Text(message).foregroundStyle(theme.palette.secondaryTextColor)
                } else {
                    ErrorBanner(message: message, retry: { Task { await model.load() } })
                }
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
        } label: { Label(ArticleActionTitle.read(isRead: article.isRead), systemImage: article.isRead ? "envelope" : "envelope.open") }
        Button {
            Task { await model.articles.setStarred(id: article.id, isStarred: !article.isStarred) }
        } label: { Label(ArticleActionTitle.star(isStarred: article.isStarred), systemImage: article.isStarred ? "star.fill" : "star") }
        Button {
            if let sourceURL { openURL(sourceURL) }
        } label: { Label("打开原文", systemImage: "arrow.up.right.square") }
        .disabled(sourceURL == nil)
    }
}

private struct MacShareAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
