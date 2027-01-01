import MyRSSKit
import MyRSSSharedUI
import SwiftUI
import UIKit
import WebKit

struct ReaderWebContent: Equatable {
    var id: String
    var html: String
    var lead: String?
    var embed: VideoEmbed?
    var baseURL: URL?
    var fontSize: Double
    var theme: ReaderTheme
}

/// Serves `myrss-image://proxy?url=<source>` through the authenticated client.
@MainActor
final class ImageSchemeHandler: NSObject, WKURLSchemeHandler {
    var client: APIClient?
    var didServe: ((String, Data) -> Void)?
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
                self?.didServe?(source, data)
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
    let recovery = ReaderDocumentRecovery()
    var client: APIClient? {
        didSet {
            if oldValue !== client { transitionImages.removeAllObjects() }
            imageHandler.client = client
        }
    }
    /// Registered on the configuration before the web view exists: WebKit copies the configuration at creation.
    private let imageHandler = ImageSchemeHandler()
    var open: (URL) -> Void = { _ in }
    var onScroll: (Double, Double?) -> Void = { _, _ in }
    var onImageFeedback: (String) -> Void = { _ in }
    var onPositionSaved: ((String, ReadingPosition) -> Void)?
    var onPositionFlush: ((String, ReadingPosition) async -> Void)?
    var positions: ReadingPositionStore? = ReadingPositionStore.standard()

    private(set) var documentMutationCount = 0
    private(set) var restoreApplyCount = 0
    private var initialDocument = true
    private var embed: VideoEmbed?
    private var templateReady = false
    private var loadedTemplate: String?
    private var documentKey: String?
    private var articleID: String?
    private var documentOwner = UUID().uuidString
    private(set) var headHeight = 0.0
    private var canSave = false
    private let positionDebounce = ReaderPositionDebounce()
    private var restoreGeneration = 0
    private var readerOwnsPosition = false
    private var interactionGeneration = 0
    private var activeNavigation: WKNavigation?
    private var documentLoadDeadline: Task<Void, Never>?
    private var presentation: ObjectIdentifier?
    private var sceneActive = true
    private var appliedTheme: ReaderTheme?
    private var appliedSize: Double?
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
    private var contextImageSource: String?
    private let transitionImages = NSCache<NSString, NSData>()
    private var lightbox: ImageZoomController?
    private let imageContextMenu = ReaderImageContextMenu()
    private var offsetObservation: NSKeyValueObservation?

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
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        let view = ReaderWebView(frame: .zero, configuration: configuration)
        web = view
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        imageContextMenu.attach(to: view, contentController: configuration.userContentController)
        imageContextMenu.client = { [weak self] in self?.client }
        imageContextMenu.feedback = { [weak self] in self?.onImageFeedback($0) }
        imageContextMenu.zoom = { [weak self] in self?.showImage($0) }
        transitionImages.totalCostLimit = 24 * 1024 * 1024
        transitionImages.countLimit = 32
        imageHandler.didServe = { [weak self] source, data in
            self?.transitionImages.setObject(data as NSData, forKey: source as NSString, cost: data.count)
        }
        view.allowsBackForwardNavigationGestures = false
        observeScrolling()
        configuration.userContentController.add(self, contentWorld: .defaultClient, name: "readerImage")
        view.scrollView.panGestureRecognizer.addTarget(self, action: #selector(readerPanChanged(_:)))
        view.onInsetChange = { [weak self] in self?.scroll.reserve = $0 }
    }

    /// Start the web content process and load the stylesheet before the first article is opened.
    func warmUp(dark: Bool, fontSize: Double = 17) {
        if let positions { Task(priority: .utility) { await positions.warmUp() } }
        guard loadedTemplate == nil else { return }
        appliedTheme = dark ? .charcoal : .original
        appliedSize = fontSize
        load(template: template(embed: nil),
             document: ArticleHTML.document(body: "", fontSize: fontSize, dark: dark, topInset: headHeight))
    }

    // MARK: Content

    /// A new representable can adopt the same document after returning from the list.
    /// UIKit may clamp its retained offset during reparenting, so matching HTML is
    /// not evidence that this presentation has restored its reading position.
    func beginPresentation(in container: UIView) {
        lightbox?.zoomView.cancel()
        presentation = ObjectIdentifier(container)
        recovery.reset()
        trace("begin-presentation")
        flushPosition()
        canSave = false
        readerOwnsPosition = false
        restoreGeneration += 1
        documentKey = nil
    }

    func endPresentation(in container: UIView) {
        guard presentation == ObjectIdentifier(container) else { return }
        lightbox?.zoomView.cancel()
        presentation = nil
    }

    func ownsPresentation(in container: UIView) -> Bool {
        presentation == ObjectIdentifier(container)
    }

    func showsDocumentRetry(for id: String) -> Bool {
        recovery.showsRetry && lastContent?.id == id
    }

    func retryDocument(for id: String) {
        guard presentation != nil, let content = lastContent, content.id == id else { return }
        recovery.reset()
        apply(content, paneWidth: lastPaneWidth)
    }

    func setHeadHeight(_ height: Double) {
        guard height.isFinite, abs(height - headHeight) >= 0.5 else { return }
        headHeight = height
        scroll.headerHeight = height
        if templateReady { run(ArticleHTML.headHeightScript(height)) }
        viewportDidResize()
    }

    func apply(_ content: ReaderWebContent, paneWidth: Double) {
        if lastContent?.theme != content.theme { trace("appearance-request-\(content.theme.isDark ? "dark" : "light")") }
        if lastContent != content { recovery.reset() }
        lastContent = content
        if let findRequest, findRequest.articleID != content.id {
            clearFind(session: findRequest.session)
        }
        lastPaneWidth = paneWidth
        if recovery.needsReload { recoverDocumentIfPossible(); return }
        // Never overlap native about:blank navigations. A warm-up's delayed policy callback can
        // otherwise consume the next load's one-shot initialDocument permission and cancel it.
        // Keep only the latest article/revalidation until the current template has finished.
        if loadedTemplate != nil, !templateReady {
            queuedContent = (content, paneWidth)
            trace("queue-content")
            return
        }
        embed = content.embed
        let key = [content.id, String(content.html.count), String(content.html.hashValue),
                   content.lead ?? "", content.embed?.url.absoluteString ?? "",
                   content.embed?.sourceURL.absoluteString ?? "", content.baseURL?.absoluteString ?? ""].joined(separator: "|")
        if templateReady, appliedSize != content.fontSize {
            run(ArticleHTML.fontSizeScript(content.fontSize))
            appliedSize = content.fontSize
        }
        if sceneActive, templateReady, appliedTheme != content.theme {
            run(ArticleHTML.appearanceScript(theme: content.theme))
            appliedTheme = content.theme
        }
        guard key != documentKey else { return }
        trace("apply-before")
        flushPosition()
        // Keep the scroll offset only when the reader already owns it. If the previous apply of this article has not
        // finished restoring yet (cached body, then the revalidated body), a "refresh" would mark the offset 0 as the
        // reader's own and overwrite the saved position, so that case is a fresh open that restores again.
        let refresh = articleID == content.id && templateReady && (canSave || readerOwnsPosition)
        readerOwnsPosition = false
        documentKey = key
        findReady = false
        findGeneration += 1
        articleID = content.id
        canSave = false
        restoreGeneration += 1
        pendingRestore = nil
        restoreRetryCount = 0
        restoreRetrying = false
        if articleID != lightbox?.zoomView.articleID { lightbox?.zoomView.cancel() }
        documentOwner = UUID().uuidString
        let final = ImageVariants.finalWidth(paneWidth: paneWidth)
        let body = ArticleHTML.proxyImages(in: ArticleHTML.readerBody(html: content.html), baseURL: content.baseURL,
                                           placeholderWidth: ImageVariants.placeholderWidth, finalWidth: final)
        let wanted = template(embed: content.embed)
        let saved = refresh ? .known(nil) : savedPosition(for: content.id)
        let canSwap = templateReady && loadedTemplate == wanted && content.embed == nil
        if !refresh { web.isHidden = true }
        if canSwap {
            documentMutationCount += 1
            trace("swap-document")
            // UIKit owns the inset-aware reset below. A DOM scrollTo queued here can arrive
            // after that reset and move the first paragraph back underneath the native header.
            let keepDOMScroll = true
            let script = "globalThis.myrssFind?.clear();document.documentElement.setAttribute('data-reader-owner','\(documentOwner)');"
                + ArticleHTML.swapScript(bodyHTML: body, lead: content.lead, headHeight: headHeight, keepScroll: keepDOMScroll)
                + ";" + Self.installContentScripts
            let generation = restoreGeneration
            startDocumentLoadDeadline()
            web.evaluateJavaScript(script, in: nil, in: .defaultClient) { [weak self] result in
                MainActor.assumeIsolated {
                    guard let self, generation == self.restoreGeneration else { return }
                    if case .failure(let error) = result {
                        // The termination delegate invalidates this document. The deadline
                        // remains armed in case WebKit only reports the JavaScript failure.
                        let nsError = error as NSError
                        if nsError.domain == WKError.errorDomain,
                           nsError.code == WKError.webContentProcessTerminated.rawValue { return }
                        self.documentFailed()
                        return
                    }
                    self.documentLoadDeadline?.cancel()
                    self.contentReady(generation: generation, saved: saved, keepScroll: refresh)
                }
            }
        } else {
            pendingSaved = saved
            appliedTheme = content.theme
            appliedSize = content.fontSize
            load(template: wanted, document: ArticleHTML.document(body: body, fontSize: content.fontSize, theme: content.theme,
                                                                    lead: content.lead, embed: content.embed, topInset: headHeight))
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
        return scripts + ReaderImageInteraction.normalizeImageLinks + ReaderImageInteraction.useNativeImageMenus + ReaderImageTap.install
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
        startDocumentLoadDeadline()
    }

    private func startDocumentLoadDeadline() {
        documentLoadDeadline?.cancel()
        documentLoadDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.documentFailed()
        }
    }

    private func run(_ script: String) {
        web.evaluateJavaScript(script, in: nil, in: .defaultClient) { _ in }
    }

    private func contentReady(generation: Int, saved: SavedPosition, keepScroll: Bool = false) {
        guard generation == restoreGeneration else { return }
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

    private var hasUsableNativeViewport: Bool {
        web.window != nil && web.bounds.width > 0 && web.bounds.height > 0
    }

    func viewportDidResize() {
        attemptPendingRestore(resetRetries: !restoreRetrying)
    }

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

    private func snapshot() async -> Snapshot? {
        guard let value = try? await web.evaluateJavaScript(ArticleHTML.positionScript, in: nil, contentWorld: .defaultClient) else { return nil }
        let parsed = Self.parse(value)
        trace("snapshot", snapshot: parsed)
        return parsed
    }

    /// Opt-in local metrics only: no HTML, URLs, article text or credentials.
    private func trace(_ event: String, snapshot: Snapshot? = nil, id: String? = nil) {
        #if DEBUG
        guard let path = ProcessInfo.processInfo.environment["MYRSS_POSITION_TRACE"], path.hasPrefix("/") else { return }
        var row: [String: Any] = ["event": event, "id": id ?? articleID ?? "", "generation": restoreGeneration,
                                   "canSave": canSave, "interaction": interactionGeneration, "readerOwnsPosition": readerOwnsPosition, "time": Date().timeIntervalSince1970]
        row["hostOwner"] = documentOwner
        row["nativeWidth"] = web.bounds.width; row["nativeHeight"] = web.bounds.height
        row["hidden"] = web.isHidden; row["alpha"] = web.alpha
        row["mounted"] = web.window != nil; row["nativeY"] = web.scrollView.contentOffset.y
        row["nativeContentHeight"] = web.scrollView.contentSize.height
        row["nativeInsetTop"] = web.scrollView.adjustedContentInset.top
        row["nativeInsetBottom"] = web.scrollView.adjustedContentInset.bottom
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
            // and scrollY with a stale positive viewport then, which does not describe the
            // visible article layout.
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
        guard generation == restoreGeneration, !readerOwnsPosition else { return }
        guard let saved, saved.isWorthRestoring else {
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
                    let top = self.scroll.reserve + ArticleReaderView.findTopPadding + findClearance
                    let bottom = self.web.scrollView.adjustedContentInset.bottom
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

    @objc private func readerPanChanged(_ pan: UIPanGestureRecognizer) {
        if pan.state == .began { readerBeganScrolling() }
    }

    private func observeScrolling() {
        offsetObservation = web.scrollView.observe(\.contentOffset, options: [.new]) { [weak self] scrollView, _ in
            MainActor.assumeIsolated {
                let top = scrollView.adjustedContentInset.top
                let maxOffset = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom + top
                self?.scrolled(scrollView.contentOffset.y + top, maxOffset > 0 ? maxOffset : nil)
            }
        }
    }

    private func scrolled(_ offset: Double, _ maxOffset: Double?) {
        scroll.offset = offset
        onScroll(offset, maxOffset)
        scheduleSave()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "readerImage", message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any], let source = body["source"] as? String,
              body["owner"] as? String == documentOwner else { return }
        showImage(source, tap: ReaderImageTap(body), gallery: ReaderImageGallery(message: body))
    }

    private func showImage(_ source: String, tap: ReaderImageTap? = nil, gallery: ReaderImageGallery? = nil) {
        guard lightbox == nil, presentation != nil, let articleID,
              let window = web.window, let presenter = ReaderImageActions.topPresenter(in: window),
              let presenterView = presenter.viewIfLoaded, web.isDescendant(of: presenterView),
              let resolved = ReaderImageActions.resolveSource(source) else { return }
        let painted = tap?.paintedSource.flatMap(ReaderImageActions.resolveSource)
        let variant = painted?.fallbackVariantSource ?? resolved.fallbackVariantSource
        let paintedKey = painted.map { $0.fallbackVariantSource ?? $0.canonicalSource }
        let data = transitionImages.object(forKey: (paintedKey ?? variant ?? resolved.canonicalSource) as NSString)
        let preview = data.flatMap { UIImage(data: $0 as Data) }
        let geometry = tap.flatMap { imageGeometry($0, in: window) }
        let owner = documentOwner
        let theme = lastContent?.theme ?? appliedTheme ?? .original
        let overlay = ImageZoomView(articleID: articleID, source: resolved.canonicalSource, variant: variant,
                                    client: client, preview: preview, imageSize: tap?.imageSize, theme: theme, gallery: gallery)
        let controller = ImageZoomController(zoomView: overlay)
        lightbox = controller
        overlay.onClose = { [weak self, weak controller] in
            guard let self, let controller, self.lightbox === controller else { return }
            guard let presentingController = controller.presentingViewController else {
                self.lightbox = nil
                return
            }
            // Dismiss from above the viewer so its share sheet goes with it.
            presentingController.dismiss(animated: false) { [weak self, weak controller] in
                guard let self, let controller, self.lightbox === controller else { return }
                self.lightbox = nil
            }
        }
        overlay.resolveDestination = { [weak self, weak window] complete in
            guard let self, let window, let token = tap?.token,
                  self.documentOwner == owner, self.web.window === window else { complete(nil); return }
            self.web.callAsyncJavaScript(
                "return window.__myrssMeasureTappedImage?.(token);", arguments: ["token": token],
                in: nil, in: .defaultClient
            ) { [weak self, weak window] result in
                guard let self, let window, self.documentOwner == owner, self.web.window === window,
                      let body = (try? result.get()) as? [String: Any], let tap = ReaderImageTap(body) else {
                    complete(nil)
                    return
                }
                complete(self.imageGeometry(tap, in: window))
            }
        }

        // WebKit can paint formats that UIImage cannot decode. Capture the painted IMG
        // when its entire box is available, with a bounded wait in the overlay.
        presenter.present(controller, animated: false) { [weak self, weak controller] in
            guard let self, let controller, self.lightbox === controller,
                  controller.presentingViewController != nil, !controller.isBeingDismissed else { return }
            let overlay = controller.zoomView
            guard preview == nil, let geometry, geometry.clip.contains(geometry.image) else {
                overlay.start(from: geometry, awaitingSnapshot: false)
                return
            }
            guard overlay.start(from: geometry, awaitingSnapshot: true) else { return }
            let config = WKSnapshotConfiguration()
            config.rect = web.convert(geometry.image, from: window)
            let offset = web.scrollView.contentOffset
            web.takeSnapshot(with: config) { [weak self, weak overlay] image, _ in
                guard let self, self.documentOwner == owner, self.web.scrollView.contentOffset == offset else { return }
                overlay?.useSnapshot(image, source: geometry)
            }
        }
        if controller.presentingViewController == nil {
            overlay.cancel()
        }
    }

    private func imageGeometry(_ tap: ReaderImageTap, in window: UIWindow) -> ImageZoomSource? {
        let scroll = web.scrollView
        guard !web.isHidden, tap.imageSize != nil,
              let local = ReaderImageTransitionGeometry.webViewRect(
                imageRect: tap.rect, visualPageOrigin: tap.visualPageOrigin, visualOffset: tap.visualOffset,
                contentOffset: scroll.contentOffset, scale: scroll.zoomScale
              ) else { return nil }
        let image = web.convert(local, to: window)
        let viewport = web.convert(web.bounds.inset(by: scroll.adjustedContentInset), to: window)
        guard let clip = ReaderImageTransitionGeometry.visibleClip(for: image, in: viewport, window: window.bounds)
        else { return nil }
        return ImageZoomSource(image: image, clip: clip)
    }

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
        animator.addCompletion { [weak self] in self?.showImage(source) }
    }

    /// Scene activation is deliberately observational: the live document already owns its position.
    func sceneChanged(active: Bool, background: Bool = false) {
        sceneActive = active
        trace(active ? "scene-active" : background ? "scene-background" : "scene-inactive")
        if background { flushPosition() }
        if active { recoverDocumentIfPossible() }
        if active, let content = lastContent, templateReady, appliedTheme != content.theme {
            run(ArticleHTML.appearanceScript(theme: content.theme))
            appliedTheme = content.theme
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        trace("process-terminated")
        documentFailed()
    }

    private func documentFailed() {
        documentLoadDeadline?.cancel()
        documentLoadDeadline = nil
        activeNavigation = nil
        web.isHidden = true
        canSave = false
        readerOwnsPosition = false
        restoreGeneration += 1
        pendingRestore = nil
        pendingSaved = nil
        findReady = false
        findGeneration += 1
        initialDocument = false
        documentKey = nil
        templateReady = false
        loadedTemplate = nil
        queuedContent = nil
        web.stopLoading()
        if lastContent != nil { recovery.invalidate() }
        recoverDocumentIfPossible()
    }

    private func recoverDocumentIfPossible() {
        guard let content = lastContent,
              recovery.takeAutomaticRetry(isVisible: presentation != nil, isActive: sceneActive) else { return }
        apply(content, paneWidth: lastPaneWidth)
    }

    // MARK: Navigation and images

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let navigation, navigation === activeNavigation else { return }
        activeNavigation = nil
        documentLoadDeadline?.cancel()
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
        run(ArticleHTML.headHeightScript(headHeight) + ";" + Self.installContentScripts)
        contentReady(generation: restoreGeneration, saved: pendingSaved ?? .known(nil))
        pendingSaved = nil
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        if let navigation, navigation === activeNavigation { documentFailed() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        if let navigation, navigation === activeNavigation { documentFailed() }
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, let requestedURL = action.request.url,
           let url = ArticleHTML.videoPopupURL(requestedURL, userActivated: action.navigationType == .linkActivated,
                                              playerFrameURL: playerFrameURL(for: action), embed: embed) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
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
        if let embed {
            preferences.preferredContentMode = embed.usesBilibiliMobilePlayer ? .mobile : .desktop
        }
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
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
            return (.cancel, preferences)
        case .openInBrowser:
            if let url = action.request.url { open(url) }
            return (.cancel, preferences)
        case .cancel: return (.cancel, preferences)
        }
    }
}

/// Keeps the scroll insets constant while the navigation bar hides and shows. The web view extends under
/// the bar and reserves a fixed top inset itself, so toggling the bar never changes the safe area,
/// shifts the content offset, or feeds back into the direction the chrome tracker sees.
/// A bottom content inset lets the last lines scroll clear of the home indicator.
final class ReaderWebView: WKWebView {
    private final class TransparentHighlight: UIView, UITextSelectionHighlightView {
        var selectionRects: [UITextSelectionRect] = []
    }

    private var appliedTopInset = 0.0
    var onInsetChange: ((Double) -> Void)?

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        scrollView.contentInsetAdjustmentBehavior = .never
        // updateScrollInsets already includes the window safe area at both ends.
        scrollView.automaticallyAdjustsScrollIndicatorInsets = false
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
        // WebKit hosts selection on its scroll content. Keep UIKit's geometry,
        // handles and edit interaction intact while the article paints the fill.
        for view in scrollView.subviews {
            for case let display as UITextSelectionDisplayInteraction in view.interactions {
                if !(display.highlightView is TransparentHighlight) {
                    let highlight = TransparentHighlight()
                    highlight.backgroundColor = .clear
                    highlight.isUserInteractionEnabled = false
                    display.highlightView = highlight
                }
            }
        }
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
        let top = max(0, barBottom - viewport.minY)
        let bottom = max(0, viewport.maxY - safeBottom)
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

/// Await the last durable reading-position write with a bounded timeout before the app suspends or terminates.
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
