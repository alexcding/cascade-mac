import AppKit

/// A chat of our own, wherever it is shown: the conversation, edge to edge, with the message box over its foot. On the chat
/// screen the toolbar above carries the title, the agent and the folder.
final class LiveChatPage: TerminalChatPage {
    let live: LiveChat
    private let sheets = SheetSlot()
    private var reviewing: Observing?

    init(_ live: LiveChat) {
        self.live = live
        super.init(live.chat, session: live, readOnly: live.context.readOnly)
        reviewing = Observing { [weak self] in
            _ = live.review
            self?.showReview()
        }
    }
    isolated deinit { reviewing?.end() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); showReview() }

    /// A turn's changed files, over the chat.
    private func showReview() {
        sheets.show(window == nil ? nil : live.review.map { AnyHashable(ObjectIdentifier($0)) }, over: self) { [live] in
            live.review.map { ReviewedChanges($0) { live.closeReview() } }
        }
    }
}

private final class ReviewedChanges: NSViewController {
    private let model: DiffViewModel, done: () -> Void

    init(_ model: DiffViewModel, done: @escaping () -> Void) {
        self.model = model
        self.done = done
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 960, height: 680))
        let pane = DiffPane(model: model), rule = PaintedView(.separatorColor), close = PressButton(String(localized: "Done"), press: done)
        close.keyEquivalent = "\u{1b}"
        for part in [pane, rule, close] as [NSView] { part.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(part) }
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 960), view.heightAnchor.constraint(equalToConstant: 680),
            pane.topAnchor.constraint(equalTo: view.topAnchor), pane.leadingAnchor.constraint(equalTo: view.leadingAnchor), pane.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            rule.topAnchor.constraint(equalTo: pane.bottomAnchor), rule.heightAnchor.constraint(equalToConstant: 1),
            rule.leadingAnchor.constraint(equalTo: view.leadingAnchor), rule.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            close.topAnchor.constraint(equalTo: rule.bottomAnchor, constant: 12), close.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            close.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12)])
    }
}

/// Puts a shared view on screen. It never makes it: the model owns it, so it survives the views around it being rebuilt.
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
