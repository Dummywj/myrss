#if DEBUG && os(iOS)
import SwiftUI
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
