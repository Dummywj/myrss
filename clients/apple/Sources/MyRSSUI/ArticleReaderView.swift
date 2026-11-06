import MyRSSKit
import SwiftUI

struct ArticleReaderView: View {
    @State private var model: ArticleDetailModel
    let library: LibraryModel
    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(ReaderPreferences.showTranslationKey) private var showTranslation = true

    @ScaledMetric(relativeTo: .title2) private var titleSize = 24.0
    @State private var translationOverride: (id: String, show: Bool)?
    @State private var chrome = ReaderChromeTracker()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if os(macOS)
    private static let barHeight = 40.0
    #endif

    private var showingTranslation: Bool {
        guard model.detail?.availableChineseHTML != nil else { return false }
        if let translationOverride, translationOverride.id == model.id { return translationOverride.show }
        return showTranslation
    }

    init(id: String, articles: ArticlesModel, library: LibraryModel) {
        _model = State(initialValue: ArticleDetailModel(id: id, articles: articles))
        self.library = library
    }

    var body: some View {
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
                ArticleWebView(id: model.id, html: html, lead: showingTranslation ? nil : ArticleContent.lead(detail), embed: embed,
                               baseURL: ArticleHTML.browserURL(model.article?.url),
                               onScroll: { offset, maxOffset in updateChrome(offset: offset, maxOffset: maxOffset) }) { layout in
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
                                if let lead = ArticleContent.lead(detail) {
                                    Text(lead).font(.callout).foregroundStyle(.secondary).lineSpacing(5).textSelection(.enabled)
                                    Divider()
                                }
                                Text(text).font(.body).lineSpacing(6).textSelection(.enabled)
                            } else {
                                if !detail.article.summary.isEmpty {
                                    Text(detail.article.summary).font(.body).lineSpacing(6).textSelection(.enabled)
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
            if model.article?.publishedAt != nil {
                publicationDate
                    .padding(.horizontal, Theme.readerInset).padding(.vertical, 8)
                    .background(Theme.readerBackground(colorScheme))
                    .overlay(alignment: .top) { Divider().opacity(0.5) }
            }
        }
        .background(Theme.readerBackground(colorScheme))
        .navigationTitle("阅读")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        #if os(iOS)
        .toolbar { if webMode { readerToolbar } }
        .toolbar(webMode && !chrome.isVisible ? .hidden : .automatic, for: .navigationBar)
        #endif
        .onChange(of: model.id) { _, _ in chrome.reset() }
        .task(id: model.articles.detailRevision) {
            model.cancelLoading()
            await model.load()
        }
        .onDisappear { model.cancelLoading(); ReaderWebHost.shared.flushPosition() }
    }

    private var webMode: Bool {
        guard let detail = model.detail else { return false }
        return webHTML(detail, embed: model.article.flatMap { ArticleHTML.videoEmbed(for: $0.url) }) != nil
    }

    private func updateChrome(offset: Double, maxOffset: Double?) {
        var next = chrome
        next.update(offset: offset, maxOffset: maxOffset)
        guard next != chrome else { return }
        // Only the two flags are observable; skip redundant re-renders of the reader on every scroll tick.
        let flagsChanged = next.isVisible != chrome.isVisible || next.showsTitle != chrome.showsTitle
        if flagsChanged, !reduceMotion {
            withAnimation(.easeInOut(duration: 0.2)) { chrome = next }
        } else {
            chrome = next
        }
    }

    /// Title, meta line and action row, laid out in the reading column. Rendered natively so it never
    /// re-lays-out when the body loads.
    private func nativeHeader(_ article: Article, layout: ReaderLayout) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(article.title.isEmpty ? "无标题" : article.title)
                .font(.system(size: titleSize * 1.04, weight: .bold)).lineSpacing(3)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(false)
            HStack(spacing: 8) {
                Text(metaLine(article)).lineLimit(2)
                if let badge = ArticlePresentation.typeBadge(for: article) { TypeBadge(text: badge) }
            }
            .font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .allowsHitTesting(false)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { actions(article); headerTranslation }
                VStack(alignment: .leading, spacing: 10) { HStack(spacing: 18) { actions(article) }; headerTranslation }
            }
            .buttonStyle(.plain).labelStyle(.titleAndIcon)
            .font(.caption).foregroundStyle(.secondary)
        }
        .frame(width: layout.width, alignment: .leading)
        .padding(.leading, layout.leading)
        .padding(.top, 14).padding(.bottom, 26)
    }

    @ViewBuilder private var headerTranslation: some View {
        if model.detail?.availableChineseHTML != nil { translationButton() }
    }

    private func translationButton() -> some View {
        Button(showingTranslation ? "查看原文" : "查看译文") { translationOverride = (model.id, !showingTranslation) }
            .accessibilityHint("切换当前文章的正文语言")
    }

    #if os(macOS)
    private var compactBar: some View {
        let shown = chrome.isVisible && chrome.showsTitle
        return HStack(spacing: 14) {
            Text(model.article.map { $0.title.isEmpty ? "无标题" : $0.title } ?? "")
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
            Text(model.article.map { $0.title.isEmpty ? "无标题" : $0.title } ?? "")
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
                Text(article.title.isEmpty ? "无标题" : article.title)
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
