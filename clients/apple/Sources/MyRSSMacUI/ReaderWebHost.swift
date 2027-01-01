import AppKit
import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import WebKit

struct ReaderWebContent: Equatable {
    var id: String
    var html: String
    var lead: String?
    var embed: VideoEmbed?
    var baseURL: URL?
    var fontSize: Double
    var theme: ReaderTheme

    func hasSameDocument(as other: Self) -> Bool {
        id == other.id && embed == other.embed
            && baseURL == other.baseURL && lead == other.lead && html == other.html
    }
}

private final class ReaderViewport: WKWebView {
    var didAttach: (() -> Void)?
    var widthChangeStarted: (() -> Void)?
    var widthChangeEnded: (() -> Void)?
    private(set) var changingWidth = false
    private let widthDebounce = ReaderPositionDebounce(delay: .milliseconds(180))

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            didAttach?()
        } else {
            widthDebounce.cancel()
            changingWidth = false
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changesWidth = window != nil && frame.width > 0 && newSize.width > 0 && newSize.width != frame.width
        if changesWidth && !changingWidth {
            changingWidth = true
            widthChangeStarted?()
        }
        super.setFrameSize(newSize)
        if changesWidth && !inLiveResize {
            // Split dividers can resize the viewport outside an NSWindow live resize.
            widthDebounce.schedule { [weak self] in
                if let self, !inLiveResize { finishWidthChange() }
            }
        }
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        finishWidthChange()
    }

    private func finishWidthChange() {
        guard changingWidth else { return }
        widthDebounce.cancel()
        changingWidth = false
        widthChangeEnded?()
    }
}

/// Save one DOM point around a resize without scanning blocks or reading layout during scroll.
private enum ReaderResizeAnchor {
    static let install = """
    (() => {
      let anchor;
      function cancel() { anchor = null; }
      for (const type of ['wheel', 'pointerdown', 'keydown']) {
        addEventListener(type, cancel, { capture: true, passive: true });
      }
      window.myrssResizeAnchor = {
        capture(owner) {
          cancel();
          const content = document.getElementById('content');
          const y = window.scrollY;
          if (!y || !content || document.documentElement.dataset.readerOwner !== owner) return;
          const x = document.documentElement.clientWidth / 2;
          for (const screenY of [16, 40, 80, 160]) {
            const element = document.elementFromPoint(x, screenY);
            if (!element || element === content || !content.contains(element)) continue;
            const caret = document.caretRangeFromPoint(x, screenY);
            const text = caret && element.contains(caret.startContainer) && caret.getBoundingClientRect();
            const range = text && text.height && text.top <= screenY && text.bottom >= screenY ? caret : null;
            const top = range ? text.top : element.getBoundingClientRect().top;
            anchor = { element, range, top, y, owner };
            break;
          }
        },
        restore() {
          const point = anchor;
          cancel();
          if (!point || !point.element.isConnected || point.y !== window.scrollY
              || point.owner !== document.documentElement.dataset.readerOwner) return;
          const rect = (point.range || point.element).getBoundingClientRect();
          window.scrollBy(0, rect.top - point.top);
        },
        cancel
      };
    })();
    """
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
final class ReaderWebHost: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    static let shared = ReaderWebHost()

    let web: WKWebView
    let scroll = ReaderScrollState()
    let toc = ReaderTOCState()
    var client: APIClient? { didSet { imageHandler.client = client } }
    /// Registered on the configuration before the web view exists: WebKit copies the configuration at creation.
    private let imageHandler = ImageSchemeHandler()
    var open: (URL) -> Void = { _ in }
    var openVideo: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var onScroll: (Double, Double?) -> Void = { _, _ in }
    var onImage: (ReaderImageGallery) -> Void = { _ in }
    var onPositionSaved: ((String, ReadingPosition) -> Void)?
    var onPositionFlush: ((String, ReadingPosition) async -> Void)?
    var positions: ReadingPositionStore? = ReadingPositionStore.standard()

    private(set) var documentMutationCount = 0
    private(set) var restoreApplyCount = 0
    private var initialDocument = true
    private var embed: VideoEmbed?
    private var templateReady = false
    private var loadedTemplate: String?
    private var appliedContent: ReaderWebContent?
    private var articleID: String?
    private var documentOwner = UUID().uuidString
    private(set) var headHeight = 0.0
    private var canSave = false
    private let positionDebounce = ReaderPositionDebounce()
    private var restoreGeneration = 0
    private var readerOwnsPosition = false
    private var interactionGeneration = 0
    private var activeNavigation: WKNavigation?
    private var sceneActive = true
    private var appliedTheme: ReaderTheme?
    private var appliedSize: Double?
    private var lastContent: ReaderWebContent?
    private var queuedContent: (ReaderWebContent, Double?)?
    private var findRequest: ReaderFindRequest?
    private var findResult: ((ReaderFindResult) -> Void)?
    private var findReady = false
    private var findGeneration = 0
    private var pendingRestore: (position: ReadingPosition, generation: Int, interaction: Int)?
    private var restoreRetryCount = 0
    private var restoreRetrying = false
    private var restoreInFlight = false
    private var lastMaxOffset: Double?

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(imageHandler, forURLScheme: "myrss-image")
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.userContentController.addUserScript(WKUserScript(source: ArticleHTML.readerContentScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.addUserScript(WKUserScript(source: ArticleHTML.selectionScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.addUserScript(WKUserScript(source: ReaderFindScript.install,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.addUserScript(WKUserScript(source: ReaderResizeAnchor.install,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.userContentController.addUserScript(WKUserScript(source: ReaderTOC.installScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        configuration.websiteDataStore = .nonPersistent()
        let view = ReaderViewport(frame: .zero, configuration: configuration)
        web = view
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = false
        view.postsFrameChangedNotifications = true
        view.didAttach = { [weak self] in self?.viewportDidResize() }
        view.widthChangeStarted = { [weak self] in
            guard let self, canSave, !web.isHidden else { return }
            run("window.myrssResizeAnchor?.capture('\(documentOwner)'); true")
        }
        view.widthChangeEnded = { [weak self] in self?.run("window.myrssResizeAnchor?.restore(); true") }
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: view, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.viewportDidResize() }
        }
        observeScrolling()
        configuration.userContentController.add(self, contentWorld: .defaultClient, name: "readerImage")
        configuration.userContentController.add(self, contentWorld: .defaultClient, name: "readerTOC")
    }

    /// Start the web content process and load the stylesheet before the first article is opened.
    func warmUp(dark: Bool, fontSize: Double = 17) {
        if let positions { Task(priority: .utility) { await positions.warmUp() } }
        guard loadedTemplate == nil else { return }
        appliedTheme = dark ? .charcoal : .original
        appliedSize = fontSize
        load(template: template(embed: nil),
             document: ArticleHTML.document(body: "", fontSize: fontSize, dark: dark,
                                            topInset: headHeight, fillsPane: true))
    }

    // MARK: Content


    func setHeadHeight(_ height: Double) {
        guard height.isFinite, abs(height - headHeight) >= 0.5 else { return }
        headHeight = height
        scroll.headerHeight = height
        if templateReady {
            run(ArticleHTML.headHeightScript(height, adjustScroll: (web as? ReaderViewport)?.changingWidth != true))
        }
        viewportDidResize()
    }

    func apply(_ content: ReaderWebContent, paneWidth: Double? = nil) {
        if lastContent?.theme != content.theme { trace("appearance-request-\(content.theme.isDark ? "dark" : "light")") }
        lastContent = content
        if let findRequest, findRequest.articleID != content.id {
            clearFind(session: findRequest.session)
        }
        // Never overlap native about:blank navigations. A warm-up's delayed policy callback can
        // otherwise consume the next load's one-shot initialDocument permission and cancel it.
        // Keep only the latest article/revalidation until the current template has finished.
        if loadedTemplate != nil, !templateReady {
            queuedContent = (content, paneWidth)
            trace("queue-content")
            return
        }
        embed = content.embed
        if templateReady, appliedSize != content.fontSize {
            run(ArticleHTML.fontSizeScript(content.fontSize))
            appliedSize = content.fontSize
        }
        if sceneActive, templateReady, appliedTheme != content.theme {
            run(ArticleHTML.appearanceScript(theme: content.theme))
            appliedTheme = content.theme
        }
        if let appliedContent, content.hasSameDocument(as: appliedContent) { return }
        trace("apply-before")
        flushPosition()
        // Keep the scroll offset only when the reader already owns it. If the previous apply of this article has not
        // finished restoring yet (cached body, then the revalidated body), a "refresh" would mark the offset 0 as the
        // reader's own and overwrite the saved position, so that case is a fresh open that restores again.
        let refresh = articleID == content.id && templateReady && (canSave || readerOwnsPosition)
        if articleID != content.id {
            toc.reset()
            lastMaxOffset = nil
        }
        readerOwnsPosition = false
        appliedContent = content
        findReady = false
        findGeneration += 1
        articleID = content.id
        canSave = false
        restoreGeneration += 1
        pendingRestore = nil
        restoreRetryCount = 0
        restoreRetrying = false
        restoreInFlight = false
        documentOwner = UUID().uuidString
        let width = paneWidth ?? (web.bounds.width > 0
            ? ReaderLayout(viewportWidth: web.bounds.width, fontSize: content.fontSize, fillsPane: true).width
            : Double(ImageVariants.precacheWidth) / 2)
        let final = ImageVariants.finalWidth(paneWidth: width)
        let body = ArticleHTML.proxyImages(in: ArticleHTML.readerBody(html: content.html), baseURL: content.baseURL,
                                           placeholderWidth: ImageVariants.placeholderWidth, finalWidth: final)
        let wanted = template(embed: content.embed)
        let saved = refresh ? .known(nil) : savedPosition(for: content.id)
        let canSwap = templateReady && loadedTemplate == wanted && content.embed == nil
        if !refresh, !(canSwap && saved.canStartAtTop) { web.isHidden = true }
        if canSwap {
            documentMutationCount += 1
            trace("swap-document")
            let keepDOMScroll = refresh
            var script = "globalThis.myrssFind?.clear();document.documentElement.setAttribute('data-reader-owner','\(documentOwner)');"
                + ArticleHTML.swapScript(bodyHTML: body, lead: content.lead, headHeight: headHeight, keepScroll: keepDOMScroll)
                + ";" + Self.installContentScripts
            let generation = restoreGeneration
            let interaction = interactionGeneration
            let inlineRestore: Bool
            if case .known(let position?) = saved, position.isWorthRestoring {
                let interaction = interactionGeneration
                if hasUsableNativeViewport {
                    inlineRestore = true
                    pendingRestore = (position, generation, interaction)
                    restoreInFlight = true
                    script += ";" + restoreScript(position)
                } else {
                    inlineRestore = false
                    pendingRestore = (position, generation, interaction)
                }
            } else {
                inlineRestore = false
            }
            web.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
                MainActor.assumeIsolated {
                    guard let self, generation == self.restoreGeneration else { return }
                    if inlineRestore {
                        self.finishRestore(result, generation: generation, interaction: interaction)
                        self.findContentReady()
                        return
                    }
                    self.contentReady(generation: generation, saved: saved, keepScroll: refresh)
                }
            }
        } else {
            pendingSaved = saved
            appliedTheme = content.theme
            appliedSize = content.fontSize
            load(template: wanted, document: ArticleHTML.document(body: body, fontSize: content.fontSize, theme: content.theme,
                                                                    lead: content.lead, embed: content.embed, topInset: headHeight,
                                                                    fillsPane: true))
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
        let scripts = ArticleHTML.imageUpgradeScript + ";" + ReaderImageInteraction.install + ";window.myrssTOC?.report(true)"
        return scripts
    }
    private var pendingSaved: SavedPosition?

    private func template(embed: VideoEmbed?) -> String {
        embed?.url.absoluteString ?? ""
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
        defer { findContentReady() }
        if keepScroll || readerOwnsPosition { canSave = true; return }
        lastMaxOffset = nil
        scroll.offset = 0
        toc.updateScroll(offset: 0, maxOffset: nil)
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

    var hasUsableNativeViewport: Bool {
        web.window != nil && web.bounds.width > 0 && web.bounds.height > 0
    }

    func viewportDidResize() {
        guard !restoreRetrying else { return }
        attemptPendingRestore()
    }

    private func attemptPendingRestore() {
        guard !restoreInFlight, let pending = pendingRestore, hasUsableNativeViewport,
              pending.generation == restoreGeneration, pending.interaction == interactionGeneration else { return }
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
            self.restoreRetrying = false
            self.attemptPendingRestore()
        }
    }

    // MARK: Reading position

    private struct Snapshot {
        var tops: [Double]; var height: Double; var viewport: Double; var length: Int
        var y: Double; var first: Int; var offset: Double; var width: Double; var owner: String; var images: Int; var pendingImages: Int
    }


    /// Opt-in local metrics only: no HTML, URLs, article text or credentials.
    private func trace(_ event: String, snapshot: Snapshot? = nil, id: String? = nil) {
        #if DEBUG
        guard let path = ProcessInfo.processInfo.environment["MYRSS_POSITION_TRACE"], path.hasPrefix("/") else { return }
        var row: [String: Any] = ["event": event, "id": id ?? articleID ?? "", "generation": restoreGeneration,
                                   "canSave": canSave, "interaction": interactionGeneration, "readerOwnsPosition": readerOwnsPosition, "time": Date().timeIntervalSince1970]
        row["hostOwner"] = documentOwner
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

    /// Save where the reader is now. The script is queued before any later body swap, so it sees this article.
    func flushPosition(immediateSync: Bool = false, completion: (@MainActor () -> Void)? = nil) {
        trace("flush-request")
        positionDebounce.cancel()
        guard canSave, hasUsableNativeViewport, let id = articleID, let store = positions else { completion?(); return }
        let owner = documentOwner
        // The result may arrive after apply advances the host. Match the DOM's owner at
        // evaluation time, not the host's current id/generation at callback time.
        web.evaluateJavaScript(ArticleHTML.positionScript, in: nil, in: .defaultClient) { result in
            // SwiftUI detaches the shared view between readers. WebKit can still return text
            // and scrollY with a zero viewport then, which does not describe the visible
            // article layout.
            guard MainActor.assumeIsolated({ self.hasUsableNativeViewport }),
                  case .success(let value) = result, let snapshot = Self.parse(value),
                  snapshot.length > 0, snapshot.height > 0, snapshot.viewport > 0, snapshot.width > 0, snapshot.owner == owner else { MainActor.assumeIsolated { completion?() }; return }
            let position = MainActor.assumeIsolated { self.trace("save", snapshot: snapshot, id: id); return self.position(from: snapshot) }
            Task {
                await store.save(position, for: id)
                await MainActor.run {
                    if immediateSync {
                        Task { @MainActor in
                            await self.onPositionFlush?(id, position)
                            completion?()
                        }
                    } else {
                        self.onPositionSaved?(id, position)
                        completion?()
                    }
                }
            }
        }
    }

    private func scheduleSave() {
        guard canSave else { return }
        positionDebounce.schedule { [weak self] in self?.flushPosition() }
    }

    private func restore(_ saved: ReadingPosition?, generation: Int) {
        guard generation == restoreGeneration, !readerOwnsPosition, !restoreInFlight else { return }
        guard let saved, saved.isWorthRestoring else {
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
        pendingRestore = (saved, generation, interaction)
        restoreInFlight = true
        web.evaluateJavaScript(restoreScript(saved), in: nil, in: .defaultClient) { [weak self] result in
            MainActor.assumeIsolated { self?.finishRestore(result, generation: generation, interaction: interaction) }
        }
    }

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
          if (\(saved.isAtBottom)) {
            window.scrollTo(0, document.documentElement.scrollHeight);
            return snapshot;
          }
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
        restoreInFlight = false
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
                    self.readerBeganScrolling()
                    let findClearance = ReaderFindBarLayout.height + 8
                    // Revealing a match can itself bring back the compact header.
                    let top = ArticleReaderView.compactFindTopPadding + findClearance
                    let bottom = 0.0
                    self.run("myrssFind.reveal(\(top), \(bottom))")
                }
            }
        }
    }

    // MARK: Scrolling

    /// Transfer scroll ownership to the reader immediately, canceling any pending restore
    /// or resize anchor even while an asynchronous DOM restore or disk lookup is in flight.
    /// Tracking ownership explicitly avoids relying on scroll-offset comparisons during layout.
    func readerBeganScrolling() {
        if (web as? ReaderViewport)?.changingWidth == true { run("window.myrssResizeAnchor?.cancel(); true") }
        interactionGeneration += 1
        pendingRestore = nil
        restoreRetryCount = 0
        restoreRetrying = false
        restoreInFlight = false
        readerOwnsPosition = true
        web.isHidden = false
        canSave = true
        trace("reader-owns-position")
    }


    private func observeScrolling() {
        let controller = web.configuration.userContentController
        controller.addUserScript(WKUserScript(source: ReaderChromeTracker.reporterScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        controller.add(self, contentWorld: .defaultClient, name: "reader")
    }

    private func scrolled(_ offset: Double, _ maxOffset: Double?) {
        lastMaxOffset = maxOffset
        scroll.offset = offset
        toc.updateScroll(offset: offset, maxOffset: maxOffset)
        onScroll(offset, maxOffset)
        scheduleSave()
    }

    func scrollToTOCItem(_ item: ReaderTOCItem, clearance: Double, animated: Bool) {
        readerBeganScrolling()
        let owner = documentOwner
        web.callAsyncJavaScript(
            "return window.myrssTOC?.scrollTo(index, clearance, smooth, owner, fallbackTop) ?? false",
            arguments: [
                "index": item.index,
                "clearance": clearance,
                "smooth": animated,
                "owner": owner,
                "fallbackTop": item.top,
            ],
            in: nil, in: .defaultClient
        ) { _ in }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "readerImage", message.frameInfo.isMainFrame,
           let body = message.body as? [String: Any], let gallery = ReaderImageGallery(message: body) {
            onImage(gallery)
            return
        }
        if message.name == "readerTOC" {
            if let items = ReaderTOC.parse(message: message.body, expectedOwner: documentOwner) {
                toc.update(items: items, scrollOffset: scroll.offset, maxScrollOffset: lastMaxOffset)
            }
            return
        }
        guard let values = message.body as? [Double], values.count == 2 else { return }
        scrolled(values[0], values[1])
    }


    /// Scene activation is deliberately observational: the live document already owns its position.
    func sceneChanged(active: Bool, background: Bool = false) {
        sceneActive = active
        trace(active ? "scene-active" : background ? "scene-background" : "scene-inactive")
        if background { flushPosition() }
        if active, let content = lastContent, templateReady, appliedTheme != content.theme {
            run(ArticleHTML.appearanceScript(theme: content.theme))
            appliedTheme = content.theme
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        trace("process-terminated")
        guard let content = lastContent else { return }
        web.isHidden = true
        canSave = false
        readerOwnsPosition = false
        appliedContent = nil
        templateReady = false
        loadedTemplate = nil
        queuedContent = nil
        apply(content)
    }

    // MARK: Navigation and images

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === activeNavigation else { return }
        trace("navigation-finished")
        templateReady = true
        if let (content, paneWidth) = queuedContent {
            queuedContent = nil
            // A superseded apply may already have set this key before its template finished.
            appliedContent = nil
            apply(content, paneWidth: paneWidth)
            return
        }
        // The header may have been measured while the template was still loading.
        guard appliedContent != nil else {
            run(ArticleHTML.headHeightScript(headHeight))
            return
        }
        run(ArticleHTML.headHeightScript(headHeight) + ";" + Self.installContentScripts)
        contentReady(generation: restoreGeneration, saved: pendingSaved ?? .known(nil))
        pendingSaved = nil
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, let requestedURL = action.request.url,
           let url = ArticleHTML.videoPopupURL(requestedURL, userActivated: action.navigationType == .linkActivated,
                                              playerFrameURL: playerFrameURL(for: action), embed: embed) {
            openVideo(url)
        }
        return nil
    }

    private func playerFrameURL(for action: WKNavigationAction) -> URL? {
        action.sourceFrame.isMainFrame ? nil : action.sourceFrame.request.url
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        // Article scripts stay blocked by the document CSP; JavaScript is enabled only so a framed player can run.
        preferences.allowsContentJavaScript = embed != nil
        let decision = ArticleHTML.navigation(url: action.request.url,
            userActivated: action.navigationType == .linkActivated, initialDocument: initialDocument,
            mainFrame: action.targetFrame?.isMainFrame == true, embedding: embed != nil,
            newWindow: action.targetFrame == nil, playerFrameURL: playerFrameURL(for: action), embed: embed)
        trace("navigation-\(decision)")
        switch decision {
        case .allowInitialDocument:
            initialDocument = false
            return (.allow, preferences)
        case .allowEmbed, .allowVideoPopup: return (.allow, preferences)
        case .openVideoExternally(let url):
            openVideo(url)
            return (.cancel, preferences)
        case .openInBrowser:
            if let url = action.request.url { open(url) }
            return (.cancel, preferences)
        case .cancel: return (.cancel, preferences)
        }
    }
}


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
