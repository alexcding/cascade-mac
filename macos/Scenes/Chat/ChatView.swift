import SwiftUI

/// A chat session's screen: the conversation, edge to edge, with the message box over its foot; the
/// toolbar above carries the title, the agent and the folder.
struct ChatView: View {
    let model: ChatViewModel

    var body: some View {
        LiveChatView(live: model.live)
            .accessibilityIdentifier("chat-screen")
    }
}

/// A chat of our own, wherever it is shown.
struct LiveChatView: View {
    let live: LiveChat
    var body: some View {
        TerminalChatView(chat: live.chat, session: live, readOnly: live.context.readOnly)
            .background(Theme.paneBackground, ignoresSafeAreaEdges: [])
            .sheet(isPresented: Binding(get: { live.review != nil }, set: { if !$0 { live.closeReview() } })) {
                if let review = live.review {
                    VStack(spacing: 0) {
                        DiffView(model: review, showsHeader: false)
                        Divider()
                        HStack { Spacer(); Button("Done") { live.closeReview() }.keyboardShortcut(.cancelAction) }.padding(12)
                    }
                    .frame(minWidth: 760, idealWidth: 960, minHeight: 480, idealHeight: 680)
                }
            }
    }
}

/// Puts the conversation on screen. It never makes it: the model owns it, so it survives the view being rebuilt.
struct ChatSurface: NSViewRepresentable {
    let transcript: SharedView
    var zoom: CGFloat = 1

    func makeNSView(context: Context) -> ChatSurfaceHost { ChatSurfaceHost() }
    func updateNSView(_ host: ChatSurfaceHost, context: Context) {
        host.show(transcript)
        (transcript as? ChatTranscript)?.setZoom(zoom)
    }
    static func dismantleNSView(_ host: ChatSurfaceHost, coordinator: ()) { host.show(nil) }
}

final class ChatSurfaceHost: NSView, NSMenuItemValidation {
    private(set) weak var transcript: SharedView?
    private var watched: [any NSObjectProtocol] = []

    override var isFlipped: Bool { true }

    func show(_ transcript: SharedView?) {
        let last = self.transcript
        self.transcript = transcript
        for view in subviews where view !== transcript?.view { view.removeFromSuperview() }
        if last !== transcript { last?.sightChanged() }
        transcript?.onPlace = { [weak self] in self?.place() }
        place()
    }

    /// The conversation fills this view, in its colours, once there is one.
    private func place() {
        guard let transcript, let view = transcript.view else { return }
        guard transcript.ready else { view.isHidden = true; return }
        let arrived = view.superview !== self
        if arrived { addSubview(view); followAppearance() }
        let sized = view.frame != bounds
        if sized { view.frame = bounds }
        if arrived || view.isHidden { view.isHidden = false; transcript.hostChanged(); transcript.sightChanged() } else if sized { transcript.sightChanged() }
    }

    override func layout() {
        super.layout()
        place()
    }
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        followAppearance()
    }
    private func followAppearance() {
        transcript?.setLook(dark: effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua, surface: PageAssets.surface(in: effectiveAppearance))
    }

    /// The conversation's view answers no menu of the app's: what is asked of it comes here next.
    @objc func copy(_ sender: Any?) { if transcript?.edit(.copy) != true { transcript?.copySelection() } }
    @objc func cut(_ sender: Any?) { _ = transcript?.edit(.cut) }
    @objc func paste(_ sender: Any?) { _ = transcript?.edit(.paste) }
    @objc override func selectAll(_ sender: Any?) { _ = transcript?.edit(.selectAll) }
    @objc func undo(_ sender: Any?) { _ = transcript?.edit(.undo) }
    @objc func redo(_ sender: Any?) { _ = transcript?.edit(.redo) }
    /// A view nothing is written in copies what is selected; the rest is for whoever comes after it.
    private static let edits: Set<Selector> = [#selector(cut(_:)), #selector(paste(_:)), #selector(selectAll(_:)), #selector(undo(_:)), #selector(redo(_:))]
    override func responds(to selector: Selector!) -> Bool {
        if let selector, Self.edits.contains(selector) { return transcript?.isEditable == true }
        return super.responds(to: selector)
    }
    func validateMenuItem(_ item: NSMenuItem) -> Bool { item.action != #selector(copy(_:)) || transcript?.isEditable == true || transcript?.hasSelection == true }

    /// A chat of a session not shown stays in the window, hidden with its page.
    override func viewDidHide() { super.viewDidHide(); transcript?.sightChanged() }
    override func viewDidUnhide() { super.viewDidUnhide(); transcript?.sightChanged() }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        for each in watched { NotificationCenter.default.removeObserver(each) }
        watched = []
        transcript?.hostChanged()
        transcript?.sightChanged()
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
