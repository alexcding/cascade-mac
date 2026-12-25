import SwiftUI
import WebKit

/// A chat session's screen: its page, edge to edge, with the message box under it (`ChatPageView`); the
/// toolbar above carries the title, the agent and the folder.
struct ChatView: View {
    let model: ChatViewModel

    var body: some View {
        ChatPageView(page: model.page)
            .accessibilityIdentifier("chat-screen")
    }
}

/// Puts the model's web view on screen. It never makes one: the view model owns it, so the
/// conversation survives the view being rebuilt.
struct ChatPageSurface: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context: Context) -> ChatPageSurfaceHost { ChatPageSurfaceHost() }
    func updateNSView(_ host: ChatPageSurfaceHost, context: Context) { host.show(webView) }
    static func dismantleNSView(_ host: ChatPageSurfaceHost, coordinator: ()) { host.show(nil) }
}

final class ChatPageSurfaceHost: NSView {
    func show(_ webView: WKWebView?) {
        for view in subviews where view !== webView { view.removeFromSuperview() }
        guard let webView, webView.superview !== self else { return }
        webView.frame = bounds
        webView.autoresizingMask = [.width, .height]
        addSubview(webView)
    }
}

/// What went wrong in a chat page, over it.
struct ChatPageFailure: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle")
            .font(.system(size: 12)).foregroundStyle(Theme.warn)
            .lineLimit(2).textSelection(.enabled)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(Theme.warnBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(12)
    }
}

/// The toolbar's title for a chat: the agent's mark, then the chat's title.
struct ChatToolbarTitle: View {
    let model: ChatViewModel
    var body: some View {
        PageTitle(title: model.title) {
            if let cli = model.cli { AgentMark(key: cli, size: 16) }
        }
        .help(model.cwd)
    }
}
