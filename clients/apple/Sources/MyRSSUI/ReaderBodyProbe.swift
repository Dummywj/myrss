#if DEBUG && os(iOS)
import SwiftUI
import MyRSSKit
import WebKit

/// Headless UI regression host: exercises the production representable and header, without credentials.
public struct ReaderBodyProbe: View {
    @Environment(\.scenePhase) private var phase
    @State private var connection = ConnectionModel(tokenStore: InMemoryTokenStore())
    @State private var index = 0
    @State private var ready = false
    @State private var referenceHeader = false
    @State private var metrics = "waiting"
    @State private var chrome = ReaderChromeTracker()
    public init() {}
    private var html: String {
        switch index % 5 {
        case 0: return (0..<100).map { "<p>Paragraph \($0): " + String(repeating: "A long English article about reader rendering and lifecycle. ", count: 5) + "</p>" }.joined()
        case 1: return (0..<100).map { "<p>第\($0)段：" + String(repeating: "这是一篇中文文章，用于验证正文布局、阅读位置和生命周期。", count: 5) + "</p>" }.joined()
        case 2: return String(repeating: "<p>中文正文：用于验证原生标题与网页正文的位置，以及文章切换后的显示状态。</p>", count: 100)
        case 3: return "<p>Image article first paragraph.</p><img width='320' height='180' src='data:image/svg+xml,%3Csvg xmlns=%22http://www.w3.org/2000/svg%22 width=%22320%22 height=%22180%22%3E%3Crect width=%22320%22 height=%22180%22 fill=%22blue%22/%3E%3C/svg%3E'>" + String(repeating: "<p>Image article supporting text.</p>", count: 80)
        default: return "<h2>GitHub digest</h2><p>Repository updates and release notes.</p>" + String(repeating: "<h3>owner/repository</h3><ul><li>Release update</li><li>Fixed reader rendering</li></ul><pre><code>git diff --stat</code></pre>", count: 40)
        }
    }
    public var body: some View {
        NavigationStack {
            Group {
                if ready {
                    ArticleWebView(id: "body-probe-\(index <= 1 ? 0 : index)", html: html, baseURL: nil,
                                   onScroll: { y, max in chrome.update(offset: y, maxOffset: max) },
                                   headerVisible: chrome.isVisible) { layout in
                        if !referenceHeader {
                            ReaderHeaderView(model: .init(title: "Reader visibility fixture", meta: "Fixture", isRead: false,
                                                         isStarred: false, canOpen: false), layout: layout, titleSize: 24)
                        } else {
                            Color.clear.frame(height: 0)
                        }
                    }
                    .id(index)
                }
            }
            .navigationTitle("阅读")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Next fixture") { index += 1; chrome.reset() }.accessibilityIdentifier("nextFixture")
                if ProcessInfo.processInfo.environment["MYRSS_HEADER_PIXEL_PROBE"] == "1" {
                    Button("Reference") { referenceHeader.toggle() }.accessibilityIdentifier("referenceHeader")
                }
            }
            .overlay(alignment: .bottom) {
                Text(metrics).font(.system(size: 6)).accessibilityIdentifier("bodyMetrics").allowsHitTesting(false)
            }
        }
        .environment(connection)
        .onChange(of: phase) { _, phase in
            ReaderWebHost.shared.sceneChanged(active: phase == .active, background: phase == .background)
        }
        .task {
            let host = ReaderWebHost.shared
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let store = ReadingPositionStore(fileURL: file)
            host.positions = store
            host.warmUp(dark: false)
            ready = true
            while !Task.isCancelled {
                do {
                    let values = try await host.web.evaluateJavaScript("(function(){var p=document.querySelector('#content p'),r=p&&p.getBoundingClientRect();return [document.body.innerText.length,r?r.top:-1,r?r.bottom:-1,window.innerHeight];})()", in: nil, contentWorld: .defaultClient) as? [NSNumber] ?? []
                    let s = host.web.scrollView
                    metrics = "index=\(index),hidden=\(host.web.isHidden ? 1 : 0),alpha=\(host.web.alpha),width=\(host.web.bounds.width),height=\(host.web.bounds.height),length=\(values.first?.doubleValue ?? 0),top=\(values.count > 1 ? values[1].doubleValue : -1),nativeTop=\((values.count > 1 ? values[1].doubleValue : -1) + max(0, -s.contentOffset.y)),bottom=\(values.count > 2 ? values[2].doubleValue : -1),viewport=\(values.last?.doubleValue ?? 0),header=\(host.headHeight),headerBottom=\(host.scroll.headerFrame.maxY),visible=\(chrome.isVisible ? 1 : 0),inset=\(s.adjustedContentInset.top),y=\(s.contentOffset.y),mutations=\(host.documentMutationCount),restores=\(host.restoreApplyCount)"
                    try await Task.sleep(for: .milliseconds(200))
                } catch { metrics = "error"; try? await Task.sleep(for: .milliseconds(200)) }
            }
        }
    }
}
#endif
