import AppKit

/// A session's screen: its terminal with what floats over it, or its page when it has no terminal. Beside a terminal
/// the context pane is not drawn here: it is the window's inspector column (`SessionWorkspacePane`).
/// One page shows each session gone to in turn (`show`); what it shows is all its models'.
@MainActor final class SessionWorkspaceController: NSViewController {
    private(set) var context: WorkspaceContext
    private(set) var model: SessionWorkspaceViewModel

    /// What fills the screen under the errors.
    private enum Primary: Equatable { case terminal(ObjectIdentifier), page, removing, opening, prompt }
    private var primary: Primary?
    private var body: NSViewController?
    private var bodyView: NSView?
    private var chat: TranscriptChatOverlay?
    private let contextError = SessionWorkspaceController.errorLabel(nil)
    private let launchError = SessionWorkspaceController.errorLabel("workspace-launch-error")
    private var switcher: AgentSwitchNotice
    private var commandError: AgentCommandErrorNotice
    private var observing: Observing?

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel) {
        self.context = context
        self.model = model
        switcher = AgentSwitchNotice(model: model)
        commandError = AgentCommandErrorNotice(model: model)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func errorLabel(_ identifier: String?) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = .preferredFont(forTextStyle: .caption1)
        label.textColor = .systemOrange
        label.alignment = .center
        label.isSelectable = identifier != nil
        label.isHidden = true
        if let identifier { label.setAccessibilityIdentifier(identifier) }
        return label
    }

    override func loadView() {
        let root = Root()
        root.controller = self
        view = root
        [contextError, launchError, switcher, commandError].forEach(root.addSubview)
        observing = Observing { [weak self] in self?.update() }
    }

    /// Another session's: only what is that session's own is changed.
    func show(context: WorkspaceContext, model: SessionWorkspaceViewModel) {
        guard model !== self.model || context !== self.context else { return }
        observing?.end()
        let seen = view.window != nil
        if seen { self.model.agentWatch.onScreen(false) }
        (self.context, self.model) = (context, model)
        [switcher, commandError].forEach { $0.removeFromSuperview() }
        switcher = AgentSwitchNotice(model: model)
        commandError = AgentCommandErrorNotice(model: model)
        [switcher, commandError].forEach(view.addSubview)
        primary = nil
        if seen { model.agentWatch.onScreen(true) }
        observing = Observing { [weak self] in self?.update() }
    }

    // MARK: What is shown

    private func update() {
        let next: Primary = model.reading {
            if !model.showsTerminal { .page } else if let terminal = model.terminal { .terminal(ObjectIdentifier(terminal)) }
            else if model.removingSession { .removing } else if model.session != nil { .opening } else { .prompt }
        }
        if next != primary { primary = next; replace(with: next) }
        if case .prompt = next { (bodyView as? OpenTerminalPrompt)?.text = model.terminalPrompt }
        updateChat()
        switcher.allowed = model.reading { model.showsTerminal && model.terminal != nil && !model.showsChat && model.agentDriver != nil }
        view.needsLayout = true
    }

    private func show(_ text: String?, in label: NSTextField) {
        label.stringValue = text ?? ""
        label.isHidden = text == nil
    }

    private func replace(with next: Primary) {
        if case .terminal = next, let pane = body as? TerminalPaneController, let terminal = model.terminal {
            // At its size first: the terminal is sized as it is attached.
            pane.view.frame = area()
            pane.show(terminal)
            return restoreChat(over: terminal)
        }
        body?.view.removeFromSuperview()
        body?.removeFromParent()
        bodyView?.removeFromSuperview()
        body = nil
        switch next {
        case .terminal:
            guard let terminal = model.terminal else { return }
            body = TerminalPaneController(session: terminal)
            restoreChat(over: terminal)
        case .page: body = SessionWorkspacePane(context: context, model: model, onScreen: true)
        case .removing: bodyView = ProgressNote(String(localized: "Removing Session…"))
        case .opening: bodyView = ProgressNote(String(localized: "Opening Terminal…"))
        case .prompt: bodyView = OpenTerminalPrompt { [model] in model.openTerminal() }
        }
        if let body { addChild(body); bodyView = body.view }
        if let bodyView { view.addSubview(bodyView, positioned: .below, relativeTo: chat ?? contextError) }
    }

    /// Not from inside this update, which reads what it changes.
    private func restoreChat(over terminal: TerminalSession) {
        DispatchQueue.main.async { [weak self, model] in
            if let self, view.window != nil, self.model === model, model.terminal === terminal { model.restoreChatMode() }
        }
    }

    private func leaveChat() {
        chat?.leave()
        chat?.removeFromSuperview()
        chat = nil
    }

    /// A session's chat over its terminal. A session continued in another agent has another chat, which must appear itself.
    private func updateChat() {
        let next = model.showsTerminal && model.terminal != nil && model.showsChat ? model.chat : nil
        guard next !== chat?.chat else { return }
        guard let next else { return leaveChat() }
        let agent = model.session?.agent ?? .shell, state = { [model] in model.chatAgentState }
        if let chat { return chat.show(chat: next, workspace: model, agent: agent, state: state) }
        let page = TranscriptChatOverlay(chat: next, workspace: model, agent: agent, state: state)
        view.addSubview(page, positioned: .above, relativeTo: bodyView)
        chat = page
    }

    /// The errors in their places, and the room left under them.
    private func area() -> NSRect {
        show(context.error, in: contextError)
        show(model.launchError, in: launchError)
        let bounds = view.bounds
        var top: CGFloat = 0
        for label in [contextError, launchError] where !label.isHidden {
            let width = max(0, bounds.width - 16)
            let height = ceil(label.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height)
            label.frame = NSRect(x: 8, y: top + 8, width: width, height: height)
            top += height + 16
        }
        return NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }

    /// AppKit watches what a view's `layout()` reads from the models, and lays it out again as that changes.
    fileprivate func layout() {
        let area = area()
        bodyView?.frame = area
        chat?.frame = area
        switcher.place(in: area)
        // In Chat the composer is at the foot, so the error goes to the top.
        commandError.place(in: area, atTop: model.showsChat)
    }

    fileprivate func moved(to window: NSWindow?) { model.agentWatch.onScreen(window != nil) }

    isolated deinit {
        observing?.end()
    }

    private final class Root: NSView {
        weak var controller: SessionWorkspaceController?
        override var isFlipped: Bool { true }
        override func layout() { super.layout(); controller?.layout() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); controller?.moved(to: window) }
    }
}

/// Work under way with nothing else to show: a spinner over what it is.
final class ProgressNote: NSView {
    init(_ text: String) {
        super.init(frame: .zero)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.startAnimation(nil)
        let label = NSTextField(labelWithString: text)
        label.textColor = .secondaryLabelColor
        center(NSStackView(views: [spinner, label]), spacing: 8)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class OpenTerminalPrompt: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let open: () -> Void
    var text: String { get { label.stringValue } set { label.stringValue = newValue } }

    init(open: @escaping () -> Void) {
        self.open = open
        super.init(frame: .zero)
        label.isSelectable = false
        label.alignment = .center
        label.textColor = .secondaryLabelColor
        let button = NSButton(title: String(localized: "Open Terminal"), target: self, action: #selector(pressed))
        button.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: nil)
        button.imagePosition = .imageLeading
        button.bezelColor = .controlAccentColor
        center(NSStackView(views: [label, button]), spacing: 12)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func pressed() { open() }
}

private extension NSView {
    func center(_ stack: NSStackView, spacing: CGFloat) {
        stack.orientation = .vertical
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32)])
    }
}
