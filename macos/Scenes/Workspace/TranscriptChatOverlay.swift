import AppKit

/// The session's conversation as a chat, drawn opaquely over its terminal. The
/// terminal keeps running underneath at its own size, so switching back shows it unchanged.
///
/// The conversation is the shared view's and the message box the app's, as in any chat (`TerminalChatPage`),
/// what is written there typed into the terminal (`TranscriptChatModel`). The agent, its model and how
/// full it is are the session's own.
///
/// It covers the terminal from the moment it is shown, even while the agent is still starting: a
/// message sent before then is typed once it has, and never into a question it asks first in the
/// terminal (`TranscriptChatModel.asksNow`).
///
/// From one session in Chat to another it stays and is given the next one's chat (`show`).
final class TranscriptChatOverlay: PaintedView {
    /// How its agent stands.
    struct State: Equatable {
        var busy = false
        /// Known to be at its prompt, where typing is safe.
        var idle = false
        /// May be showing an approval or a question in the terminal, which typing would answer.
        var asking = false
        /// When this app started the agent, if it did.
        var startedAt: Date?
        /// The workspace is the one on screen. A hidden page cannot take the keyboard, so a focus
        /// request waits for this.
        var active = true
    }

    private(set) var chat: TranscriptChatModel
    /// The session, for its agent's model: the message box's model button opens the model panel on
    /// it. None for another Mac's session, whose model is named only, as switching it is that Mac's.
    private var workspace: SessionWorkspaceViewModel?
    private var agent: SessionAgent
    private var state: () -> State
    private var page: TerminalChatPage?
    private var quick: SessionQuickMenu?
    private var observing: [Observing] = []
    private var gone = false

    init(chat: TranscriptChatModel, workspace: SessionWorkspaceViewModel?, agent: SessionAgent, state: @escaping () -> State) {
        self.chat = chat
        self.workspace = workspace
        self.agent = agent
        self.state = state
        super.init(.windowBackgroundColor)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("transcript-chat")
        follow()
    }
    isolated deinit { leave() }

    /// Another session's chat. The last one is left as when this is taken down.
    func show(chat next: TranscriptChatModel, workspace: SessionWorkspaceViewModel?, agent: SessionAgent, state: @escaping () -> State) {
        leave()
        (chat, self.workspace, self.agent, self.state, gone) = (next, workspace, agent, state, false)
        if let quick { if let workspace, workspace.session != nil { quick.show(workspace) } else { offer(false) } }
        follow()
    }

    private func follow() {
        let chat = chat, workspace = workspace, state = state
        // The box's model panel switches the CLI's model in its terminal: a bare `/model` opens it there.
        chat.hasModelPanel = workspace != nil
        chat.appear()
        observing = [
            Observing(reading: { chat.native }) { [weak self] in self?.show($0) },
            Observing(reading: { (state().active, chat.focusRequest, chat.native != nil) }) { [weak self] _ in self?.takeKeyboard() },
        ]
        // Put up with the conversation, once that is drawn. Up, it stays while the next is.
        if let workspace {
            observing.append(Observing(changed: { [weak self] in workspace.session != nil && (self?.quick != nil || chat.native?.inSight == true) }) { [weak self] in
                self?.offer($0)
            })
        }
        // A session of this Mac tells its chat itself, on screen or not.
        if workspace == nil { observing.append(Observing(reading: state) { chat.take($0) }) }
    }

    /// Taken off the screen. Another session on screen takes this view down, not the chat: it goes on in its model, a message
    /// being typed and an approval waiting on it included, and rests, reading nothing until it is shown again. Over the
    /// terminal again, or another agent's, it ends.
    func leave() {
        guard !gone else { return }
        gone = true
        observing.forEach { $0.end() }
        if workspace?.showsChat != true || workspace?.chat !== chat { chat.disappear() } else { chat.rest() }
    }

    private func show(_ native: TerminalChat?) {
        guard page?.chat !== native else { return }
        let menuUp = { [chat] in chat.menus?.menu != nil }, controls = { [weak self] in self?.controls }
        let menu = { [chat] in chat.menus.map { AgentMenuPanel(menus: $0, agentName: chat.agentName) { chat.openTerminal() } } }
        if let page, let native { return page.show(native, session: chat, terminal: controls, menuUp: menuUp, menu: menu) }
        page?.removeFromSuperview()
        page = native.map { TerminalChatPage($0, session: chat, terminal: controls, menuUp: menuUp, menu: menu) }
        page?.fill(self)
        if let quick { addSubview(quick) }
    }

    // MARK: The quick menu

    private func offer(_ on: Bool) {
        guard on != (quick != nil) else { return }
        quick?.removeFromSuperview()
        quick = on ? workspace.map(SessionQuickMenu.init(model:)) : nil
        if let quick { addSubview(quick) }
        needsLayout = true
    }
    /// Where the toolbar's pane toggle was last seen over this page (`SessionQuickMenu.Anchor`), with the page against the
    /// window's trailing edge (the pane hidden) and with the pane beside it: the button stands at another distance from the edge in each.
    private var anchors: [Bool: SessionQuickMenu.Anchor] = [:]

    override func layout() {
        super.layout()
        guard let quick else { return }
        // The toolbar lays out after this page, so what it says during a window's resize, a divider's drag or the pane's slide is a
        // frame old. The button keeps its distance from the column's edge, so the strip goes by the distance kept, in this same
        // pass, and the button is measured again once the toolbar has laid out.
        let key = atWindowEdge
        if anchors[key] == nil { anchors[key] = SessionQuickMenu.anchor(in: self) }
        let frame = SessionQuickMenu.place(quick.intrinsicContentSize, in: self, at: anchors[key])
        quick.frame = frame
        quick.isHidden = !SessionQuickMenu.fits(bounds.width, right: bounds.width - frame.minX)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.quick != nil, self.atWindowEdge == key, let now = SessionQuickMenu.anchor(in: self), now != self.anchors[key] else { return }
            anchors[key] = now
            needsLayout = true
        }
    }
    /// Whether this page reaches the window's trailing edge, the pane hidden.
    private var atWindowEdge: Bool {
        guard let window else { return true }
        return convert(bounds, to: nil).maxX >= window.frame.width - 1
    }

    /// Takes the keyboard from the terminal when it appears, and again when a session switched to by
    /// its shortcut asks for it: the terminal stays in the window underneath and would otherwise keep it.
    private func takeKeyboard() {
        guard window != nil, state().active, let native = chat.native, chat.appearing || chat.focusRequest != chat.focusTaken else { return }
        chat.appearing = false
        // After this update: the pass that shows the chat unhides it, and a hidden view cannot take
        // the keyboard.
        DispatchQueue.main.async { [weak self, chat] in
            guard let self, !gone, self.chat === chat else { return }
            // A list or a question in the message box's place has the keyboard.
            if chat.menus?.menu != nil || chat.permission != nil || native.box.takeKeyboard() { chat.focusWasTaken() }
        }
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil, !gone { takeKeyboard() } }

    // MARK: The agent's model

    /// The model, its effort, and how full its context is, as the session knows them.
    private var controls: ChatBox.Terminal {
        let status = workspace?.agentStatus, running = workspace?.agentSelection
        let listed = running.flatMap { workspace?.agentCatalog.model($0.model) }
        return .init(input: workspace?.terminal?.chatInput ?? chat.shared, agent: agent, model: listed?.name ?? running?.model ?? chat.model ?? chat.agentName,
                     effort: running?.effort.flatMap { effort in listed?.efforts.first { $0.id == effort }?.name },
                     tokens: status?.tokens, window: status?.window, percent: status?.percent,
                     panel: workspace.map { [agent] workspace in { close in AgentModelPanel.session(workspace, agent: agent, done: close) } })
    }
}
