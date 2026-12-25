import SwiftUI
import WebKit

/// A read-only host for the same Synara build as the desktop transcript overlay.
/// Only native code contacts the Mac. Messages from the page cannot send terminal input.
struct ChatTranscriptView: UIViewRepresentable {
    let session: Session
    let snapshot: String
    private var threadID: String { session.chatID ?? "transcript-\(session.id)" }

    static func readsSnapshot(_ request: [String: Any], displayed: String) -> Bool {
        let params = request["params"] as? [String: Any]
        return request["method"] as? String == "orchestration.getThreadDetailSnapshot"
            && params?["threadId"] as? String == displayed
    }

    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1
    @AppStorage("chat.fontSize") private var fontSize = 20
    private var typeSize: CGFloat { CGFloat(fontSize) * scale }
    let revision: String
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openURL) private var openURL
    @Binding var failure: String?

    init(session: Session, snapshot: String, revision: String, failure: Binding<String?>) {
        self.session = session
        self.snapshot = snapshot
        self.revision = revision
        self._failure = failure
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(ChatAssets(), forURLScheme: "cascade-chat")
        configuration.userContentController.add(context.coordinator, name: "chat")
        let web = WKWebView(frame: .zero, configuration: configuration)
        web.navigationDelegate = context.coordinator
        web.scrollView.keyboardDismissMode = .interactive
        web.scrollView.contentInsetAdjustmentBehavior = .never
        web.scrollView.isScrollEnabled = false // Synara owns its virtualized scroll container.
        web.isOpaque = false
        web.backgroundColor = .clear
        web.load(URLRequest(url: ChatAssets.index))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.view = self
        context.coordinator.render(web)
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        web.configuration.userContentController.removeScriptMessageHandler(forName: "chat")
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var view: ChatTranscriptView
        private var ready = false
        private var lastRevision: String?
        private var lastScheme: ColorScheme?
        private var lastSize: CGFloat?
        private static let unavailable = "Open Terminal to interact with this session."

        init(_ view: ChatTranscriptView) { self.view = view }

        func render(_ web: WKWebView) {
            guard ready, lastRevision != view.revision || lastScheme != view.scheme || lastSize != view.typeSize else { return }
            lastSize = view.typeSize
            web.pageZoom = max(1, view.typeSize / 20)
            let dark = view.scheme == .dark
            let context: [String: Any] = [
                "threadId": view.threadID, "projectId": view.session.projectId,
                "cwd": view.session.worktree, "projectName": view.session.label,
                "readOnly": true, "appearance": dark ? "dark" : "light",
                "locale": Locale.current.identifier(.bcp47), "chatFontSizePx": min(20, Int(view.typeSize.rounded())),
                "surface": dark ? "#000000" : "#ffffff"
            ]
            let updated = lastRevision != view.revision
            lastScheme = view.scheme
            lastRevision = view.revision
            web.callAsyncJavaScript("""
                window.nativeChat.push('context', context);
                window.nativeChat.push('providers', []);
                if (raw) window.nativeChat.push('thread', {kind:'snapshot', snapshot:JSON.parse(raw)});
                """, arguments: ["context": context, "raw": updated ? view.snapshot : ""],
                in: nil, in: .page) { [weak self] result in
                    if case .failure = result { self?.view.failure = "Couldn’t render this conversation." }
                }
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url == ChatAssets.index,
                  let web = message.webView, let body = message.body as? [String: Any] else { return }
            switch body["kind"] as? String {
            case "event":
                let payload = body["payload"] as? [String: Any]
                switch body["name"] as? String {
                case "ready":
                    ready = true
                    lastRevision = nil
                    render(web)
                case "copy":
                    if let text = payload?["text"] as? String { UIPasteboard.general.string = text }
                case "openLink":
                    if let href = payload?["url"] as? String, let url = URL(string: href),
                       ["https", "http"].contains(url.scheme?.lowercased() ?? "") { view.openURL(url) }
                case "error":
                    #if DEBUG
                    print("Chat page:", (payload?["message"] as? String ?? "").prefix(140))
                    #endif
                default: break
                }
            case "request":
                guard let id = body["id"] as? String else { return }
                let read = ChatTranscriptView.readsSnapshot(body, displayed: view.threadID)
                web.callAsyncJavaScript("""
                    window.nativeChat.reply(id, raw ? {ok:true, result:JSON.parse(raw)}
                        : {ok:false, error:{code:"unavailable", message:reason}});
                    """, arguments: ["id": id, "raw": read ? view.snapshot : "", "reason": Self.unavailable],
                    in: nil, in: .page, completionHandler: nil)
            default: break
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url == ChatAssets.index && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false
            webView.load(URLRequest(url: ChatAssets.index))
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            view.failure = "Couldn’t load the bundled chat page."
        }
    }
}

final class ChatAssets: NSObject, WKURLSchemeHandler {
    static let index = URL(string: "cascade-chat://page/ChatPage.html")!

    static func asset(_ url: URL) -> (URL, String)? {
        let name = url.lastPathComponent
        let types = ["html": "text/html", "css": "text/css", "js": "text/javascript"]
        guard url.scheme == index.scheme, url.host == index.host, url.path == "/\(name)",
              !name.hasPrefix("."), name.allSatisfy({ $0.isLetter || $0.isNumber || "-_.".contains($0) }),
              let type = types[url.pathExtension],
              let file = Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "ChatPage")
        else { return nil }
        return (file, type)
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let url = task.request.url, let (file, type) = Self.asset(url),
              let bytes = try? Data(contentsOf: file, options: .mappedIfSafe) else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        task.didReceive(URLResponse(url: url, mimeType: type, expectedContentLength: bytes.count, textEncodingName: "utf-8"))
        task.didReceive(bytes)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}
}
