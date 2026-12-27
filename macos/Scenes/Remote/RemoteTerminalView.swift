import SwiftUI

/// A paired Mac's session, opened here: its agent's terminal on that Mac, live, typed into from
/// this one. The agent runs there with that Mac's CLI and sign-ins; this Mac only attaches. The
/// terminal keeps that Mac's size, so the view shows it as large as it is there.
@MainActor @Observable final class RemoteTerminalModel {
    let peer: String
    let sessionID: String
    let terminal: TerminalSession
    private(set) var title: String
    private(set) var macName: String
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

    init(peer: String, session: WorkspaceSession, macName: String, terminal: TerminalSession) {
        self.peer = peer
        sessionID = session.id
        title = session.label
        self.macName = macName
        agent = session.agent
        self.terminal = terminal
    }

    /// Reads the session's tabs from that Mac: nil where there is none to ask.
    @ObservationIgnored var browserRead: RemoteBrowserRead?
    /// The tab shown and its picture, while the pane is open.
    let browser = RemoteBrowserModel()
    /// The context pane beside the terminal, with that Mac's tabs in it (`RemoteSessionPane`).
    private(set) var showsPane = false

    func setPaneShown(_ shown: Bool) {
        guard !retired, browserRead != nil, showsPane != shown else { return }
        showsPane = shown
    }

    /// The session's tabs on that Mac: as its pictures say while it sends any, else as it last reported them.
    var tabs: [RemoteBrowserFrame.Tab] {
        if showsPane, browser.ready { return browser.tabs }
        return agentState()?.tabs ?? browser.tabs
    }

    /// Before the pane asks for pictures again: the tab it was on may have been closed there meanwhile, and would be
    /// refused for as long as it was asked for.
    func checkTab() {
        guard let tab = browser.tab, let there = agentState()?.tabs, !there.contains(where: { $0.id == tab }) else { return }
        browser.forgetTab()
    }

    /// The pane as `previous` had it: a connection made again is the same screen.
    func takePane(from previous: RemoteTerminalModel) {
        guard previous.showsPane else { return }
        if let tab = previous.browser.tab { browser.select(tab) }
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
        chat?.retire()
        terminal.disconnect()
    }
}

struct RemoteTerminalView: View {
    let model: RemoteTerminalModel

    var body: some View {
        TerminalPane(session: model.terminal)
            .allowsHitTesting(!model.showsChat)
            .overlay(alignment: .top) {
                if model.showsChat, let chat = model.chat {
                    let state = model.agentState()
                    TranscriptChatOverlay(chat: chat, workspace: nil, agent: model.agent, busy: state?.busy == true, idle: state?.idle == true,
                                          asking: state?.asking ?? state?.needsInput ?? false, startedAt: nil, active: true)
                }
            }
            .overlay(alignment: .bottom) {
                if model.isOver {
                    VStack(spacing: 8) {
                        if let error = model.startError {
                            Text(error).font(.caption).foregroundStyle(Theme.danger)
                        }
                        Button(model.neverAttached ? String(localized: "Start on \(model.macName)") : String(localized: "Reconnect")) {
                            model.reconnect()
                        }
                        .disabled(model.starting)
                        .accessibilityIdentifier("remote-terminal-reconnect")
                    }
                    .padding(16)
                }
            }
            .onChange(of: model.replacementRun, initial: true) { model.reattachIfReady() }
            .accessibilityIdentifier("remote-terminal")
    }
}

extension RemoteTerminalModel: HashableObject {}
