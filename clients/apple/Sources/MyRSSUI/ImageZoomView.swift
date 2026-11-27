import MyRSSKit
import SwiftUI
import WebKit
#if os(iOS)
import UIKit
#endif

struct ZoomImage: Identifiable { let id = UUID(); let source: String }

struct ImageZoomView: View {
    let source: String
    @Environment(ConnectionModel.self) private var connection
    @Environment(\.dismiss) private var dismiss
    #if os(iOS)
    @State private var imageFeedback: ImageFeedbackToast.Message?
    #endif
    var body: some View {
        ZStack(alignment: .topTrailing) {
            ZoomWebView(source: source, client: connection.client, close: { dismiss() }, feedback: { message in
                #if os(iOS)
                imageFeedback = .init(text: message)
                #endif
            }).ignoresSafeArea()
            Button { dismiss() } label: { Label("关闭", systemImage: "xmark.circle.fill").font(.title2) }
                .labelStyle(.iconOnly).padding(20).keyboardShortcut(.cancelAction)
        }
        .background(.black)
        #if os(iOS)
        .overlay(alignment: .top) { ImageFeedbackToast(message: $imageFeedback) }
        #endif
        #if os(macOS)
        .frame(minWidth: 700, minHeight: 500)
        #endif
    }
}

@MainActor private struct ZoomWebView {
    let source: String
    let client: APIClient?
    let close: () -> Void
    let feedback: (String) -> Void
    func makeCoordinator() -> ZoomDelegate { ZoomDelegate(source: source, client: client, close: close, feedback: feedback) }
    func make(delegate: ZoomDelegate) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        let handler = ImageSchemeHandler(); handler.client = client
        configuration.setURLSchemeHandler(handler, forURLScheme: "myrss-image")
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(delegate, contentWorld: .defaultClient, name: "zoom")
        let view = WKWebView(frame: .zero, configuration: configuration)
        #if os(iOS)
        view.uiDelegate = delegate
        delegate.imageContextMenu.attach(to: view, contentController: configuration.userContentController)
        #endif
        var url = URLComponents(); url.scheme = "myrss-image"; url.host = "proxy"
        url.queryItems = [.init(name: "url", value: ImageVariants.original(source))]
        let html = """
        <html><head><meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=8,user-scalable=yes">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none';img-src myrss-image:;style-src 'unsafe-inline'">
        <style>html,body{margin:0;background:#111;width:100%;height:100%;}body{display:flex;align-items:center;justify-content:center;}img{max-width:100%;max-height:100%;object-fit:contain;transform-origin:center;-webkit-touch-callout:default;-webkit-user-select:none;user-select:none;}#error{color:white;font:17px system-ui}</style></head>
        <body id="content"><img src="\(ArticleHTML.escape(url.string ?? ""))" alt="完整图片"><div id="error"></div></body></html>
        """
        #if os(macOS)
        view.allowsMagnification = true
        #endif
        view.loadHTMLString(html, baseURL: nil)
        view.navigationDelegate = delegate
        return view
    }
}

@MainActor private final class ZoomDelegate: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let source: String
    let client: APIClient?
    let close: () -> Void
    let feedback: (String) -> Void
    #if os(iOS)
    let imageContextMenu = ReaderImageContextMenu()
    #endif
    init(source: String, client: APIClient?, close: @escaping () -> Void, feedback: @escaping (String) -> Void) {
        self.source = source; self.client = client; self.close = close
        self.feedback = feedback
        super.init()
        #if os(iOS)
        imageContextMenu.client = { [weak self] in self?.client }
        imageContextMenu.sourceOverride = source
        imageContextMenu.feedback = feedback
        #endif
    }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.body as? String == "close" { close() }
    }

    #if os(iOS)
    func webView(_ webView: WKWebView, contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        completionHandler(imageContextMenu.configuration(source: source))
    }
    #endif

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        #if os(iOS)
        webView.evaluateJavaScript(ReaderImageInteraction.install + ReaderImageInteraction.useNativeImageMenus,
                                   in: nil, in: .defaultClient) { _ in }
        #endif
        webView.evaluateJavaScript(#"""
        (()=>{let scale=1,x=0,y=0,px=0,py=0,drag=false;const i=document.querySelector('img');
        const draw=()=>{i.style.transform=`translate(${x}px,${y}px) scale(${scale})`;};
        i.addEventListener('error',()=>document.getElementById('error').textContent='图片加载失败，请关闭后重试');
        if(i.complete&&!i.naturalWidth)document.getElementById('error').textContent='图片加载失败，请关闭后重试';
        document.addEventListener('dblclick',e=>{e.preventDefault();scale=scale>1?1:2.5;x=y=0;draw();});
        document.addEventListener('wheel',e=>{e.preventDefault();scale=Math.max(1,Math.min(8,scale*Math.exp(-e.deltaY*.01)));if(scale===1)x=y=0;draw();},{passive:false});
        document.addEventListener('pointerdown',e=>{drag=true;px=e.clientX;py=e.clientY;});
        document.addEventListener('pointermove',e=>{if(drag&&scale>1){x+=e.clientX-px;y+=e.clientY-py;px=e.clientX;py=e.clientY;draw();}});
        document.addEventListener('pointerup',()=>drag=false);document.addEventListener('pointercancel',()=>drag=false);
        let touchX=0,touchY=0,swipe=false;
        document.addEventListener('touchstart',e=>{swipe=e.touches.length===1&&scale===1&&(window.visualViewport?.scale||1)<=1.02;if(swipe){touchX=e.touches[0].clientX;touchY=e.touches[0].clientY;}},{passive:true});
        document.addEventListener('touchmove',e=>{if(e.touches.length!==1)swipe=false;},{passive:true});
        document.addEventListener('touchend',e=>{if(swipe&&e.changedTouches.length===1&&e.changedTouches[0].clientY-touchY>120&&Math.abs(e.changedTouches[0].clientX-touchX)<80)window.webkit.messageHandlers.zoom.postMessage('close');swipe=false;},{passive:true});
        })();
        """#, in: nil, in: .defaultClient) { _ in }
    }
}
#if os(macOS)
extension ZoomWebView: NSViewRepresentable {
    func makeNSView(context: Context) -> WKWebView { make(delegate: context.coordinator) }
    func updateNSView(_ view: WKWebView, context: Context) {}
    static func dismantleNSView(_ view: WKWebView, coordinator: ZoomDelegate) {
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }
}
#else
extension ZoomWebView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView { make(delegate: context.coordinator) }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: ZoomDelegate) {
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }
}
#endif

#if os(iOS)
extension ZoomDelegate: WKUIDelegate {}
#endif
