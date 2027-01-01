import Foundation
import MyRSSSharedUI
import MyRSSKit
import SwiftUI

struct ArticleReaderView: View {
    static let findTopPadding: CGFloat = 8

    let id: String
    @State private var model: ArticleDetailModel
    let library: LibraryModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    @ScaledMetric(relativeTo: .title2) private var baseTitleSize = 24.0
    @Environment(\.horizontalSizeClass) private var widthClass
    private let preferences: ClientPreferences
    @State private var appearancePresented = false
    private var theme: ReaderTheme { preferences.effectiveTheme(systemDark: colorScheme == .dark) }
    private var titleSize: Double { ReaderLayout.titleSize(fontSize: preferences.readerFontSize, base: baseTitleSize) }
    @State private var translationOverride: (id: String, show: Bool)?
    @State private var chatPresented = false
    @State private var imageFeedback: ImageFeedbackToast.Message?
    @State private var chrome = ReaderChromeState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var findBarFrame: CGRect?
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

    init(id: String, articles: ArticlesModel, library: LibraryModel, preferences: ClientPreferences = ClientPreferences()) {
        self.preferences = preferences
        self.id = id
        _model = State(initialValue: ArticleDetailModel(id: id, articles: articles))
        self.library = library
    }

    var body: some View {
        let palette = theme.palette
        Group {
            reader.readerAppearance(theme, size: preferences.readerFontSize).sheet(isPresented: $chatPresented) {
                chatPanel
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackgroundInteraction(.enabled(upThrough: .medium))
                    .presentationBackground(palette.listBackgroundColor)
                    .appTheme(theme, preferredColorScheme: preferences.preferredColorScheme)
            }
        }
        .overlay(alignment: .top) { ImageFeedbackToast(message: $imageFeedback) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                let button = Button { appearancePresented.toggle() } label: {
                    Label("显示设置", systemImage: "textformat.size")
                }
                let controls = ReaderAppearanceControls(preferences, systemDark: colorScheme == .dark)
                if widthClass == .regular {
                    button.popover(isPresented: $appearancePresented) {
                        controls
                            .frame(width: 360)
                            .presentationBackground(palette.cardSubtleBackgroundColor)
                            .preferredColorScheme(preferences.preferredColorScheme)
                    }
                } else {
                    button.sheet(isPresented: $appearancePresented) {
                        controls
                            .presentationDetents([.height(290)])
                            .presentationDragIndicator(.visible)
                            .presentationBackgroundInteraction(.enabled)
                            .presentationBackground(palette.cardSubtleBackgroundColor)
                            .preferredColorScheme(preferences.preferredColorScheme)
                    }
                }
            }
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
        }
    }

    private func showImageFeedback(_ message: String) {
        imageFeedback = .init(text: message)
    }

    private var chatPanel: some View {
        ArticleChatPanel(model: model.articles.chatModel(articleID: model.id), close: { chatPresented = false })
            .id(model.id)
    }

    private var reader: some View {
        let detail = model.detail
        let embed = self.embed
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
                                   findSession: findPresented ? findSession : nil,
                                   findQuery: findQuery, onFindResult: { webFindResult = $0 },
                                   onScroll: { offset, maxOffset in updateChrome(offset: offset, maxOffset: maxOffset) },
                                   onImageFeedback: showImageFeedback) { layout in
                        if showsWebBody, let article = model.article { nativeHeader(article, layout: layout) }
                    }
                    .environment(\.readerFindBarFrame, findPresented ? findBarFrame : nil)
                    // The native view's ideal size must not become the viewport's minimum.
                    .frame(minHeight: 0)
                    .onDisappear { ReaderWebHost.shared.flushPosition() }
                    .opacity(showsWebBody ? 1 : 0)
                    .allowsHitTesting(showsWebBody)
                    .accessibilityHidden(!showsWebBody)
                }
                if !showsWebBody { nonWebReader }
            }
            .overlay(alignment: .topTrailing) {
                if findPresented {
                    findBar
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { findBarFrame = $0 }
                        .padding(.horizontal, 12)
                        .padding(.top, Self.findTopPadding)
                }
            }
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
        .background(theme.palette.readerBackgroundColor)
        .themedToolbarBackground(theme.palette.toolbarBackgroundColor)
        .navigationTitle("阅读")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if webMode { readerToolbar } }
        .onChange(of: scenePhase, initial: true) { _, phase in
            ReaderWebHost.shared.sceneChanged(active: phase == .active, background: phase == .background)
        }
        .onChange(of: id) { _, id in
            closeFind()
            model.cancelLoading()
            chrome.reset()
            translationOverride = nil
            model = ArticleDetailModel(id: id, articles: model.articles)
        }
        .task(id: LoadKey(id: model.id, revision: model.articles.detailRevision,
                          online: !connection.requests.prefersCachedContent, background: scenePhase == .background)) { [model] in
            guard !Task.isCancelled else { return }
            model.cancelLoading()
            guard scenePhase != .background else { return }
            await model.load()
            if !Task.isCancelled, model.detail != nil { model.articles.scheduleDetailWarmup(after: model.id) }
        }
        .onDisappear {
            closeFind()
            model.cancelLoading()
        }
    }

    private var canFind: Bool { model.id == id && model.detail != nil }

    private var findBar: some View {
        ReaderFindBar(query: $findQuery, result: findResult, move: moveFind, close: closeFind) {
            ReaderFindField(query: $findQuery, focusRequest: findFocusRequest, move: moveFind, close: closeFind)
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
        findBarFrame = nil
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
            .frame(maxWidth: Theme.readerWidth, alignment: .leading)
            .padding(.horizontal, Theme.readerInset).padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    private struct LoadKey: Equatable {
        let id: String
        let revision: UUID
        let online: Bool
        let background: Bool
    }

    private var embed: VideoEmbed? {
        model.article.flatMap { ArticleHTML.videoEmbed(for: $0.url, bilibiliMobilePlayer: true) }
    }

    private var webMode: Bool {
        guard let detail = model.detail else { return false }
        return webHTML(detail, embed: embed) != nil
    }

    private func updateChrome(offset: Double, maxOffset: Double?) {
        chrome.update(offset: offset, maxOffset: maxOffset, headerHeight: ReaderWebHost.shared.headHeight,
                      animated: !reduceMotion)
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

    private func webHTML(_ detail: ArticleDetail, embed: VideoEmbed?) -> String? {
        if let html = ArticlePresentation.readerHTML(detail: detail, showTranslation: showingTranslation) { return html }
        guard embed != nil else { return nil }
        // Videos without a collected body still show the player, with the description below it.
        let text = ArticleContent.introductionText(detail)
        return text.isEmpty ? "" : "<p>\(ArticleHTML.escape(text))</p>"
    }

    @ViewBuilder private var headerContent: some View {
        if let article = model.article {
            let palette = theme.palette
            VStack(alignment: .leading, spacing: 12) {
                Text(title(article))
                    .font(.system(size: titleSize, weight: .bold)).lineSpacing(4).textSelection(.enabled)
                    .foregroundStyle(palette.primaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Text(metaLine(article)).lineLimit(2)
                        .textSelection(.enabled)
                    if let badge = ArticlePresentation.typeBadge(for: article) { TypeBadge(text: badge) }
                }
                .font(.subheadline).foregroundStyle(palette.secondaryTextColor)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { actions(article) }
                    VStack(alignment: .leading, spacing: 12) { actions(article) }
                }
                .buttonStyle(.borderless).controlSize(.small)
                .font(.caption).foregroundStyle(palette.secondaryTextColor)
                if hasDistinctTranslation {
                    Button(showingTranslation ? "查看原文" : "查看译文") {
                        translationOverride = (model.id, !showingTranslation)
                    }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(palette.secondaryTextColor)
                    .accessibilityHint("切换当前文章的正文语言")
                }
            }
        }
    }

    private func metaLine(_ article: Article) -> String {
        let source = library.subscriptions.first { $0.id == article.subscriptionId }?.displayTitle
            ?? ArticleHTML.browserURL(article.url)?.host ?? ""
        let publishedAtText = article.publishedAt?.formatted(ArticleDate.fullFormat.locale(locale))
        return ArticlePresentation.readerMetaLine(sourceTitle: source, author: article.author, publishedAtText: publishedAtText)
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
