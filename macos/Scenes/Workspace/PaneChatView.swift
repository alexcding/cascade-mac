import AppKit

/// A Chat tab of a session's pane: empty until a new chat is asked for, its form until the chat is started, then the chat's
/// page, edge to edge under the pane's bar.
@MainActor final class PaneChatController: NSViewController {
    private let tab: WorkspaceToolTab
    private let workspace: SessionWorkspaceViewModel
    private enum Shown: Equatable { case chat(ObjectIdentifier), form(ObjectIdentifier), missing, offline, loading, empty }
    private var shown: Shown?
    private var part: NSView?
    private var observing: [Observing] = []

    init(tab: WorkspaceToolTab, workspace: SessionWorkspaceViewModel) {
        self.tab = tab
        self.workspace = workspace
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = PaintedView(.windowBackgroundColor)
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityIdentifier("workspace-chat-panel")
        observing = [
            Observing { [weak self] in self?.update() },
            // Made as the tab appears, and again when what it waits on arrives: the backend, or a
            // restored tab's chat once the list has it.
            Observing(changed: { [workspace, tab] in workspace.paneChatKey(tab) }) { [workspace, tab] _ in workspace.resumePaneChat(tab) },
        ]
    }

    private func update() {
        let chat = workspace.paneChat(for: tab)
        let next: Shown = if let live = chat?.chat?.live { .chat(ObjectIdentifier(live)) } else if let form = chat?.form { .form(ObjectIdentifier(form)) } else {
            switch workspace.paneChatPhase(tab) {
            case .missing: .missing
            case .offline: .offline
            case .loading: .loading
            case .empty: .empty
            }
        }
        guard next != shown else { return }
        shown = next
        let last = part
        part = switch next {
        case .chat: chat?.chat.map { LiveChatPage($0.live) }
        case .form: chat?.form.map { [workspace, tab] in
            PaneStartPage($0, existing: { workspace.paneExistingChats(tab) }, open: { workspace.openExistingPaneChat($0, in: tab) })
        }
        case .missing: PaneNote(symbol: WorkspaceTool.chat.symbol, title: String(localized: "Chat not found"), hint: String(localized: "This chat was deleted."))
        case .offline: PaneNote(symbol: WorkspaceTool.chat.symbol, title: String(localized: "Not connected"), hint: String(localized: "Connect to the backend to chat."))
        case .loading: ProgressNote("")
        case .empty: PaneNote(symbol: WorkspaceTool.chat.symbol, title: String(localized: "No chat yet"), hint: workspace.paneChatHint,
                              step: .init(title: String(localized: "New Chat"), identifier: "new-pane-chat") { [workspace, tab] in workspace.preparePaneChat(tab) })
        }
        part?.fill(view)
        last?.removeFromSuperview()
    }
    isolated deinit { observing.forEach { $0.end() } }
}

/// New Chat inside a tab, as New Task's Start: the question, and the composer under it, with
/// the agent and model in its row; the folder is always the session's, so it is not named. Start makes
/// the chat in the session's worktree, knowing what the session's agent knows, and sends what is typed as its first message; closing the tab is
/// how it is cancelled. Above the composer, the worktree's chats with no open tab can be reopened here.
final class PaneStartPage: StartPage {
    private let model: NewChatViewModel
    private let chats: ExistingChats
    private var observing: [Observing] = []
    private var loading: Task<Void, Never>?

    init(_ model: NewChatViewModel, existing: @escaping () -> [ChatThreadShell], open: @escaping (String) -> Void) {
        self.model = model
        chats = ExistingChats(open: open)
        let box = StartBox.chat(model, name: "pane-chat", placeholder: { AgentDrivers.of(model.agent)?.chatPlaceholder ?? String(localized: "Ask anything") })
        super.init(head: [StartQuestion(String(localized: "What should we chat about?"), size: 24, least: 0.7)], above: chats, foot: box, box: box, margin: 16)
        observing = [
            Observing { [weak self] in self?.message.look = model.message },
            Observing { [weak self] in self?.chats.show(existing()) },
        ]
        loading = Task { await model.load() }
    }
    isolated deinit {
        observing.forEach { $0.end() }
        loading?.cancel()
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window != nil { model.requestFirstFocus() } }
}

extension NewChatViewModel {
    /// What stands over the box: why it cannot start, or nothing.
    var message: ComposerMessage.Look {
        if let error { return .init(text: error, failed: true, selectable: true) }
        if let chosen = agents.first(where: { $0.cli == agent }), !chosen.usable, let note = chosen.note { return .init(text: note) }
        return .init()
    }
}

extension StartBox {
    /// The box of a new chat, New Task's or a pane's.
    static func chat(_ model: NewChatViewModel, name: String, placeholder: @escaping () -> String) -> StartBox {
        let agent = StartAgentButton(help: String(localized: "The agent and model the chat starts with"), identifier: "\(name)-agent",
                                     look: { (model.agentMark, model.agentTitle, nil) }) { AgentModelPanel.newChat(model, done: $0) }
        return StartBox(model, name: name, field: "\(name)-prompt", label: String(localized: "Start Chat"), agent: agent.button) {
            _ = agent
            return State(enabled: model.canStart, busy: model.busy || (model.loading && model.agents.isEmpty), placeholder: placeholder())
        }
    }
}

/// A start box's agent menu, kept as its model says.
@MainActor final class StartAgentButton {
    let button: ComposerAgentButton
    private var observing: Observing?

    init(help: String, identifier: String, look: @escaping () -> (agent: SessionAgent, title: String, detail: String?), panel: @escaping (_ close: @escaping () -> Void) -> NSView) {
        button = ComposerAgentButton(help: help, identifier: identifier, openLabel: String(localized: "Select effort"), content: panel)
        observing = Observing { [weak button] in
            let now = look()
            button?.show(agent: now.agent, title: now.title, detail: now.detail)
        }
    }
    isolated deinit { observing?.end() }
}

/// The worktree's chats no tab shows, as rows of Start's pickers: up to five, and past that they scroll.
private final class ExistingChats: NSStackView {
    private let open: (String) -> Void
    private let scroll = NSScrollView(), list = Flipped()
    private struct Row: Equatable { let id: String, label: String, cli: String?, asks: Bool, works: Bool }
    private var rows: [Row] = []
    private var tall: NSLayoutConstraint?
    private final class Flipped: NSStackView { override var isFlipped: Bool { true } }

    init(open: @escaping (String) -> Void) {
        self.open = open
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 4
        isHidden = true
        let title = NSTextField.line(String(localized: "Chats in This Worktree"), font: .systemFont(ofSize: 12, weight: .semibold), color: .secondaryLabelColor), inset = NSStackView(views: [title])
        inset.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 0)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 1
        list.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = list
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        [inset, scroll].forEach(addArrangedSubview)
        let tall = scroll.heightAnchor.constraint(equalToConstant: 0)
        // Sooner scrolled when the composer needs the room.
        tall.priority = .init(740)
        self.tall = tall
        NSLayoutConstraint.activate([scroll.widthAnchor.constraint(equalTo: widthAnchor), list.widthAnchor.constraint(equalTo: scroll.widthAnchor), tall,
                                     scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 35)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ chats: [ChatThreadShell]) {
        let next = chats.map { Row(id: $0.id, label: $0.label, cli: $0.cli, asks: $0.needsInput, works: $0.working) }
        guard next != rows else { return }
        rows = next
        isHidden = rows.isEmpty
        tall?.constant = CGFloat(min(rows.count, 5)) * 35
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for row in rows {
            var trailing: [NSView] = []
            if row.asks { trailing = [NSTextField.line(String(localized: "Needs input"), font: .systemFont(ofSize: 11), color: Theme.palette.warn.nsColor)] } else if row.works {
                let spinner = NSProgressIndicator.small()
                spinner.controlSize = .mini
                spinner.turn(true)
                trailing = [spinner]
            }
            let view = PickRow(.init(title: row.label, cli: row.cli ?? "", trailing: trailing), identifier: "pane-chat-existing-\(row.id)") { [open] in open(row.id) }
            list.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
    }
}
