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

/// Puts the model's web view on screen, over the conversation where the app draws that (`ChatTranscript`). It never
/// makes either: the view model owns them, so the conversation survives the view being rebuilt.
struct ChatPageSurface: NSViewRepresentable {
    let webView: WKWebView
    var transcript: ChatTranscript? = nil

    func makeNSView(context: Context) -> ChatPageSurfaceHost { ChatPageSurfaceHost() }
    func updateNSView(_ host: ChatPageSurfaceHost, context: Context) { host.show(webView, transcript: transcript) }
    static func dismantleNSView(_ host: ChatPageSurfaceHost, coordinator: ()) { host.show(nil) }
}

final class ChatPageSurfaceHost: NSView, NSMenuItemValidation {
    private(set) weak var transcript: ChatTranscript?
    private weak var webView: WKWebView?
    private var watched: [any NSObjectProtocol] = []

    /// The page says where the conversation is from its top left.
    override var isFlipped: Bool { true }

    func show(_ webView: WKWebView?, transcript: ChatTranscript? = nil) {
        self.webView = webView
        if self.transcript !== transcript {
            // A page kept across chats goes to the next chat's host before this one lets go of it: what that one set stands.
            self.transcript = transcript
            if let webView { transcript?.setZoom(webView.pageZoom) }
        }
        for view in subviews where view !== webView && view !== transcript?.view { view.removeFromSuperview() }
        if let webView, webView.superview !== self {
            webView.frame = bounds
            webView.autoresizingMask = [.width, .height]
            addSubview(webView)
        }
        transcript?.onPlace = { [weak self] in self?.place() }
        place()
    }

    /// The conversation goes where the page has it, and is hidden while the page draws it itself.
    private func place() {
        guard let transcript, let view = transcript.view else { return }
        guard let frame = conversation else { view.isHidden = true; return }
        let arrived = view.superview !== self
        if arrived { addSubview(view, positioned: .below, relativeTo: webView) }
        if view.frame != frame { view.frame = frame }
        if arrived || view.isHidden { view.isHidden = false; transcript.hostChanged() }
    }

    private var conversation: CGRect? {
        guard let transcript, transcript.ready, let place = transcript.place, let webView else { return nil }
        return place.frame.applying(.init(scaleX: webView.pageZoom, y: webView.pageZoom)).integral
    }

    /// Over the conversation the pointer is the conversation's, but where something of the page's stands on it.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let here = convert(point, from: superview)
        if let transcript, let place = transcript.place, !place.covered, let view = transcript.view, !view.isHidden, view.superview === self,
           view.frame.contains(here), let zoom = webView?.pageZoom,
           !place.over.contains(where: { $0.contains(CGPoint(x: here.x / zoom, y: here.y / zoom)) }) {
            return view.hitTest(here)
        }
        return super.hitTest(point)
    }

    /// The conversation's view answers no menu of the app's: what is asked of it comes here next.
    @objc func copy(_ sender: Any?) { transcript?.copySelection() }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { item.action != #selector(copy(_:)) || transcript?.hasSelection == true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for each in watched { NotificationCenter.default.removeObserver(each) }
        watched = []
        transcript?.hostChanged()
        guard let window else { return }
        let names = [NSWindow.didChangeOcclusionStateNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didChangeScreenNotification, NSWindow.didChangeBackingPropertiesNotification]
        watched = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.transcript?.hostChanged() }
            }
        }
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
