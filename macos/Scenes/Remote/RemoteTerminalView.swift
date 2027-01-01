import AppKit

/// A paired Mac's session, opened here: its agent's terminal on that Mac, live, typed into from
/// this one. The agent runs there with that Mac's CLI and sign-ins; this Mac only attaches. The
/// terminal is one for both Macs, and as large as the one using it has room for (`fit`).
@MainActor @Observable final class RemoteTerminalModel {
    let peer: String
    let sessionID: String
    let terminal: TerminalSession
    private(set) var title: String
    private(set) var macName: String
    /// Where a shell opens there, by name.
    let folder: String
    let agent: SessionAgent
    /// The conversation as a chat over the terminal, as a session's Chat mode on this Mac is: read
    /// from that Mac's transcript, typed into its terminal here.
    private(set) var showsChat = false
    private(set) var chat: TranscriptChatModel?
    @ObservationIgnored private var retired = false
    /// Asks the app for a fresh connection, after this one failed or its terminal ended.
    /// Given why a start there failed, if it did, for the screen that follows to say.
    @ObservationIgnored var onReconnect: (_ startError: String?) -> Void = { _ in }
    /// Asks that Mac to start the session's terminal and agent there, as Reattach does, when it
    /// is not running; nothing when it is.
    @ObservationIgnored var onStart: () async throws -> Void = {}
    /// Starting it there, and why that failed.
    private(set) var starting = false
    /// Why the last start there failed, said until the next one.
    var startError: String?
    /// Makes the chat on first show; nil for a session that runs no agent.
    @ObservationIgnored var makeChat: (() -> TranscriptChatModel)?
    /// The agent's state as that Mac's app last reported it.
    @ObservationIgnored var agentState: () -> RemoteSessionStatus? = { nil }

    /// Asks that Mac to make the terminal this large.
    @ObservationIgnored var askFit: ((PtyGrid) async throws -> Void)?
    @ObservationIgnored private var fitting: Task<Void, Never>?
    @ObservationIgnored private var fitWanted = false
    /// Not asked before then: an older Cascade there refuses, and its terminal keeps that Mac's size.
    @ObservationIgnored private var fitAfter = ContinuousClock.now

    /// Has the terminal fill this view, once a resize here has settled. That Mac takes its size back when someone there
    /// uses it, and the next click or key here asks again.
    private func fit() {
        guard !retired, askFit != nil else { return }
        fitWanted = true
        guard fitting == nil else { return }
        fitting = Task { [weak self] in
            while self?.fitWanted == true {
                try? await Task.sleep(for: .milliseconds(200))
                guard let self else { return }
                fitWanted = false
                guard !retired, let askFit, .now >= fitAfter, terminal.ready, let room = terminal.roomFor, room.isUsable,
                      room != terminal.sharedGrid else { continue }
                do { try await askFit(room) } catch { fitAfter = .now + .seconds(30) }
            }
            self?.fitting = nil
        }
    }

    init(peer: String, session: WorkspaceSession, macName: String, terminal: TerminalSession) {
        self.peer = peer
        sessionID = session.id
        folder = WorkspaceTool.shellFolder(in: session.worktree)
        title = session.label
        self.macName = macName
        agent = session.agent
        self.terminal = terminal
        terminal.wantsFit = { [weak self] in self?.fit() }
    }

    /// Reads the session's tabs from that Mac: nil where there is none to ask.
    @ObservationIgnored var browserRead: RemoteBrowserRead?
    /// Opens the line to that session's simulator.
    @ObservationIgnored var simulator: RemoteLine.Open?
    /// The picked tab is its Simulator, which sends the device's own screen (`RemoteSimulatorView`) and not its picture.
    var showsSimulator: Bool {
        guard simulator != nil, let tab = browser.tab else { return false }
        return (agentState()?.tabs ?? browser.tabs).contains { $0.id == tab && $0.kind == "simulator" } || (opened?.id == tab && opened?.kind == "simulator")
    }
    /// The tab shown and its picture, while the pane is open.
    let browser = RemoteBrowserModel()
    /// Remote Access: that Mac's whole screen, which is a tab here alone, never one of the session's there (`DesktopShare`).
    let desktop = RemoteBrowserModel(tab: DesktopShare.tab, pinned: true)
    /// Remote Access picked, which shows while that Mac still shares its screen: turned off there, the tab it was on shows.
    private var picksDesktop = false
    var showsDesktop: Bool { picksDesktop && offersDesktop }
    /// That Mac says its screen may be watched: an older one does not.
    var offersDesktop: Bool { !retired && browserRead != nil && agentState()?.desktop == true }
    func showDesktop() {
        guard offersDesktop, !picksDesktop else { return }
        if let shownTab { lastTabs[shownTab.pane] = shownTab.id }
        picksDesktop = true
    }
    /// The context pane beside the terminal, with that Mac's tabs in it (`RemoteSessionPane`).
    private(set) var showsPane = false

    func setPaneShown(_ shown: Bool) {
        guard !retired, browserRead != nil, showsPane != shown else { return }
        showsPane = shown
    }

    /// The session's tabs on that Mac: as its pictures say while it sends any, else as it last reported them, with what
    /// was opened and closed from here already so.
    var tabs: [RemoteBrowserFrame.Tab] {
        let there = toldTabs.filter { !closing.contains($0.id) }
        guard let opened, !there.contains(where: { $0.id == opened.id }) else { return there }
        return there + [opened]
    }
    private var toldTabs: [RemoteBrowserFrame.Tab] {
        // No pictures come while something else is in their place (`RemoteSessionPane`), and the last one's list grows old.
        if showsPane, browser.ready, !showsSimulator, !newPage, asking == nil { return browser.tabs }
        guard let state = agentState() else { return browser.tabs }
        return state.hasTabs == false ? [] : state.tabs ?? browser.tabs
    }

    /// Asks that Mac to open or close a tab, or to send one somewhere (`AppViewModel.changeRemoteTab`).
    @ObservationIgnored var tabCommand: ((_ op: String, _ args: [String: JSONValue]) async throws -> JSONValue)?
    @ObservationIgnored var onTabError: (String) -> Void = { _ in }
    /// What may be opened there: nothing on a Mac too old to say, whose tabs are only looked at.
    var tabKinds: [String] { retired || tabCommand == nil ? [] : agentState()?.opens ?? [] }
    var canChangeTabs: Bool { !tabKinds.isEmpty }
    /// Counts the tabs opened and closed here, which the strip slides for.
    private(set) var tabEdits = 0
    /// Closed here: left out of what that Mac lists until its list is without them.
    private var closing: Set<String> = []
    @ObservationIgnored private var askingToClose: Set<String> = []
    /// Opened here, and not in that Mac's list yet.
    private var opened: RemoteBrowserFrame.Tab?
    private(set) var openingTab = false
    /// An address is being typed for a page not opened yet.
    private(set) var newPage = false
    /// There is no tab there to ask for pictures of. One a session was started from has no name until it is looked at.
    var showsNoTab: Bool { canChangeTabs && tabs.isEmpty && (!closing.isEmpty || agentState()?.hasTabs == false) }
    /// Where the shown tab is, if it is a page: known by its tab, so that the row does not come and go with the pictures.
    var showsAddress: Bool { canChangeTabs && (newPage || asking == nil && shownTab?.kind == "page") }
    /// Web Page, Terminal or Simulator was picked where there is none: its empty page is shown, and nothing opened there until its button is pressed.
    private(set) var asking: PaneKind?
    private static func asks(_ kind: PaneKind) -> Bool { kind == .web || kind == .terminal || kind == .simulator }

    func setNewPage(_ on: Bool) {
        guard newPage != on, !on || canChangeTabs else { return }
        newPage = on
        if on { (asking, picksDesktop) = (nil, false) }
    }

    /// Back to the page before, or the last one there is; with none, to the empty page.
    func leaveNewPage() {
        guard newPage else { return }
        newPage = false
        guard shownTab?.pane != .web else { return }
        if let page = tabs.last(where: { $0.pane == .web }) { select(page.id) } else { asking = .web }
    }

    // MARK: The pane's kinds, as this Mac's own strip has them (`PaneTabStrip`)

    var shownTab: RemoteBrowserFrame.Tab? { tabs.first { $0.id == browser.tab } }
    /// The kind on show.
    var kind: PaneKind? { showsDesktop ? nil : newPage ? .web : asking ?? shownTab?.pane }
    /// Those with a tab there, and those one may be opened of.
    var kinds: [PaneKind] {
        let there = Set(tabs.map(\.pane)), offered = newTabKinds
        return PaneKind.allCases.filter { there.contains($0) || offered.contains($0) }
    }
    /// The tab of each kind shown last.
    @ObservationIgnored private var lastTabs: [PaneKind: String] = [:]
    func select(_ tab: String) {
        if let shownTab, !picksDesktop { lastTabs[shownTab.pane] = shownTab.id }
        (newPage, asking, picksDesktop) = (false, nil, false)
        browser.select(tab)
    }
    /// The kind's tab shown last, or its first one, opened there.
    func showKind(_ kind: PaneKind) {
        guard kind != self.kind else { return }
        let there = tabs.filter { $0.pane == kind }
        if let tab = there.first(where: { $0.id == lastTabs[kind] }) ?? there.first { return select(tab.id) }
        guard newTabKinds.contains(kind) else { return }
        if let shownTab, !picksDesktop { lastTabs[shownTab.pane] = shownTab.id }
        (newPage, picksDesktop) = (false, false)
        asking = Self.asks(kind) ? kind : nil
        if asking == nil { newTab(kind) }
    }

    func openTab(_ kind: String, address: String? = nil) {
        guard canChangeTabs, !openingTab, let tabCommand else { return }
        openingTab = true
        var args: [String: JSONValue] = ["kind": .string(kind)]
        if let address { args["address"] = .string(address) }
        Task { [weak self] in
            do {
                let tab = try await tabCommand("open-tab", args).decode(RemoteBrowserFrame.Tab.self)
                guard let self, !retired else { return }
                (openingTab, newPage, asking) = (false, false, nil)
                tabEdits += 1
                closing.remove(tab.id)
                opened = tab
                settleTabs()
                browser.select(tab.id)
            } catch {
                guard let self, !retired else { return }
                openingTab = false
                onTabError(error.localizedDescription)
            }
        }
    }

    func closeTab(_ id: String) {
        guard canChangeTabs, let tabCommand, let kind = tabs.first(where: { $0.id == id })?.pane else { return }
        closing.insert(id)
        askingToClose.insert(id)
        if opened?.id == id { opened = nil }
        tabEdits += 1
        // As in a pane here (`WorkspaceContext.closeByHand`): the last of its kind takes its place, and with none left the kind's empty page. A kind
        // none may be opened of from here has none. Asked first, so that no picture is of one that is gone.
        let shown = browser.tab == id
        if shown {
            let empty = Self.asks(kind) && newTabKinds.contains(kind)
            if let next = tabs.last(where: { $0.pane == kind }) ?? (empty ? nil : tabs.last) { browser.select(next.id) } else { browser.forgetTab() }
            if empty, browser.tab == nil { asking = kind }
        }
        Task { [weak self] in
            do {
                _ = try await tabCommand("close-tab", ["tab": .string(id)])
                self?.askingToClose.remove(id)
                self?.settleTabs()
            } catch {
                guard let self, !retired else { return }
                askingToClose.remove(id)
                closing.remove(id)
                tabEdits += 1
                if shown { select(id) }
                onTabError(error.localizedDescription)
            }
        }
    }

    /// Back, forward, reload, stop, or to an address, of the page that is shown.
    func go(_ to: String, address: String? = nil) {
        guard canChangeTabs, let tabCommand, let tab = browser.tab else { return }
        var args: [String: JSONValue] = ["tab": .string(tab), "to": .string(to)]
        if let address { args["address"] = .string(address) }
        Task { [weak self] in
            do { _ = try await tabCommand("go-tab", args) } catch { self?.onTabError(error.localizedDescription) }
        }
    }

    /// That Mac's list as it now is: what it says of a tab changed here is what holds from then on.
    func settleTabs() {
        let there = Set(toldTabs.map(\.id))
        let left = closing.filter { there.contains($0) || askingToClose.contains($0) }
        if left != closing { closing = left }
        if let id = opened?.id, there.contains(id) { opened = nil }
        // One was opened there while it was asked for here.
        if let asking, let tab = tabs.first(where: { $0.pane == asking }) { select(tab.id) }
    }

    /// Before the pane asks for pictures again: the tab it was on may have been closed there meanwhile, and would be
    /// refused for as long as it was asked for.
    func checkTab() {
        guard let tab = browser.tab, tab != opened?.id, let there = agentState()?.tabs, !there.contains(where: { $0.id == tab }) else { return }
        browser.forgetTab()
    }

    /// The pane as `previous` had it: a connection made again is the same screen.
    func takePane(from previous: RemoteTerminalModel) {
        guard previous.showsPane else { return }
        if let tab = previous.browser.tab { browser.select(tab) }
        picksDesktop = previous.picksDesktop
        setPaneShown(true)
    }

    var canShowChat: Bool { !retired && makeChat != nil }
    static let chatModePrefix = "remote.chatMode."
    private var chatModeKey: String { "\(Self.chatModePrefix)\(peer).\(sessionID)" }
    /// Chat or Terminal, as last chosen for this session here.
    var chosenChat: Bool { UserDefaults.standard.bool(forKey: chatModeKey) }

    func setChatShown(_ shown: Bool) {
        guard canShowChat else { return }
        UserDefaults.standard.set(shown, forKey: chatModeKey)
        if shown, chat == nil { chat = makeChat?() }
        terminal.coveredByChat = shown
        if showsChat != shown { showsChat = shown }
    }

    func takeUnsent(from previous: TranscriptChatModel) {
        guard canShowChat, previous.hasUnsent else { return }
        if chat == nil { chat = makeChat?() }
        chat?.takeUnsent(from: previous)
    }

    func update(session: WorkspaceSession, macName: String) {
        guard !retired else { return }
        if title != session.label { title = session.label }
        if self.macName != macName { self.macName = macName }
    }

    func setStyle(_ style: TerminalStyle) {
        guard !retired else { return }
        terminal.presentation.style = style
    }

    /// Whether this connection is over and will not come back by itself: it failed, or the
    /// terminal there ended. A new model attaches again.
    var isOver: Bool {
        switch terminal.connectionState {
        case .reconnecting: return false
        case .exited, .disconnected: return true
        default: return terminal.error != nil
        }
    }

    /// Never attached: the session is not running there, so it is started first.
    var neverAttached: Bool { terminal.shellPID == nil }

    /// A task change can arrive before the host creates its replacement PTY.
    /// Retry a failed attach once for each new live run, without starting a shell.
    @ObservationIgnored var attemptedRun: String?
    var availableRun: String? {
        guard let state = agentState(), state.live, state.cli == agent.rawValue,
              let run = state.runID, !run.isEmpty else { return nil }
        return run
    }

    var replacementRun: String? {
        guard !retired, !starting, isOver, let run = availableRun,
              run != terminal.termID, run != attemptedRun else { return nil }
        return run
    }

    func reattachIfReady() {
        guard let run = replacementRun else { return }
        attemptedRun = run
        onReconnect(nil)
    }

    /// Starts the session there if it is not running, then attaches afresh.
    func reconnect() {
        guard !retired, !starting else { return }
        starting = true; startError = nil
        Task { [weak self] in
            guard let self else { return }
            // Running there, as that Mac says, it is only attached to again.
            if agentState()?.live != true {
                do { try await onStart() } catch { startError = error.localizedDescription }
            }
            starting = false
            // Attached afresh even when the start failed: an older Cascade there cannot be asked
            // to start it, and may yet run it; attaching says why when it does not.
            guard !retired else { return }
            onReconnect(startError)
        }
    }

    /// The session or its Mac is gone: the connection ends and the model is done.
    func retire() {
        guard !retired else { return }
        retired = true
        showsPane = false
        browserRead = nil
        tabCommand = nil
        askFit = nil
        chat?.retire()
        terminal.disconnect()
    }
}

@MainActor final class RemoteTerminalController: NSViewController {
    let model: RemoteTerminalModel
    private let terminal: TerminalPaneController
    private var chat: TranscriptChatOverlay?
    private let foot = ClearStack()
    private let failure = NSTextField.note(font: .preferredFont(forTextStyle: .caption1), color: Theme.palette.danger.nsColor)
    private lazy var again = PressButton("") { [model] in model.reconnect() }
    private var observing: [Observing] = []

    init(_ model: RemoteTerminalModel) {
        self.model = model
        terminal = TerminalPaneController(session: model.terminal)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityIdentifier("remote-terminal")
        addChild(terminal)
        terminal.view.fill(view)
        failure.alignment = .center
        foot.orientation = .vertical
        foot.spacing = 8
        foot.detachesHiddenViews = true
        [failure, again].forEach(foot.addArrangedSubview)
        foot.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(foot)
        NSLayoutConstraint.activate([foot.centerXAnchor.constraint(equalTo: view.centerXAnchor), foot.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -16),
                                     foot.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -32)])
        observing = [
            Observing { [weak self] in self?.update() },
            Observing(reading: { [model] in model.replacementRun }) { [model] _ in model.reattachIfReady() },
        ]
    }

    private func update() {
        let next = model.showsChat ? model.chat : nil
        if next !== chat?.chat {
            chat?.leave()
            chat?.removeFromSuperview()
            chat = next.map { [model] next in
                TranscriptChatOverlay(chat: next, workspace: nil, agent: model.agent) {
                    let state = model.agentState()
                    return .init(busy: state?.busy == true, idle: state?.idle == true, asking: state?.asking ?? state?.needsInput ?? false)
                }
            }
            if let chat {
                chat.frame = view.bounds
                chat.autoresizingMask = [.width, .height]
                view.addSubview(chat, positioned: .below, relativeTo: foot)
            }
        }
        foot.isHidden = !model.isOver
        failure.stringValue = model.startError ?? ""
        failure.isHidden = model.startError == nil
        again.title = model.neverAttached ? String(localized: "Start on \(model.macName)") : String(localized: "Reconnect")
        again.describe(again.title, identifier: "remote-terminal-reconnect")
        again.isEnabled = !model.starting
    }
    isolated deinit { observing.forEach { $0.end() } }
}

extension RemoteTerminalModel: HashableObject {}
