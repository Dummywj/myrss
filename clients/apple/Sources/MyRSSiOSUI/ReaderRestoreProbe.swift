#if canImport(UIKit)
#if DEBUG
import SwiftUI
import MyRSSSharedUI
import MyRSSKit
import WebKit
import Darwin

/// Opt-in simulator regression. Uses an isolated position file, never the user's store.
public struct ReaderRestoreProbe: UIViewRepresentable {
    public init() {}
    public func makeUIView(context: Context) -> WKWebView {
        let host = ReaderWebHost.shared
        Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(500))
                let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: file) }
                let store = ReadingPositionStore(fileURL: file)
                host.positions = store
                if ProcessInfo.processInfo.environment["MYRSS_SWITCH_PROBE"] == "1" {
                    try await Self.switchProbe(host, store: store)
                    return
                }
                let body = (0..<140).map { "<p>Paragraph \($0) " + String(repeating: "Reading text with stable blocks. ", count: 8) + "</p>" }.joined()
                let content = ReaderWebContent(id: "probe", html: body, fontSize: 17, dark: false)
                var warm = content; warm.id = "warm"
                host.apply(warm, paneWidth: 390)
                try await Task.sleep(for: .milliseconds(700))
                await store.save(ReadingPosition(fraction: 0.94, blockIndex: 0, blockOffset: 0, blockCount: 1, contentLength: 1), for: "probe")
                host.apply(content, paneWidth: 390)
                // Deliver the pan-began ownership event before asynchronous initial restore.
                host.readerBeganScrolling()
                _ = try await host.web.evaluateJavaScript("window.scrollTo(0,3000);true")
                try await Task.sleep(for: .milliseconds(1300))
                let y = (try await host.web.evaluateJavaScript("window.scrollY") as! NSNumber).doubleValue
                print("IOS_RESTORE_PROBE initial-pan y=\(y) pass=\(abs(y - 3000) < 5)")
                // A late image changes height while the user remains the owner.
                _ = try await host.web.evaluateJavaScript("var i=document.createElement('img');i.src='data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';i.style.height='1600px';document.body.append(i);true")
                var revised = content
                revised.html += "<p>Background revalidated body</p>"
                host.apply(revised, paneWidth: 390)
                try await Task.sleep(for: .milliseconds(1300))
                let refreshed = (try await host.web.evaluateJavaScript("window.scrollY") as! NSNumber).doubleValue
                print("IOS_RESTORE_PROBE image-refresh y=\(refreshed) pass=\(abs(refreshed - 3000) < 5)")
                fflush(stdout)
                host.flushPosition()
                try await Task.sleep(for: .milliseconds(200))
                var other = content; other.id = "other"
                host.apply(other, paneWidth: 390)
                try await Task.sleep(for: .milliseconds(300))
                host.apply(revised, paneWidth: 390)
                try await Task.sleep(for: .milliseconds(1500))
                let returned = (try await host.web.evaluateJavaScript("window.scrollY") as! NSNumber).doubleValue
                print("IOS_RESTORE_PROBE A-B-A y=\(returned) pass=\(abs(returned - 3000) < 5)")
                host.apply(other, paneWidth: 390)
                try await Task.sleep(for: .milliseconds(300))
                await store.save(ReadingPosition(fraction: 0.6, blockIndex: 0, blockOffset: 0, blockCount: 1, contentLength: 1), for: "probe")
                host.apply(revised, paneWidth: 390)
                try await Task.sleep(for: .milliseconds(180))
                let before = (try await host.web.evaluateJavaScript("window.scrollY") as! NSNumber).doubleValue
                // The drag has begun but has not yet changed DOM y; then inertia owns y.
                host.readerBeganScrolling()
                _ = try await host.web.evaluateJavaScript("var i=document.createElement('img');i.src='data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7';i.style.height='1600px';document.body.append(i);true")
                try await Task.sleep(for: .milliseconds(1300))
                let after = (try await host.web.evaluateJavaScript("window.scrollY") as! NSNumber).doubleValue
                print("IOS_RESTORE_PROBE delayed-inertia before=\(before) after=\(after) pass=\(abs(after - before) < 5 && before > 10000)")
                fflush(stdout)
            } catch { print("IOS_RESTORE_PROBE error=\(error)") }
        }
        return host.web
    }
    @MainActor private static func switchProbe(_ host: ReaderWebHost, store: ReadingPositionStore) async throws {
        func pause() async throws { try await Task.sleep(for: .milliseconds(1500)) }
        func metrics(_ label: String) async throws -> Double {
            let values = try await host.web.evaluateJavaScript("[window.scrollY,document.documentElement.scrollHeight,window.innerHeight]", in: nil, contentWorld: .defaultClient)
            let v = values as! [NSNumber]
            let scroll = host.web.scrollView
            print("IOS_SWITCH \(label) dom=\(v) native=\(scroll.contentOffset.y) inset=\(scroll.adjustedContentInset.top) size=\(scroll.contentSize.height)")
            fflush(stdout)
            return v[0].doubleValue
        }
        func setY(_ y: Double) async throws {
            host.web.scrollView.setContentOffset(CGPoint(x: 0, y: y - host.web.scrollView.adjustedContentInset.top), animated: false)
            try await Task.sleep(for: .milliseconds(200))
        }
        func block() async throws -> [Double] {
            let s = try await host.web.evaluateJavaScript(ArticleHTML.positionScript, in: nil, contentWorld: .defaultClient) as! [Any]
            return [(s[5] as! NSNumber).doubleValue, (s[6] as! NSNumber).doubleValue]
        }
        let directory = FileManager.default.temporaryDirectory
        let a = ReaderWebContent(id: "switch-a", html: try String(contentsOf: directory.appendingPathComponent("switch-a.html"), encoding: .utf8), fontSize: 17, dark: false)
        let b = ReaderWebContent(id: "switch-b", html: try String(contentsOf: directory.appendingPathComponent("switch-b.html"), encoding: .utf8), fontSize: 17, dark: false)
        host.apply(a, paneWidth: 390)
        try await pause()
        try await setY(12000)
        _ = try await metrics("A-before")
        let aBlock = try await block()
        host.flushPosition()
        try await Task.sleep(for: .milliseconds(200))
        let parent = host.web.superview
        let frame = host.web.frame
        if ProcessInfo.processInfo.environment["MYRSS_SWITCH_DETACH"] == "1" {
            host.web.removeFromSuperview()
            host.web.frame = .zero
            print("IOS_SWITCH detached bounds=\(host.web.bounds) window=\(host.web.window != nil) native=\(host.web.scrollView.contentOffset.y) inset=\(host.web.scrollView.adjustedContentInset.top)")
        }
        host.apply(b, paneWidth: 390)
        if ProcessInfo.processInfo.environment["MYRSS_SWITCH_DETACH"] == "1" {
            try await Task.sleep(for: .milliseconds(200))
            host.web.frame = frame
            parent?.addSubview(host.web)
        }
        try await pause()
        let bY = try await metrics("B-unread")
        print("IOS_SWITCH unread-pass=\(bY < 5)")
        try await setY(1700)
        let bSaved = try await metrics("B-before")
        host.flushPosition()
        try await Task.sleep(for: .milliseconds(200))
        host.apply(a, paneWidth: 390)
        try await pause()
        _ = try await metrics("A-return")
        let returnedBlock = try await block()
        print("IOS_SWITCH A-block before=\(aBlock) after=\(returnedBlock) pass=\(returnedBlock[0] == aBlock[0] && abs(returnedBlock[1]-aBlock[1]) < 8)")
        host.apply(b, paneWidth: 390)
        try await pause()
        let bReturned = try await metrics("B-return")
        print("IOS_SWITCH B-return-pass=\(abs(bReturned-bSaved) < 8)")
        fflush(stdout)
    }
    public func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif

#if DEBUG
/// Real reader/model/representable under a SwiftUI list navigation lifecycle.
public struct ReaderNavigationProbe: View {
    @Environment(\.scenePhase) private var phase
    @State private var metrics = "waiting"
    @State private var path: [String] = []
    @State private var articles: ArticlesModel?
    @State private var library: LibraryModel?
    @State private var connection = ConnectionModel(tokenStore: InMemoryTokenStore())
    public init() {}
    public var body: some View {
        NavigationStack(path: $path) {
            List {
                if let articles, let id = articles.knownArticles.keys.first {
                    NavigationLink("Fixture A", value: id)
                }
            }
            .navigationDestination(for: String.self) { id in
                if let articles, let library {
                    ArticleReaderView(id: id, articles: articles, library: library)
                }
            }
        }
        .environment(connection)
        .onChange(of: phase) { _, phase in
            if phase == .active, ProcessInfo.processInfo.environment["MYRSS_RESUME_PROBE"] == "1" {
                Task { await articles?.refreshIfNeeded() }
            }
        }
        .overlay(alignment: .bottom) {
            if ProcessInfo.processInfo.environment["MYRSS_RESUME_PROBE"] == "1" {
                Text(metrics).font(.system(size: 8)).accessibilityIdentifier("resumeMetrics")
            }
        }
        .task {
            do {
                let host = ReaderWebHost.shared
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("navigation-probe")
                let store = ReadingPositionStore(fileURL: dir.appendingPathComponent("positions.json"))
                host.positions = store
                let cache = ArticleDiskCache(directory: dir.appendingPathComponent("cache"))
                let raw: Data
                if ProcessInfo.processInfo.environment["MYRSS_RESUME_PROBE"] == "1" {
                    let body = (0..<180).map { "<p>Paragraph \($0) " + String(repeating: "Reading text with stable blocks. ", count: 8) + "</p>" }.joined()
                    let object: [String: Any] = ["id": "resume", "feed_id": "feed-1", "subscription_id": NSNull(),
                        "title": "Reader lifecycle fixture", "url": "https://example.test/article", "author": "Fixture",
                        "published_at": NSNull(), "first_seen_at": "2026-11-02T08:00:00Z", "summary": "",
                        "is_read": false, "is_starred": false, "content_html": body, "content_source": "feed"]
                    raw = try JSONSerialization.data(withJSONObject: object)
                } else {
                    raw = try Data(contentsOf: FileManager.default.temporaryDirectory.appendingPathComponent("switch-detail.json"))
                }
                let detail = try JSONCoding.decoder().decode(ArticleDetail.self, from: raw)
                await cache.save(raw: raw, detail: detail)
                let client = APIClient(endpoint: try ServerEndpoint(parsing: "http://127.0.0.1:9"), token: "isolated-probe", maxNetworkRetries: 0, articleCache: cache)
                let model = ArticlesModel(client: client)
                self.articles = model
                self.library = LibraryModel(client: client)
                let coldSaved = await store.position(for: detail.article.id)
                // The reader loads the fixture from its real isolated disk cache.
                path = [detail.article.id]
                try await Task.sleep(for: .seconds(2))
                if ProcessInfo.processInfo.environment["MYRSS_RESUME_PROBE"] == "1" {
                    for _ in 0..<200 {
                        if host.web.scrollView.contentSize.height > 20000 { break }
                        try await Task.sleep(for: .milliseconds(100))
                    }
                    host.readerBeganScrolling()
                    host.web.scrollView.setContentOffset(CGPoint(x: 0, y: 12000), animated: false)
                    while !Task.isCancelled {
                        let y = (try await host.web.evaluateJavaScript("window.scrollY") as! NSNumber).doubleValue
                        metrics = "y=\(y),mutations=\(host.documentMutationCount),restores=\(host.restoreApplyCount)"
                        try await Task.sleep(for: .milliseconds(150))
                    }
                    return
                }
                if ProcessInfo.processInfo.environment["MYRSS_NAV_REOPEN"] == "1" {
                    let restored = try await report("cold-reopen", host: host, store: store, id: detail.article.id)
                    print("IOS_NAV cold-pass=\(coldSaved.map { Double($0.blockIndex) == restored[0] && abs($0.blockOffset-restored[1]) < 8 } ?? false)")
                    fflush(stdout)
                    return
                }
                host.web.scrollView.setContentOffset(CGPoint(x: 0, y: 12000), animated: false)
                try await Task.sleep(for: .seconds(1))
                let before = try await report("before-pop", host: host, store: store, id: detail.article.id)
                path = []
                try await Task.sleep(for: .seconds(1))
                _ = try await report("after-pop", host: host, store: store, id: detail.article.id)
                path = [detail.article.id]
                try await Task.sleep(for: .seconds(2))
                let reopened = try await report("same-A-reopen", host: host, store: store, id: detail.article.id)
                print("IOS_NAV same-A-pass=\(before[0] == reopened[0] && abs(before[1]-reopened[1]) < 8)")
                fflush(stdout)
            } catch { print("IOS_NAV error=\(error)"); fflush(stdout) }
        }
    }
    @MainActor private func report(_ label: String, host: ReaderWebHost, store: ReadingPositionStore, id: String) async throws -> [Double] {
        let dom = try await host.web.evaluateJavaScript(ArticleHTML.positionScript, in: nil, contentWorld: .defaultClient) as! [Any]
        let s = host.web.scrollView
        let saved = await store.position(for: id)
        print("IOS_NAV \(label) id=\(id) bounds=\(host.web.bounds) window=\(host.web.window != nil) native=\(s.contentOffset.y) inset=\(s.adjustedContentInset) size=\(s.contentSize) domY=\(dom[4]) height=\(dom[1]) viewport=\(dom[2]) width=\(dom[7]) owner=\(dom[8]) block=\(dom[5])/\(dom[6]) saved=\(String(describing: saved))")
        fflush(stdout)
        return [(dom[5] as! NSNumber).doubleValue, (dom[6] as! NSNumber).doubleValue]
    }
}
#endif
#endif
