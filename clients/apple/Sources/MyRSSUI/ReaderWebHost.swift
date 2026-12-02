import MyRSSKit
import Observation
import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#endif

/// Scroll position of the reader's web content, read by the native header overlay only.
@MainActor @Observable
final class ReaderScrollState {
    /// Content offset (0 at the top of the article).
    var offset = 0.0
    /// Space the web view reserves above the document (status bar and navigation bar on iPhone).
    var reserve = 0.0
}

@MainActor @Observable
final class ReaderPageState {
    var pagination: ReaderPagination?
}

struct ReaderWebContent: Equatable {
    var id: String
    var html: String
    var lead: String?
    var embed: VideoEmbed?
    var baseURL: URL?
    var fontSize: Double
    var dark: Bool
    var readingMode: ReaderReadingMode = .scroll
    var columnsPerSpread = 1
    var pagedTitle = ""
    var pagedMeta = ""
}

/// Serves `myrss-image://proxy?url=<source>` through the authenticated client.
@MainActor
final class ImageSchemeHandler: NSObject, WKURLSchemeHandler {
    var client: APIClient?
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        let key = ObjectIdentifier(urlSchemeTask)
        tasks[key] = Task { [weak self] in
            defer { self?.tasks[key] = nil }
            do {
                guard let client = self?.client, let url = urlSchemeTask.request.url,
                      let source = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "url" })?.value else {
                    throw URLError(.badURL)
                }
                let (data, mime) = try await client.imageData(for: source)
                guard !Task.isCancelled else { return }
                urlSchemeTask.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                guard !Task.isCancelled else { return }
                urlSchemeTask.didFailWithError(error)
            }
        }
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        tasks.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }
}

/// One long-lived `WKWebView` shared by every article. The stylesheet is loaded once; opening another
/// article replaces only the body by script, so there is no new view, no new document and no flash.
@MainActor
final class ReaderWebHost: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let shared = ReaderWebHost()

    let web: WKWebView
    let scroll = ReaderScrollState()
    let pages = ReaderPageState()
    var onCenterTap: () -> Void = {}
    var client: APIClient? { didSet { imageHandler.client = client } }
    /// Registered on the configuration before the web view exists: WebKit copies the configuration at creation.
    private let imageHandler = ImageSchemeHandler()
    var open: (URL) -> Void = { _ in }
    var onScroll: (Double, Double?) -> Void = { _, _ in }
    var onImage: (String) -> Void = { _ in }
    #if os(iOS)
    var onImageFeedback: (String) -> Void = { _ in }
    #endif
    var onPositionSaved: ((String, ReadingPosition) -> Void)?
    var onPositionFlush: ((String, ReadingPosition) async -> Void)?
    var positions: ReadingPositionStore? = ReadingPositionStore.standard()

    private(set) var documentMutationCount = 0
    private(set) var restoreApplyCount = 0
    private var initialDocument = true
    private var embedding = false
    private var templateReady = false
    private var loadedTemplate: String?
    private var documentKey: String?
    private var articleID: String?
    private var documentOwner = UUID().uuidString
    private(set) var headHeight = 0.0
    private var canSave = false
    private var saveTask: Task<Void, Never>?
    private var restoreGeneration = 0
    private var readerOwnsPosition = false
    private var interactionGeneration = 0
    private var activeNavigation: WKNavigation?
    private var sceneActive = true
    private var appearanceDark: Bool?
    private var lastContent: ReaderWebContent?
    private var lastPaneWidth = 0.0
    private var queuedContent: (ReaderWebContent, Double)?
    private var findRequest: ReaderFindRequest?
    private var findResult: ((ReaderFindResult) -> Void)?
    private var findReady = false
    private var findGeneration = 0
    private var pendingRestore: (position: ReadingPosition, generation: Int, interaction: Int)?
    private var restoreRetryCount = 0
    private var restoreRetrying = false
    private var readingMode: ReaderReadingMode = .scroll
    private var pageColumns = 1
    private var progress = 0.0
    private var presentationProgress: (id: String, fraction: Double)?
    private var forcedScrollRestore = false
    private var pagePositionDirty = false
    private var pageTurnTask: Task<Void, Never>?
    private var pageTurn: ReaderPageTurn?
    private var viewportSize: CGSize = .zero
    #if os(macOS)
    private var pageKeyMonitor: Any?
    #endif
    #if os(iOS)
    private var contextImageSource: String?
    private let imageContextMenu = ReaderImageContextMenu()
    private var offsetObservation: NSKeyValueObservation?
    #endif

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(imageHandler, forURLScheme: "myrss-image")
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController.addUserScript(WKUserScript(source: ReaderFindScript.install,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.websiteDataStore = .nonPersistent()
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        let view = ReaderWebView(frame: .zero, configuration: configuration)
        #else
        let view = WKWebView(frame: .zero, configuration: configuration)
        #endif
        web = view
        super.init()
        view.navigationDelegate = self
        #if os(iOS)
        view.uiDelegate = self
        imageContextMenu.attach(to: view, contentController: configuration.userContentController)
        imageContextMenu.client = { [weak self] in self?.client }
        imageContextMenu.feedback = { [weak self] in self?.onImageFeedback($0) }
        imageContextMenu.zoom = { [weak self] in self?.onImage($0) }
        #endif
        view.allowsBackForwardNavigationGestures = false
        #if os(macOS)
        view.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.viewportDidResize() }
        }
        #endif
        observeScrolling()
        configuration.userContentController.add(self, contentWorld: .defaultClient, name: "readerImage")
        configuration.userContentController.add(self, contentWorld: .defaultClient, name: "readerPages")
        #if os(iOS)
        view.scrollView.panGestureRecognizer.addTarget(self, action: #selector(readerPanChanged(_:)))
        view.onInsetChange = { [weak self] in self?.scroll.reserve = $0 }
        #endif
    }

    /// Start the web content process and load the stylesheet before the first article is opened.
    func warmUp(dark: Bool, fontSize: Double = 17) {
        if let positions { Task(priority: .utility) { await positions.warmUp() } }
        guard loadedTemplate == nil else { return }
        appearanceDark = dark
        load(template: template(fontSize: fontSize, dark: dark, embed: nil),
             document: ArticleHTML.document(body: "", fontSize: fontSize, dark: dark, topInset: headHeight))
    }

    // MARK: Content

    #if os(iOS)
    /// A new representable can adopt the same document after returning from the list.
    /// UIKit may clamp its retained offset during reparenting, so matching HTML is
    /// not evidence that this presentation has restored its reading position.
    func beginPresentation(preserveProgress: Bool = false) {
        if preserveProgress || readingMode == .paged, let articleID, canSave {
            presentationProgress = (articleID, progress)
        }
        cancelPageTurn()
        trace("begin-presentation")
        flushPosition()
        canSave = false
        readerOwnsPosition = false
        restoreGeneration += 1
        documentKey = nil
    }
    #endif

    func setHeadHeight(_ height: Double) {
        guard height.isFinite, abs(height - headHeight) >= 0.5 else { return }
        headHeight = height
        if templateReady, readingMode == .scroll { run(ArticleHTML.headHeightScript(height)) }
        viewportDidResize()
    }

    func apply(_ content: ReaderWebContent, paneWidth: Double) {
        if lastContent?.dark != content.dark { trace("appearance-request-\(content.dark ? "dark" : "light")") }
        lastContent = content
        if let findRequest, findRequest.articleID != content.id {
            clearFind(session: findRequest.session)
        }
        lastPaneWidth = paneWidth
        // Never overlap native about:blank navigations. A warm-up's delayed policy callback can
        // otherwise consume the next load's one-shot initialDocument permission and cancel it.
        // Keep only the latest article/revalidation until the current template has finished.
        if loadedTemplate != nil, !templateReady {
            queuedContent = (content, paneWidth)
            trace("queue-content")
            return
        }
        embedding = content.embed != nil
        let key = [content.id, String(content.html.count), String(content.html.hashValue),
                   content.lead ?? "", content.embed?.url.absoluteString ?? "", content.baseURL?.absoluteString ?? "",
                   String(content.fontSize), content.readingMode.rawValue, content.pagedTitle, content.pagedMeta].joined(separator: "|")
        if sceneActive, templateReady, appearanceDark != content.dark {
            run(ArticleHTML.appearanceScript(dark: content.dark))
            appearanceDark = content.dark
            cancelPageTurn()
            if readingMode == .paged { run("globalThis.myrssPages?.layout(); true") }
        }
        if content.readingMode == .paged, pageColumns != content.columnsPerSpread {
            pageColumns = content.columnsPerSpread
            cancelPageTurn()
            run("globalThis.myrssPages?.configure(\(pageColumns)); true")
        }
        guard key != documentKey else { return }
        trace("apply-before")
        flushPosition()
        cancelPageTurn()
        let sameArticle = articleID == content.id
        let wasPaged = readingMode == .paged
        let startsPaged = content.readingMode == .paged
        let liveFraction = sameArticle && canSave ? progress : nil
        let carriedFraction = presentationProgress.flatMap { $0.id == content.id ? $0.fraction : nil }
        presentationProgress = nil
        let transfer = carriedFraction ?? ((wasPaged || startsPaged) ? liveFraction : nil)
        let waitingPosition = sameArticle && (wasPaged || startsPaged) ? pendingSaved : nil
        pendingSaved = nil
        // Keep the scroll offset only when the reader already owns it. If the previous apply of this article has not
        // finished restoring yet (cached body, then the revalidated body), a "refresh" would mark the offset 0 as the
        // reader's own and overwrite the saved position, so that case is a fresh open that restores again.
        let refresh = !wasPaged && !startsPaged && carriedFraction == nil
            && sameArticle && templateReady && (canSave || readerOwnsPosition)
        forcedScrollRestore = !startsPaged && transfer != nil
        readingMode = content.readingMode
        pagePositionDirty = false
        pages.pagination = nil
        readerOwnsPosition = false
        documentKey = key
        findReady = false
        findGeneration += 1
        articleID = content.id
        canSave = false
        if !refresh { progress = transfer ?? 0 }
        restoreGeneration += 1
        pendingRestore = nil
        restoreRetryCount = 0
        restoreRetrying = false
        documentOwner = UUID().uuidString
        #if os(iOS)
        (web as? ReaderWebView)?.paged = startsPaged
        #else
        if startsPaged { installPageKeys() } else { removePageKeys() }
        #endif
        let final = ImageVariants.finalWidth(paneWidth: paneWidth)
        let body = ArticleHTML.proxyImages(in: ArticleHTML.readerBody(html: content.html), baseURL: content.baseURL,
                                           placeholderWidth: ImageVariants.placeholderWidth, finalWidth: final,
                                           loadEagerly: startsPaged)
        let wanted = template(fontSize: content.fontSize, dark: content.dark, embed: content.embed) + (startsPaged ? "|paged" : "")
        let saved: SavedPosition = if let transfer {
            .known(Self.fractionPosition(transfer))
        } else {
            refresh ? .known(nil) : waitingPosition ?? savedPosition(for: content.id)
        }
        let canSwap = !startsPaged && templateReady && loadedTemplate == wanted && content.embed == nil
        #if os(macOS)
        if !refresh, !(canSwap && saved.canStartAtTop) { web.isHidden = true }
        #else
        if !refresh { web.isHidden = true }
        #endif
        if canSwap {
            documentMutationCount += 1
            trace("swap-document")
            #if os(iOS)
            // UIKit owns the inset-aware reset below. A DOM scrollTo queued here can arrive
            // after that reset and move the first paragraph back underneath the native header.
            let keepDOMScroll = true
            #else
            let keepDOMScroll = refresh
            #endif
            var script = "globalThis.myrssFind?.clear();document.documentElement.setAttribute('data-reader-owner','\(documentOwner)');"
                + ArticleHTML.swapScript(bodyHTML: body, lead: content.lead, headHeight: headHeight, keepScroll: keepDOMScroll)
                + ";" + Self.installContentScripts
            let generation = restoreGeneration
            let interaction = interactionGeneration
            #if os(macOS)
            let inlineRestore: Bool
            if case .known(let position?) = saved, position.isWorthRestoring || forcedScrollRestore {
                let interaction = interactionGeneration
                if hasUsableNativeViewport {
                    inlineRestore = true
                    pendingRestore = (position, generation, interaction)
                    script += ";" + restoreScript(position)
                } else {
                    inlineRestore = false
                    pendingRestore = (position, generation, interaction)
                }
            } else {
                inlineRestore = false
            }
            #endif
            web.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
                MainActor.assumeIsolated {
                    guard let self, generation == self.restoreGeneration else { return }
                    #if os(macOS)
                    if inlineRestore {
                        self.finishRestore(result, generation: generation, interaction: interaction)
                        self.findContentReady()
                        return
                    }
                    #endif
                    self.contentReady(generation: generation, saved: saved, keepScroll: refresh)
                }
            }
        } else {
            pendingSaved = saved
            appearanceDark = content.dark
            load(template: wanted, document: ArticleHTML.document(body: body, fontSize: content.fontSize, dark: content.dark,
                lead: content.lead, embed: content.embed, topInset: headHeight, readingMode: content.readingMode,
                columnsPerSpread: content.columnsPerSpread, pagedTitle: content.pagedTitle, pagedMeta: content.pagedMeta))
        }
    }

    private enum SavedPosition {
        case known(ReadingPosition?)
        case loading(Task<ReadingPosition?, Never>)

        var canStartAtTop: Bool {
            if case .known(let position) = self { return position?.isWorthRestoring != true }
            return false
        }
    }

    private func savedPosition(for id: String) -> SavedPosition {
        guard let positions else { return .known(nil) }
        switch positions.cachedPosition(for: id) {
        case .loaded(let position): return .known(position)
        case .notLoaded: return .loading(Task { await positions.position(for: id) })
        }
    }

    private static var installContentScripts: String {
        let scripts = ArticleHTML.imageUpgradeScript + ";" + ReaderImageInteraction.install
        #if os(iOS)
        return scripts + ReaderImageInteraction.normalizeImageLinks + ReaderImageInteraction.useNativeImageMenus
        #else
        return scripts
        #endif
    }
    private var pendingSaved: SavedPosition?

    private func template(fontSize: Double, dark: Bool, embed: VideoEmbed?) -> String {
        "\(fontSize)|\(embed?.url.absoluteString ?? "")"
    }

    private func load(template: String, document: String) {
        documentMutationCount += 1
        trace("load-document")
        loadedTemplate = template
        templateReady = false
        initialDocument = true
        activeNavigation = web.loadHTMLString(document.replacingOccurrences(of: "<html ", with: "<html data-reader-owner=\"\(documentOwner)\" "), baseURL: nil)
    }

    private func run(_ script: String) {
        web.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
    }

    private func contentReady(generation: Int, saved: SavedPosition, keepScroll: Bool = false) {
        guard generation == restoreGeneration else { return }
        if readingMode == .paged {
            Task { [weak self] in
                let position: ReadingPosition?
                switch saved {
                case .known(let value): position = value
                case .loading(let task): position = await task.value
                }
                guard let self, generation == self.restoreGeneration else { return }
                self.progress = position?.fraction ?? 0
                self.restorePages(generation: generation)
            }
            return
        }
        defer { findContentReady() }
        if keepScroll || readerOwnsPosition { canSave = true; return }
        scroll.offset = 0
        onScroll(0, nil)
        switch saved {
        case .known(let position):
            restore(position, generation: generation)
        case .loading(let task):
            Task { [weak self] in
                let position = await task.value
                self?.restore(position, generation: generation)
            }
        }
    }

    #if os(macOS)
    var hasUsableNativeViewport: Bool {
        web.window != nil && web.bounds.width > 0 && web.bounds.height > 0
    }
    #else
    private var hasUsableNativeViewport: Bool {
        web.window != nil && web.bounds.width > 0 && web.bounds.height > 0
    }
    #endif

    func viewportDidResize() {
        if viewportSize != web.bounds.size {
            viewportSize = web.bounds.size
            cancelPageTurn()
        }
        attemptPendingRestore(resetRetries: !restoreRetrying)
    }

    private func restorePages(generation: Int) {
        let fraction = progress.isFinite ? min(1, max(0, progress)) : 0
        web.evaluateJavaScript("myrssPages.configure(\(pageColumns)); myrssPages.restore(\(fraction))",
                               in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, generation == self.restoreGeneration else { return }
                self.receivePages(try? result.get())
                self.web.isHidden = false
                self.findContentReady()
            }
        }
    }

    private func receivePages(_ value: Any?, moved: Bool = false) {
        guard let values = value as? [Int], values.count == 3, values[1] == pageColumns else { return }
        let pagination = ReaderPagination(totalPages: values[0], columnsPerSpread: values[1], spreadIndex: values[2])
        if pages.pagination != pagination { pages.pagination = pagination }
        canSave = true
        if moved {
            progress = pagination.progress
            pagePositionDirty = true
            scheduleSave()
        }
    }

    private func cancelPageTurn() {
        pageTurnTask?.cancel()
        pageTurnTask = nil
        pageTurn?.remove()
        pageTurn = nil
    }

    func turnPage(_ direction: Int) {
        guard readingMode == .paged, findReady, let pagination = pages.pagination, direction != 0 else { return }
        let target = pagination.spreadIndex + (direction > 0 ? 1 : -1)
        guard (0..<pagination.totalSpreads).contains(target) else { return }
        cancelPageTurn()
        pageTurnTask = Task { [weak self] in
            guard let self else { return }
            let old = await ReaderPageTurn.snapshot(web)
            guard !Task.isCancelled else { return }
            if let old { pageTurn = ReaderPageTurn(web: web, previous: old) }
            _ = try? await web.callAsyncJavaScript(
                "myrssPages.go(target); await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))); return true",
                arguments: ["target": target], in: nil, contentWorld: .defaultClient
            )
            guard !Task.isCancelled else { return }
            if let old, let pageTurn {
                let destination = ReaderPageTurn.reduceMotion ? nil : await ReaderPageTurn.snapshot(web)
                guard !Task.isCancelled else { return }
                let duration = pageTurn.animate(previous: old, destination: destination,
                                                forward: direction > 0, spread: pagination.columnsPerSpread == 2)
                try? await Task.sleep(for: duration)
                guard !Task.isCancelled else { return }
            }
            pageTurn?.remove()
            pageTurn = nil
            pageTurnTask = nil
        }
    }

    #if os(macOS)
    private func installPageKeys() {
        guard pageKeyMonitor == nil else { return }
        pageKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, self.readingMode == .paged, self.findReady, !self.web.isHidden,
                      let window = self.web.window, window.isKeyWindow, event.window === window,
                      event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
                if let input = window.firstResponder as? NSView, input is any NSTextInputClient,
                   !input.isDescendant(of: self.web) { return false }
                switch event.keyCode {
                case 123, 116: self.turnPage(-1)
                case 124, 121: self.turnPage(1)
                case 49: self.turnPage(event.modifierFlags.contains(.shift) ? -1 : 1)
                default: return false
                }
                return true
            }
            return consumed ? nil : event
        }
    }

    private func removePageKeys() {
        if let pageKeyMonitor { NSEvent.removeMonitor(pageKeyMonitor) }
        pageKeyMonitor = nil
    }
    #endif

    private func attemptPendingRestore(resetRetries: Bool) {
        guard hasUsableNativeViewport, let pending = pendingRestore,
              pending.generation == restoreGeneration, pending.interaction == interactionGeneration else { return }
        if resetRetries {
            restoreRetryCount = 0
            restoreRetrying = false
        }
        pendingRestore = nil
        restore(pending.position, generation: pending.generation)
    }

    private func retryRestoreAfterLayout(_ position: ReadingPosition, generation: Int, interaction: Int) {
        guard generation == restoreGeneration, interaction == interactionGeneration else { return }
        guard restoreRetryCount < 8 else {
            pendingRestore = nil
            restoreRetrying = false
            web.isHidden = false
            canSave = false
            return
        }
        restoreRetryCount += 1
        restoreRetrying = true
        pendingRestore = (position, generation, interaction)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.restoreRetryCount > 0, generation == self.restoreGeneration,
                  interaction == self.interactionGeneration else { return }
            self.attemptPendingRestore(resetRetries: false)
        }
    }

    // MARK: Reading position

    private struct Snapshot {
        var tops: [Double]; var height: Double; var viewport: Double; var length: Int
        var y: Double; var first: Int; var offset: Double; var width: Double; var owner: String; var images: Int; var pendingImages: Int
    }

    #if os(iOS)
    private func snapshot() async -> Snapshot? {
        guard let value = try? await web.evaluateJavaScript(ArticleHTML.positionScript, in: nil, contentWorld: .defaultClient) else { return nil }
        let parsed = Self.parse(value)
        trace("snapshot", snapshot: parsed)
        return parsed
    }
    #endif

    /// Opt-in local metrics only: no HTML, URLs, article text or credentials.
    private func trace(_ event: String, snapshot: Snapshot? = nil, id: String? = nil) {
        #if DEBUG
        guard let path = ProcessInfo.processInfo.environment["MYRSS_POSITION_TRACE"], path.hasPrefix("/") else { return }
        var row: [String: Any] = ["event": event, "id": id ?? articleID ?? "", "generation": restoreGeneration,
                                   "canSave": canSave, "interaction": interactionGeneration, "readerOwnsPosition": readerOwnsPosition, "time": Date().timeIntervalSince1970]
        row["hostOwner"] = documentOwner
        #if os(iOS)
        row["nativeWidth"] = web.bounds.width; row["nativeHeight"] = web.bounds.height
        row["hidden"] = web.isHidden; row["alpha"] = web.alpha
        row["mounted"] = web.window != nil; row["nativeY"] = web.scrollView.contentOffset.y
        row["nativeContentHeight"] = web.scrollView.contentSize.height
        row["nativeInsetTop"] = web.scrollView.adjustedContentInset.top
        row["nativeInsetBottom"] = web.scrollView.adjustedContentInset.bottom
        #endif
        if let snapshot {
            row["y"] = snapshot.y; row["length"] = snapshot.length; row["height"] = snapshot.height
            row["images"] = snapshot.images; row["pendingVisibleImages"] = snapshot.pendingImages; row["width"] = snapshot.width; row["owner"] = snapshot.owner; row["viewport"] = snapshot.viewport; row["blocks"] = snapshot.tops.count
        }
        guard var data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) else { return }
        data.append(10)
        let url = URL(fileURLWithPath: path)
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        if let handle = try? FileHandle(forWritingTo: url) { defer { try? handle.close() }; _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data) }
        #endif
    }

    private static func parse(_ value: Any?) -> Snapshot? {
        guard let items = value as? [Any], items.count == 11, let tops = (items[0] as? [NSNumber])?.map(\.doubleValue),
              let height = (items[1] as? NSNumber)?.doubleValue, let viewport = (items[2] as? NSNumber)?.doubleValue,
              let length = (items[3] as? NSNumber)?.intValue, let y = (items[4] as? NSNumber)?.doubleValue,
              let first = (items[5] as? NSNumber)?.intValue, let offset = (items[6] as? NSNumber)?.doubleValue,
              let width = (items[7] as? NSNumber)?.doubleValue, let owner = items[8] as? String,
              let images = (items[9] as? NSNumber)?.intValue, let pendingImages = (items[10] as? NSNumber)?.intValue else { return nil }
        return Snapshot(tops: tops, height: height, viewport: viewport, length: length, y: y, first: first, offset: offset, width: width, owner: owner, images: images, pendingImages: pendingImages)
    }

    private func position(from s: Snapshot) -> ReadingPosition {
        ReadingPosition(fraction: ReadingPosition.fraction(offset: s.y, contentHeight: s.height, viewportHeight: s.viewport),
                        blockIndex: s.first, blockOffset: s.offset, blockCount: s.tops.count, contentLength: s.length)
    }

    private static func fractionPosition(_ fraction: Double) -> ReadingPosition {
        ReadingPosition(fraction: fraction, blockIndex: 0, blockOffset: 0, blockCount: 0, contentLength: 0)
    }

    /// Save where the reader is now. The script is queued before any later body swap, so it sees this article.
    func flushPosition(immediateSync: Bool = false, completion: (@MainActor () -> Void)? = nil) {
        trace("flush-request")
        saveTask?.cancel()
        if readingMode == .paged {
            guard pagePositionDirty, let id = articleID, let store = positions else { completion?(); return }
            pagePositionDirty = false
            persist(Self.fractionPosition(progress), id: id, store: store,
                    immediateSync: immediateSync, completion: completion)
            return
        }
        guard canSave, hasUsableNativeViewport, let id = articleID, let store = positions else { completion?(); return }
        let owner = documentOwner
        // The result may arrive after apply advances the host. Match the DOM's owner at
        // evaluation time, not the host's current id/generation at callback time.
        web.evaluateJavaScript(ArticleHTML.positionScript, in: nil, in: .defaultClient) { result in
            // SwiftUI detaches the shared view between readers. WebKit can still return text
            // and scrollY then, with a zero viewport on Mac or a stale positive viewport
            // on iOS. Neither describes the visible article layout.
            guard MainActor.assumeIsolated({ self.hasUsableNativeViewport }),
                  case .success(let value) = result, let snapshot = Self.parse(value),
                  snapshot.length > 0, snapshot.height > 0, snapshot.viewport > 0, snapshot.width > 0, snapshot.owner == owner else { MainActor.assumeIsolated { completion?() }; return }
            MainActor.assumeIsolated {
                self.trace("save", snapshot: snapshot, id: id)
                self.persist(self.position(from: snapshot), id: id, store: store,
                             immediateSync: immediateSync, completion: completion)
            }
        }
    }

    private func persist(_ position: ReadingPosition, id: String, store: ReadingPositionStore,
                         immediateSync: Bool, completion: (@MainActor () -> Void)?) {
        Task {
            await store.save(position, for: id)
            if immediateSync {
                await onPositionFlush?(id, position)
            } else {
                onPositionSaved?(id, position)
            }
            completion?()
        }
    }

    private func scheduleSave() {
        guard canSave else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.flushPosition()
        }
    }

    private func restore(_ saved: ReadingPosition?, generation: Int) {
        guard generation == restoreGeneration, !readerOwnsPosition else { return }
        guard let saved, saved.isWorthRestoring || forcedScrollRestore else {
            #if os(iOS)
            // DOM scrollTo(0,0) on a body swap leaves UIKit at native offset zero,
            // underneath the reserved navigation/header overlay. An unread article starts at -inset.
            web.scrollView.setContentOffset(CGPoint(x: 0, y: -web.scrollView.adjustedContentInset.top), animated: false)
            // WebKit commits the swapped body's layout after the script completion. Its later
            // native scroll update can clamp the inset away, so finish the reset after that layout.
            Task { [weak self] in
                guard let self else { return }
                _ = try? await self.web.callAsyncJavaScript("await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))); return true", arguments: [:], in: nil, contentWorld: .defaultClient)
                guard generation == self.restoreGeneration, !self.readerOwnsPosition else { return }
                self.web.scrollView.setContentOffset(CGPoint(x: 0, y: -self.web.scrollView.adjustedContentInset.top), animated: false)
            }
            #endif
            canSave = true
            web.isHidden = false
            return
        }
        let interaction = interactionGeneration
        guard hasUsableNativeViewport else {
            pendingRestore = (saved, generation, interaction)
            canSave = false
            return
        }
        #if os(macOS)
        pendingRestore = (saved, generation, interaction)
        web.evaluateJavaScript(restoreScript(saved), in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated { self?.finishRestore(result, generation: generation, interaction: interaction) }
        }
        #else
        Task { [weak self] in
            guard let self, let s = await self.snapshot(), generation == self.restoreGeneration, interaction == self.interactionGeneration, !self.readerOwnsPosition else { return }
            // A summary, pending translation, or empty cache body is not evidence that the
            // saved full-article position is invalid. Leave ownership disabled until a later
            // apply supplies a scrollable document; never erase durable state on a timer.
            guard s.owner == self.documentOwner else { return }
            if s.viewport <= 0 || s.width <= 0 {
                self.retryRestoreAfterLayout(saved, generation: generation, interaction: interaction)
                return
            }
            if s.length == 0 || s.height <= s.viewport {
                self.web.isHidden = false
                self.canSave = false
                self.pendingRestore = nil
                self.restoreRetrying = false
                return
            }
            // Different language/revised body: block indices no longer identify the same text.
            let target = saved.isStale(forContentLength: s.length)
                ? saved.fraction * max(0, s.height - s.viewport)
                : saved.restoreOffset(blockTops: s.tops, contentHeight: s.height, viewportHeight: s.viewport)
            self.restoreApplyCount += 1
            self.trace("restore-apply-0", snapshot: s)
            _ = try? await self.web.evaluateJavaScript("window.scrollTo(0,\(target + self.headHeight));true", in: nil, contentWorld: .defaultClient)
            guard generation == self.restoreGeneration, interaction == self.interactionGeneration else { return }
            self.web.isHidden = false
            self.canSave = true
            self.pendingRestore = nil
            self.restoreRetrying = false
            self.restoreRetryCount = 0
        }
        #endif
    }

    #if os(macOS)
    /// Use the same DOM metrics as saving. Measuring and scrolling in one invocation
    /// prevents extra IPC and keeps the first visible frame at the restored position.
    private func restoreScript(_ saved: ReadingPosition) -> String {
        """
        (function () {
          const snapshot = \(ArticleHTML.positionScript);
          const [tops, height, viewport, length, , , , width, owner] = snapshot;
          if (owner !== '\(documentOwner)') return null;
          if (viewport <= 0 || width <= 0) return ["layout"];
          if (!length || height <= viewport) return ["short", snapshot];
          const limit = height - viewport;
          const oldLength = \(saved.contentLength), index = \(saved.blockIndex);
          const stale = oldLength > 0 && Math.abs(length - oldLength) / oldLength > \(ReadingPosition.maxContentDrift);
          const useBlock = !stale && tops.length === \(saved.blockCount) && index >= 0 && index < tops.length;
          const target = useBlock ? tops[index] + \(saved.blockOffset.isFinite ? saved.blockOffset : 0) : \(saved.fraction) * limit;
          window.scrollTo(0, Math.min(limit, Math.max(0, target)) + \(headHeight));
          return snapshot;
        })()
        """
    }

    private func finishRestore(_ result: Result<Any, any Error>, generation: Int, interaction: Int) {
        guard generation == restoreGeneration, interaction == interactionGeneration, !readerOwnsPosition else { return }
        guard case .success(let value) = result else {
            if let pending = pendingRestore {
                retryRestoreAfterLayout(pending.position, generation: generation, interaction: interaction)
            }
            return
        }
        if let marker = value as? [Any], marker.first as? String == "short" {
            web.isHidden = false
            canSave = false
            pendingRestore = nil
            restoreRetrying = false
            restoreRetryCount = 0
            return
        }
        guard let snapshot = Self.parse(value) else {
            if let pending = pendingRestore {
                retryRestoreAfterLayout(pending.position, generation: generation, interaction: interaction)
            }
            return
        }
        web.isHidden = false
        restoreApplyCount += 1
        trace("restore-apply-0", snapshot: snapshot)
        canSave = true
        pendingRestore = nil
        restoreRetrying = false
        restoreRetryCount = 0
    }
    #endif

    // MARK: In-article find

    func updateFind(_ request: ReaderFindRequest, onResult: @escaping (ReaderFindResult) -> Void) {
        findResult = onResult
        guard request != findRequest else { return }
        findRequest = request
        findGeneration += 1
        searchReadyContent()
    }

    func clearFind(session: UUID) {
        guard findRequest?.session == session else { return }
        findRequest = nil
        findResult = nil
        findGeneration += 1
        run("globalThis.myrssFind?.clear(); true")
    }

    func moveFind(_ request: ReaderFindRequest, by direction: Int) {
        guard findReady, findRequest == request else { return }
        performFind("return myrssFind.move(direction)", arguments: ["direction": direction])
    }

    private func findContentReady() {
        findReady = true
        searchReadyContent()
    }

    private func searchReadyContent() {
        guard findReady, let findRequest, findRequest.articleID == articleID else { return }
        performFind("return myrssFind.search(query)", arguments: ["query": findRequest.query])
    }

    private func revealPagedMatch(generation: Int) {
        guard generation == findGeneration else { return }
        cancelPageTurn()
        run("myrssFind.reveal(0, 0)")
    }

    private func performFind(_ script: String, arguments: [String: Any]) {
        let generation = findGeneration
        web.callAsyncJavaScript(
            "if (document.documentElement.dataset.readerOwner !== owner) return null; " + script,
            arguments: arguments.merging(["owner": documentOwner]) { _, owner in owner },
            in: nil, in: .defaultClient
        ) { [weak self] result in
            MainActor.assumeIsolated {
                guard let self, generation == self.findGeneration,
                      case .success(let value) = result, let counts = value as? [Int], counts.count == 2 else { return }
                self.findResult?(ReaderFindResult(current: counts[0], total: counts[1]))
                if counts[1] > 0 {
                    if self.readingMode == .paged {
                        self.revealPagedMatch(generation: generation)
                        return
                    }
                    self.readerBeganScrolling()
                    let findClearance = ReaderFindBar.height + 8
                    #if os(macOS)
                    // Revealing a match can itself bring back the compact header.
                    let top = ArticleReaderView.compactFindTopPadding + findClearance
                    let bottom = 0.0
                    #else
                    let top = self.scroll.reserve + ReaderFindBar.topPadding + findClearance
                    let bottom = self.web.scrollView.adjustedContentInset.bottom
                    #endif
                    self.run("myrssFind.reveal(\(top), \(bottom))")
                }
            }
        }
    }

    // MARK: Scrolling

    /// A pan owns the position from drag recognition through deceleration, including while an
    /// asynchronous DOM snapshot or disk lookup is outstanding. Offset comparisons cannot
    /// establish this: UIKit and DOM offsets differ by the reserved inset on iPhone.
    func readerBeganScrolling() {
        interactionGeneration += 1
        pendingRestore = nil
        restoreRetryCount = 0
        restoreRetrying = false
        readerOwnsPosition = true
        web.isHidden = false
        canSave = true
        trace("reader-owns-position")
    }

    #if os(iOS)
    @objc private func readerPanChanged(_ pan: UIPanGestureRecognizer) {
        if readingMode == .scroll, pan.state == .began { readerBeganScrolling() }
    }
    #endif

    private func observeScrolling() {
        #if os(iOS)
        offsetObservation = web.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
            MainActor.assumeIsolated {
                let top = scrollView.adjustedContentInset.top
                let maxOffset = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom + top
                self?.scrolled(scrollView.contentOffset.y + top, maxOffset > 0 ? maxOffset : nil)
            }
        }
        #else
        let controller = web.configuration.userContentController
        controller.addUserScript(WKUserScript(source: ReaderChromeTracker.reporterScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        controller.add(self, contentWorld: .defaultClient, name: "reader")
        #endif
    }

    private func scrolled(_ offset: Double, _ maxOffset: Double?) {
        guard readingMode == .scroll else { return }
        if let maxOffset, maxOffset > 0, offset.isFinite { progress = min(1, max(0, offset / maxOffset)) }
        scroll.offset = offset
        onScroll(offset, maxOffset)
        scheduleSave()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "readerPages" {
            guard readingMode == .paged, let event = message.body as? [String: Any],
                  event["owner"] as? String == documentOwner else { return }
            switch event["action"] as? String {
            case "layout": receivePages(event["value"])
            case "moved": receivePages(event["value"], moved: true)
            case "turn": if let direction = event["value"] as? Int { turnPage(direction) }
            case "chrome": onCenterTap()
            default: break
            }
            return
        }
        if message.name == "readerImage", let source = message.body as? String {
            onImage(source)
            return
        }
        guard let values = message.body as? [Double], values.count == 2 else { return }
        scrolled(values[0], values[1])
    }

    #if os(iOS)
    private func activeImageSource(completion: @escaping (String?) -> Void) {
        web.evaluateJavaScript("window.__myrssGetActiveImage && window.__myrssGetActiveImage()", in: nil, in: .defaultClient) { result in
            completion((try? result.get()) as? String)
        }
    }

    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        contextImageSource = nil
        activeImageSource { [weak self] source in
            guard let self, let source, ReaderImageActions.resolveSource(source) != nil else {
                completionHandler(UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { suggested in UIMenu(children: suggested) })
                return
            }
            self.contextImageSource = source
            completionHandler(self.imageContextMenu.configuration(source: source))
        }
    }

    func webView(_ webView: WKWebView, contextMenuWillPresentForElement elementInfo: WKContextMenuElementInfo) {
        if contextImageSource != nil { run("window.__myrssSuppressImageClick = true") }
    }

    func webView(_ webView: WKWebView, contextMenuForElement elementInfo: WKContextMenuElementInfo,
                 willCommitWithAnimator animator: UIContextMenuInteractionCommitAnimating) {
        guard let source = contextImageSource else { return }
        animator.addCompletion { [weak self] in self?.onImage(source) }
    }
    #endif

    /// Scene activation is deliberately observational: the live document already owns its position.
    func sceneChanged(active: Bool, background: Bool = false) {
        sceneActive = active
        trace(active ? "scene-active" : background ? "scene-background" : "scene-inactive")
        if background { flushPosition() }
        if active, let content = lastContent, templateReady, appearanceDark != content.dark {
            run(ArticleHTML.appearanceScript(dark: content.dark))
            appearanceDark = content.dark
            if readingMode == .paged { run("globalThis.myrssPages?.layout(); true") }
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        trace("process-terminated")
        guard let content = lastContent else { return }
        web.isHidden = true
        canSave = false
        readerOwnsPosition = false
        documentKey = nil
        templateReady = false
        loadedTemplate = nil
        queuedContent = nil
        apply(content, paneWidth: lastPaneWidth)
    }

    // MARK: Navigation and images

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        trace("navigation-finished")
        templateReady = true
        if let (content, paneWidth) = queuedContent {
            queuedContent = nil
            // A superseded apply may already have set this key before its template finished.
            documentKey = nil
            apply(content, paneWidth: paneWidth)
            return
        }
        // The header may have been measured while the template was still loading.
        guard documentKey != nil else {
            run(ArticleHTML.headHeightScript(headHeight))
            return
        }
        if readingMode == .paged {
            run(Self.installContentScripts + ";" + ReaderPaginationScript.install)
        } else {
            run(ArticleHTML.headHeightScript(headHeight) + ";" + Self.installContentScripts)
        }
        contentReady(generation: restoreGeneration, saved: pendingSaved ?? .known(nil))
        pendingSaved = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        // Article scripts stay blocked by the document CSP; JavaScript is enabled only so a framed player can run.
        preferences.allowsContentJavaScript = embedding
        #if os(iOS)
        preferences.preferredContentMode = embedding ? .desktop : .recommended
        #endif
        let decision = ArticleHTML.navigation(url: action.request.url,
            userActivated: action.navigationType == .linkActivated, initialDocument: initialDocument,
            mainFrame: action.targetFrame?.isMainFrame == true, embedding: embedding)
        trace("navigation-\(decision)")
        switch decision {
        case .allowInitialDocument:
            initialDocument = false
            return (.allow, preferences)
        case .allowEmbed: return (.allow, preferences)
        case .openInBrowser:
            if let url = action.request.url { open(url) }
            return (.cancel, preferences)
        case .cancel: return (.cancel, preferences)
        }
    }
}

#if os(iOS)
/// Keeps the scroll insets constant while the navigation bar hides and shows. The web view extends under
/// the bar and reserves a fixed top inset itself, so toggling the bar never changes the safe area,
/// shifts the content offset, or feeds back into the direction the chrome tracker sees.
/// A bottom content inset lets the last lines scroll clear of the home indicator.
final class ReaderWebView: WKWebView {
    private var appliedTopInset = 0.0
    var onInsetChange: ((Double) -> Void)?
    var paged = false {
        didSet {
            scrollView.isScrollEnabled = !paged
            scrollView.bounces = !paged
            scrollView.showsVerticalScrollIndicator = !paged
            scrollView.showsHorizontalScrollIndicator = !paged
            updateScrollInsets()
        }
    }

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        scrollView.contentInsetAdjustmentBehavior = .never
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateScrollInsets()
    }

    override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        updateScrollInsets()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateScrollInsets()
    }

    private var navigationBarHeight: CGFloat {
        var responder: UIResponder? = next
        while let current = responder {
            let navigation = (current as? UINavigationController) ?? (current as? UIViewController)?.navigationController
            if let navigation, !navigation.isNavigationBarHidden, navigation.navigationBar.frame.height > 0 {
                return navigation.navigationBar.frame.height
            }
            responder = current.next
        }
        return traitCollection.userInterfaceIdiom == .pad ? 50 : 44
    }

    private func updateScrollInsets() {
        guard let window, bounds.width > 0, bounds.height > 0 else { return }
        let viewport = convert(bounds, to: window)
        let barBottom = window.bounds.minY + window.safeAreaInsets.top + navigationBarHeight
        let safeBottom = window.bounds.maxY - window.safeAreaInsets.bottom
        let top = paged ? 0 : max(0, barBottom - viewport.minY)
        let bottom = paged ? 0 : max(0, viewport.maxY - safeBottom)
        let topChanged = top != appliedTopInset
        guard topChanged || bottom != scrollView.contentInset.bottom else { return }
        let atStart = scrollView.contentOffset.y <= -appliedTopInset
        appliedTopInset = top
        let insets = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        scrollView.contentInset = insets
        scrollView.verticalScrollIndicatorInsets = insets
        if topChanged {
            if atStart { scrollView.contentOffset.y = -top }
            onInsetChange?(top)
        }
    }
}
#endif

/// Await the last durable write while macOS holds normal application termination.
public enum ReaderPositionLifecycle {
    @MainActor public static func saveBeforeTermination() async {
        let host = ReaderWebHost.shared
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    Task { @MainActor in host.flushPosition(immediateSync: true) { continuation.resume() } }
                }
            }
            group.addTask { try? await Task.sleep(for: .seconds(1.5)) }
            await group.next()
            group.cancelAll()
        }
    }
}

#if os(iOS)
extension ReaderWebHost: WKUIDelegate {}
#endif
