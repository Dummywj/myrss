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
    public func updateUIView(_ view: WKWebView, context: Context) {}
}
#endif
