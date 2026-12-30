import Darwin
import Foundation
import Observation

@MainActor @Observable
final class TerminalSession: Identifiable {
    let id = UUID()
    let pairKey: String
    let cwd: String
    let paired: Bool
    @ObservationIgnored private(set) var presentation: TerminalPaneViewModel!
    private(set) var surface = TerminalViewState()
    private(set) var surfaceGeneration = UUID() { didSet { presentation?.surfaceChanged() } }
    enum ConnectionState: Equatable {
        case connecting, restoring, connected, reconnecting, disconnected, exited(Int?)

        var isLive: Bool {
            switch self {
            case .disconnected, .exited: false
            default: true
            }
        }
        var title: String {
            switch self {
            case .connecting: String(localized: "Connecting")
            case .restoring: String(localized: "Restoring terminal")
            case .connected: String(localized: "Connected")
            case .reconnecting: String(localized: "Reconnecting")
            case .disconnected: String(localized: "Disconnected")
            case .exited(let code):
                if let code { String(localized: "Exited (\(code))") }
                else { String(localized: "Exited") }
            }
        }
    }
    private(set) var connectionState = ConnectionState.connecting
    var status: String { connectionState.title }
    var isLive: Bool { connectionState.isLive }
    private(set) var error: String? { didSet { if oldValue != error { noticeDismissed = false } } }
    private(set) var shellPID: UInt32?
    private(set) var termID: String?
    let agentTurns = AgentTurnTracker()
    /// Only the leased right-panel terminal keeps drawing when its host window is hidden.
    @ObservationIgnored weak var captureViewport: BrowserViewport?
    let chatInput = SessionInput()
    let lineInput = SessionInput()
    /// Keeps the agent's own prompt and `chatInput` the same, once it is told to begin (`mirrorPrompt`).
    @ObservationIgnored private(set) lazy var promptMirror = PromptMirror(input: chatInput, prompt: .init(
        read: { [weak self] in await self?.promptField(written: $0) },
        type: { [weak self] keys in
            guard let self else { throw PtyError.closed }
            let target = try await draftDestination(atPrompt: true)
            // With the agent gone, its shell would take them.
            guard !target.process.atShell else { throw PtyError.closed }
            try await writeDraft(keys, part: nil, to: target, atPrompt: true)
        },
        keysToEnd: { [weak self] text in AgentDrivers.of(self?.promptAgent)?.keysToEnd(of: text) }))
    /// What its agent asks in the terminal alone, told to every screen (`mirrorPrompt`).
    @ObservationIgnored private(set) lazy var screenAsks = ScreenAsks(
        read: { [weak self] in
            guard let self, ready, let driver = AgentDrivers.of(promptAgent) else { return nil }
            return await liveGridText().flatMap { driver.screenPrompt($0.components(separatedBy: "\n")) }
        },
        type: { [weak self] in try await self?.answerPrompt($0) },
        rested: { [weak self] in self?.pipe.outputRested() ?? true })

    /// A key of the person's answer, for the agent alone.
    private func answerPrompt(_ keys: String) async throws {
        guard ready, let client, let termID else { throw PtyError.closed }
        let process = try await foregroundProcess()
        guard !process.atShell, let group = process.pgid, launchedAgentForeground == nil || launchedAgentForeground?.pgid == group,
              self.client === client, self.termID == termID else { throw PtyError.closed }
        let _: Bool? = try await client.request(.init(op: "write", term: termID, data: keys, foregroundPgid: group))
    }
    /// Whose prompt it shows: the agent this app launched, or the session's, running since before the app was.
    private var promptAgent: String? { launchedAgent ?? sessionAgent }
    @ObservationIgnored private var sessionAgent: String?
    @ObservationIgnored private(set) lazy var dictation = TerminalDictation(session: self)
    /// Everything there is to tell over the terminal, together. `dismissNotice` hides it without clearing `error`/`styleError`
    /// themselves; a new error or style issue (a changed value, not just a re-set) shows it again.
    var notice: String? {
        guard !noticeDismissed else { return nil }
        let messages = [error, styleError, inputNotice].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }
    /// The prompt is in sight, and what is dictated or drafted can go to it.
    var takesWords: Bool { ready && notice == nil && !coveredByChat }
    var agentBusy: Bool { agentTurns.busy }
    /// When this app started the agent in a shell it created. A startup question (trust this
    /// folder, review hooks) comes before the agent's prompt, so until the agent is seen there
    /// since, the chat holds a message rather than type it into that question. Nil for a shell
    /// that was already running.
    private(set) var agentStartedAt: Date?
    /// The session's chat is drawn over this terminal, which then never takes the keyboard.
    var coveredByChat = false {
        didSet {
            guard coveredByChat, let view = platformView, view.window?.firstResponder === view else { return }
            view.window?.makeFirstResponder(nil)
        }
    }
    /// Between turns by the agent's own hooks: linked to its shell, and heard at its prompt with
    /// no turn open since. An agent whose hooks it has not heard is never idle.
    var agentIdle: Bool { termID != nil && agentTurns.idle }
    private(set) var ready = false
    private(set) var style = TerminalStyle()
    /// Everything in the current style that did not apply, joined for display. Never fatal.
    private(set) var styleError: String? { didSet { if oldValue != styleError { noticeDismissed = false } } }
    /// Hides the notice banner without touching `error`/`styleError` themselves — those still
    /// drive reconnect logic. A new error or style issue (a value change, not just an in-place
    /// re-set) un-dismisses it.
    private(set) var noticeDismissed = false
    private(set) var inputNotice: String?

    private func inputBusy() { showInputNotice(PtyError.inputBusy.localizedDescription) }

    /// Says over the terminal why something was not typed into it.
    func showInputNotice(_ text: String) {
        inputNotice = text
        noticeDismissed = false
    }
    @ObservationIgnored private var pipe: TerminalPipe!
    /// The NSView OpenCode draws into. The view owns the surface — grid, scrollback,
    /// parser — so the session keeps it alive across its page mounting it and taking it
    /// down again as the sidebar selection moves; a fresh view per mount would start an
    /// empty terminal. One per `surfaceGeneration`, mirroring how `BrowserPage` keeps its
    /// `WKWebView`.
    @ObservationIgnored private var platformView: WorkspaceTerminalView?
    @ObservationIgnored private(set) var client: PtydClient?
    @ObservationIgnored private var host: PtydHost?
    @ObservationIgnored private var hello: PtyHello?
    @ObservationIgnored private(set) var started = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var startTask: Task<Void, Never>?
    @ObservationIgnored private var launchTask: Task<Void, Never>?
    var checkingLaunch: Bool { launchTask != nil }
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var commandWrites = 0
    @ObservationIgnored private let configuration: PtydConfiguration?
    @ObservationIgnored private let configurationProvider: @Sendable () throws -> PtydConfiguration
    @ObservationIgnored private let shellPath: String?
    var outputDiagnostics: TerminalPipe.Diagnostics { pipe.diagnostics }
    /// A link the person clicked in this terminal.
    @ObservationIgnored var openLink: (String, String, Bool) -> Void = { _, _, _ in }
    /// A link a program in this terminal opened by itself (its `BROWSER`), which nobody clicked.
    @ObservationIgnored var programOpenedLink: (String) -> Void = { _ in }
    @ObservationIgnored var onCreated: ((TerminalSession) async throws -> Void)?
    /// Called once a shell that was already running is attached: after a relaunch, or a lost
    /// connection. What it did meanwhile was not seen here.
    @ObservationIgnored var onReattached: ((TerminalSession) async -> Void)?
    /// The command a new shell starts with, worked out before the shell exists. The daemon runs
    /// it once the shell's startup files have loaded, instead of it being typed ahead of a prompt.
    @ObservationIgnored var startupCommand: (() async throws -> String?)?
    /// Called as soon as the daemon has created a shell running `startupCommand`, before it is
    /// attached: whatever the command started is running from here on, attached or not.
    @ObservationIgnored var startupCommandStarted: (() async -> Void)?
    /// The CLI this app launched in it, by its driver's id.
    @ObservationIgnored var launchedAgent: String?
    /// Snapshot of this process's launch. A reattached process can have an unknown login.
    @ObservationIgnored var launchedAccount: SessionAccount?
    @ObservationIgnored var launchedAgentForeground: ForegroundProcess?
    /// Another Mac's session terminal, reached through a socket the backend relays to that Mac's
    /// daemon (`RemoteServing.openTerminal`), asked for again on each connect: this session only
    /// attaches to the terminal there and types into it. It never creates one, and never changes
    /// its colours, which stay that Mac's, or its size by itself: that is asked of that Mac's app (`wantsFit`).
    @ObservationIgnored var remote: RemoteTerminalSource?
    /// Another Mac's terminal is attached, used or measured anew here, and may not be the size this view has room for.
    @ObservationIgnored var wantsFit: () -> Void = {}
    /// The grid this view has room for, while it is in a window, and the one the terminal has.
    var roomFor: PtyGrid? {
        guard let view = surface.attachedPlatformView, view.window != nil else { return nil }
        return view.grid.map { PtyGrid(cols: $0.cols, rows: $0.rows) }
    }
    var sharedGrid: PtyGrid? { pipe.sharedGrid }

    /// Makes this Mac's terminal as large as the paired Mac using it has room for, until someone here opens it,
    /// clicks or types in it: a terminal is the size of whoever uses it.
    func fit(_ grid: PtyGrid) { surface.fitted = (grid.cols, grid.rows) }

    init(pairKey: String = "native-terminal-spike", cwd: String = FileManager.default.homeDirectoryForCurrentUser.path, paired: Bool = false,
         configuration: PtydConfiguration? = nil, shellPath: String? = nil,
         configurationProvider: @escaping @Sendable () throws -> PtydConfiguration = { try .current() }) {
        self.pairKey = pairKey
        self.cwd = cwd
        self.paired = paired
        self.configuration = configuration
        self.configurationProvider = configurationProvider
        self.shellPath = shellPath
        makeSurface()
        presentation = TerminalPaneViewModel(session: self)
    }

    private func makeSurface() {
        let wasVisible = surface.isSurfaceVisible, fitted = surface.fitted
        surfaceGeneration = UUID()
        let generation = surfaceGeneration
        platformView = nil
        surface = TerminalViewState()
        surface.style = style
        styleError = style.issues.isEmpty ? nil : style.issues.joined(separator: " ")
        surface.isSurfaceVisible = wasVisible
        surface.fitted = fitted
        surface.onUse = { [weak self] in if let self, remote != nil, ready { wantsFit() } }
        inputNotice = nil
        pipe = TerminalPipe(onBusy: { [weak self] in
            Task { @MainActor in
                guard let self, self.surfaceGeneration == generation else { return }
                self.inputBusy()
            }
        }, onError: { [weak self] text in
            Task { @MainActor in
                guard let self, self.surfaceGeneration == generation else { return }
                self.setError(text, prefer: true)
            }
        }, onExit: { [weak self] code in
            Task { @MainActor in
                guard let self, self.surfaceGeneration == generation else { return }
                self.connectionState = .exited(Int(code)); self.ready = false
                self.agentTurns.invalidate()
            }
        })
        if followsPrompt { followPipe() }
        surface.pipe = pipe
        surface.makePlatformView = { [weak self] in
            if let view = self?.platformView { return view }
            let view = WorkspaceTerminalView(frame: .zero)
            view.openLink = { [weak self] raw, directory, external in
                guard let self, self.surfaceGeneration == generation else { return }
                self.openLink(raw, directory ?? self.shellDirectory ?? self.cwd, external)
            }
            view.refusesFocus = { [weak self] in self?.coveredByChat == true }
            view.visibilityChanged = { [weak self] in
                guard let self, self.surfaceGeneration == generation else { return }
                self.presentation?.surfaceChanged()
            }
            self?.platformView = view
            VoiceTerminals.register(view, text: { [weak self] in await self?.viewportText() }, asking: { [weak self] in self?.agentTurns.mayBeAsking ?? false }) { [weak self] in try await self?.writeAgentInput($0) }
            return view
        }
    }

    /// Stock shells need not emit OSC 7. Look up the live local shell only
    /// when a link is opened, including after reattaching to the same PID.
    var shellDirectory: String? {
        guard remote == nil, ready, let shellPID, let pid = Int32(exactly: shellPID) else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        return withUnsafeBytes(of: info.pvi_cdir.vip_path) { bytes in
            guard bytes.first == 47 else { return nil }
            return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    func setStyle(_ value: TerminalStyle) {
        guard style != value else { return }
        style = value
        surface.style = value
        styleError = value.issues.isEmpty ? nil : value.issues.joined(separator: " ")
    }

    func start() async {
        guard !started, !stopped else { return }
        started = true
        let task = Task {
            do { try await connect(reconnecting: false) }
            catch { setError(error.localizedDescription); pipe.close(); client?.close() }
        }
        startTask = task
        await task.value
    }

    private func connect(reconnecting: Bool) async throws {
        let generation = surfaceGeneration
        // A mounted Rune pane supplies the stream and measured grid.
        for _ in 0..<500 where !pipe.hasStream {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard pipe.hasStream else { throw PtyError.connection(String(localized: "OpenCode could not create the Metal surface.")) }
        let remote = self.remote
        let config = remote == nil ? try configuration ?? configurationProvider() : nil
        let host = config.map { PtydHost(configuration: $0) }
        self.host = host
        let pipe = self.pipe!
        let client = PtydClient(onEvent: { pipe.receive($0) }, onDisconnect: { [weak self] failure in
            let inputWasIdle = pipe.freezeForReconnect()
            Task { @MainActor in
                guard let self, self.surfaceGeneration == generation else { return }
                self.connectionLost(failure, inputWasIdle: inputWasIdle)
            }
        })
        self.client = client
        // Reconnect only to the existing daemon. Never spawn a replacement
        // daemon or shell to hide the loss of the original process.
        if let remote {
            let socket: String
            do { socket = try await remote.socket() }
            // The other Mac not answering yet is a lost connection, retried as one is; a first
            // connect says why.
            catch where reconnecting { throw PtyError.closed }
            hello = try await client.connect(path: socket)
        }
        else if let config, let host {
            if reconnecting { hello = try await client.connect(path: config.socketPath) }
            else { hello = try await host.connect(client: client) }
        }
        try hello?.validateByteTransport()
        try hello?.validateInputAcknowledgements()
        try hello?.validateSnapshots()
        let negotiated: PtyHello = try await client.request(.init(op: "hello", dataEncoding: "base64",
                                                                  snapshotRevision: PtySnapshot.revision))
        try negotiated.validateSnapshots()
        try Task.checkCancellation()
        let terminals: [PtyInfo] = try await client.request(.init(op: "list"))
        let info: PtyInfo
        let created: Bool
        if reconnecting {
            guard let existing = terminals.first(where: { $0.id == termID && $0.pid == shellPID }) else {
                throw PtyError.connection(String(localized: "The original terminal is no longer running. Automatic reconnect did not create a replacement shell."))
            }
            info = existing
            created = false
        } else if let existing = terminals.first(where: { $0.pairKey == pairKey && $0.paired == paired }) {
            info = existing
            created = false
        } else if let remote {
            throw PtyError.connection(String(localized: "This session's terminal is not running on \(remote.name). Start it there."))
        } else {
            let geometry = try await pipe.measuredGeometry()
            let command = try await startupCommand?()
            if command != nil { try negotiated.validateStartupCommand() }
            try Task.checkCancellation()
            info = try await client.request(.init(op: "create", opts: .init(
                cwd: cwd, shell: shellPath, paired: paired, pairKey: pairKey,
                geometry: geometry,
                startupCommand: command, theme: pipe.currentTheme)))
            created = true
            if command != nil { agentStartedAt = Date(); await startupCommandStarted?() }
        }
        shellPID = info.pid
        if termID != info.id { chatInput.reset(); lineInput.reset() }
        termID = info.id
        agentTurns.bind(terminalID: info.id)
        pipe.bind(client: client, id: info.id, guest: remote != nil)
        if remote == nil { try await pipe.synchronizeGrid() }
        connectionState = .restoring
        let snapshot = try await PtySnapshotDownloader(client: client).fetch(term: info.id)
        try await pipe.attach(snapshot) { [weak self] in
            Task { @MainActor in
                guard let self, self.started, self.surfaceGeneration == generation, self.error == nil else { return }
                self.connectionState = .connected
                self.ready = true
                self.presentation.becameReady()
                self.promptMirror.renew()
                // One that was up before this app was prints nothing more.
                self.screenAsks.outputCame()
                if self.remote != nil { self.wantsFit() }
                if !created, let onReattached = self.onReattached {
                    Task { await onReattached(self) }
                }
                if created, let onCreated = self.onCreated {
                    self.launchTask = Task {
                        defer { self.launchTask = nil }
                        do {
                            try await onCreated(self)
                        } catch { if !Task.isCancelled, self.error == nil { self.error = error.localizedDescription } }
                    }
                }
            }
        }
        try await waitUntilReady()
    }

    private func connectionLost(_ failure: PtyError, inputWasIdle: Bool) {
        guard !stopped else { return }
        agentTurns.invalidate()
        let wasReady = ready
        ready = false
        // The current attempt observes its closed pipeline and handles retry.
        guard reconnectTask == nil else { return }
        guard wasReady, failure.permitsReconnect, inputWasIdle,
              commandWrites == 0, launchTask == nil else {
            setError(inputWasIdle ? failure.localizedDescription :
                String(localized: "Terminal disconnected while input or attachment was unsettled. Earlier input may have been sent. Check the shell before reattaching."))
            return
        }
        connectionState = .reconnecting
        reconnectTask = Task {
            defer { reconnectTask = nil }
            for delay in [250, 500, 1000, 2000, 4000] {
                do {
                    try await Task.sleep(for: .milliseconds(delay))
                    try Task.checkCancellation()
                    guard !stopped else { return }
                    error = nil
                    makeSurface()
                    try await connect(reconnecting: true)
                    return
                } catch {
                    pipe.close()
                    guard !Task.isCancelled, !stopped else { return }
                    if (error as? PtyError)?.permitsReconnect != true {
                        setError(error.localizedDescription)
                        return
                    }
                    if delay == 4000 { setError(error.localizedDescription) }
                    else { connectionState = .reconnecting }
                }
            }
        }
    }

    /// Clears the banner only. The connection keeps whatever state it was in — `error` and
    /// `styleError` are left set. A later failure or a reconnect (a change to either value)
    /// shows the banner again.
    func dismissNotice() {
        inputNotice = nil
        noticeDismissed = true
    }

    private func setError(_ text: String, prefer: Bool = false) {
        // Closing a failed pipeline also reports a socket disconnect; preserve
        // the actionable root cause (for example truncated restoration).
        if error == nil || prefer { error = text }
        connectionState = .disconnected
        ready = false
        agentTurns.invalidate()
    }

    func disconnect() {
        // This object owns one connection/surface generation. A delayed ready
        // callback must not reactivate it after its owner removes the pane.
        stopped = true
        agentTurns.invalidate()
        screenAsks.close()
        reconnectTask?.cancel()
        started = false
        pipe.close()
        ready = false
        // The app reads semantic connection state: a stopped terminal must not look
        // like one still attaching.
        connectionState = .disconnected
    }

    func stopConnecting() async {
        stopped = true
        started = false
        launchTask?.cancel()
        startTask?.cancel()
        reconnectTask?.cancel()
        // A create already sent may still be completing in the daemon. Await its
        // reply before closing the transport so Quit can account for that shell.
        await startTask?.value
        await reconnectTask?.value
        await launchTask?.value
        disconnect()
    }

    func submit(_ line: String) async throws {
        guard ready, let client, let termID else { throw PtyError.closed }
        guard !line.contains("\n"), !line.contains("\r"), !line.contains("\0") else {
            throw PtyError.connection(String(localized: "Terminal commands must contain a single line."))
        }
        commandWrites += 1
        defer { commandWrites -= 1 }
        guard try await atShell() else { throw PtyError.connection(String(localized: "The terminal is busy. Return to its shell before launching a command.")) }
        try Task.checkCancellation()
        do {
            let _: Bool? = try await client.request(.init(op: "write", term: termID, data: line))
            try await Task.sleep(for: .milliseconds(60))
            let _: Bool? = try await client.request(.init(op: "write", term: termID, data: "\r"))
        } catch PtyError.inputBusy {
            inputBusy()
            throw PtyError.inputBusy
        } catch {
            setError(String(localized: "Command delivery was interrupted. Earlier input may have been sent. Check the shell before reattaching."), prefer: true)
            throw error
        }
    }

    /// Types at the agent's own prompt: slash commands, and key presses in a menu one of them
    /// opened. The mirror image of `submit`: it refuses at the shell, where a slash command
    /// would run as a path.
    func submitToAgent(_ inputs: [AgentInput]) async throws {
        // Typed after a draft, a command would be sent with it as a message.
        await promptMirror.hold()
        defer { promptMirror.release() }
        guard ready, let client, let termID else { throw PtyError.closed }
        let texts = inputs.map { input in switch input { case .line(let text), .key(let text): text } }
        guard texts.allSatisfy({ !$0.contains("\n") && !$0.contains("\r") && !$0.contains("\0") }) else {
            throw PtyError.connection(String(localized: "Agent commands must contain a single line."))
        }
        let writes = try inputs.map { input in switch input { case .line(let text): try Self.paste(text); case .key(let key): key } }
        guard commandWrites == 0 else { throw BackendError.operation(String(localized: "Another terminal command is being delivered.")) }
        commandWrites += 1
        defer { commandWrites -= 1 }
        guard try await !atShell() else { throw PtyError.connection(String(localized: "No agent is running in this terminal.")) }
        try Task.checkCancellation()
        for (index, input) in inputs.enumerated() {
            // The agent redraws after each command or choice; typing into the redraw drops keys.
            if index > 0 { try await Task.sleep(for: .milliseconds(700)) }
            let _: Bool? = try await client.request(.init(op: "write", term: termID, data: writes[index]))
            guard case .line = input else { continue }
            try await Task.sleep(for: Self.linePasteSettles)
            let _: Bool? = try await client.request(.init(op: "write", term: termID, data: "\r"))
        }
    }

    func atShell() async throws -> Bool {
        struct Foreground: Decodable, Sendable { let atShell: Bool }
        guard ready, let client, let termID else { throw PtyError.closed }
        let result: Foreground = try await client.request(.init(op: "foreground", term: termID))
        return result.atShell
    }

    struct ForegroundProcess: Decodable, Equatable, Sendable {
        let atShell: Bool
        let process: String
        var processPath: String?
        var pgid: Int32?
    }
    func foregroundProcess() async throws -> ForegroundProcess {
        guard ready, let client, let termID else { throw PtyError.closed }
        return try await client.request(.init(op: "foreground", term: termID))
    }
    func writeAgentInput(_ data: String, agentPgid: Int32? = nil) async throws {
        guard ready, let client, let termID else { throw PtyError.closed }
        guard commandWrites == 0 else { throw BackendError.operation(String(localized: "Another terminal command is being delivered.")) }
        commandWrites += 1
        defer { commandWrites -= 1 }
        do {
            let _: Bool? = try await client.request(.init(op: "write", term: termID, data: data, agentPgid: agentPgid))
            // What voice control writes in the prompt is there as the person's own words are; a message holds the mirror meanwhile.
            promptMirror.typedThere()
        } catch let error as CancellationError where agentPgid != nil && data != "\r" {
            // PtydClient checks cancellation after the daemon acknowledges the paste.
            await releaseAgentReservation(run: termID)
            throw error
        } catch PtyError.inputBusy {
            inputBusy()
            throw PtyError.inputBusy
        } catch {
            setError(String(localized: "Message delivery was interrupted. Earlier input may have been sent. Check the terminal before restarting."), prefer: true)
            throw error
        }
    }

    func interrupt() async throws {
        guard ready, let client, let termID else { throw PtyError.closed }
        commandWrites += 1
        defer { commandWrites -= 1 }
        do {
            let _: Bool? = try await client.request(.init(op: "write", term: termID, data: "\u{03}"))
        } catch PtyError.inputBusy {
            inputBusy()
            throw PtyError.inputBusy
        } catch {
            setError(String(localized: "Interrupt delivery was interrupted. Earlier input may have been sent. Check the shell before reattaching."), prefer: true)
            throw error
        }
    }

    func waitUntilReady() async throws {
        for _ in 0..<100 {
            if ready { return }
            if let error { throw PtyError.connection(error) }
            if pipe.isClosed { throw PtyError.closed }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw PtyError.connection(String(localized: "The terminal did not become ready. Open its pane and retry."))
    }

    func quit() async {
        await stopConnecting()
        if let host {
            do { try await host.stopExisting() }
            catch { setError(error.localizedDescription) }
        }
    }

    /// Read the daemon's active grid even if the Rune view is scrolled or hidden.
    /// An older daemon cannot verify the prompt, so never fall back to history.
    func liveGridText() async -> String? {
        guard ready, let client, let termID else { return nil }
        let text: String? = try? await client.request(.init(op: "activeText", term: termID))
        guard self.client === client, self.termID == termID, ready else { return nil }
        return text
    }

    /// What is written in the agent's own prompt; nil while it shows none, or its daemon is from before it could tell.
    func promptField(written: String = "") async -> String? {
        guard ready, let client, let termID, let driver = AgentDrivers.of(promptAgent) else { return nil }
        let screen: TerminalScreen? = try? await client.request(.init(op: "activeScreen", term: termID))
        guard self.client === client, self.termID == termID, ready else { return nil }
        return screen.flatMap { driver.promptField($0, written: written) }
    }

    /// For a session of this Mac, whose agent `cli` runs here.
    func mirrorPrompt(of cli: String?) {
        sessionAgent = AgentDrivers.of(cli)?.cli
        followsPrompt = true
        followPipe()
        promptMirror.begin { [weak self] in self?.agentTurns.busy == true }
        screenAsks.told = { [weak self] in self?.agentTurns.isAsking(besides: $0) == true }
    }

    @ObservationIgnored private var followsPrompt = false
    /// Each connection has a pipe of its own.
    private func followPipe() {
        pipe.followTyping { [weak self] in Task { @MainActor in self?.promptMirror.typedThere() } }
        pipe.followOutput { [weak self] in Task { @MainActor in self?.screenAsks.outputCame() } }
    }

    /// Only the daemon can atomically check for host input and shell ownership.
    func retireFailedLaunch() async {
        guard remote == nil, ready, let client, let termID, agentStartedAt != nil,
              !checkingLaunch, launchedAgentForeground == nil else { return }
        let retired: Bool? = try? await client.request(.init(op: "retireUnusedShell", term: termID))
        guard retired == true, self.client === client, self.termID == termID else { return }
        // Wait for removal from the daemon list before a peer can retry Start.
        for _ in 0..<100 {
            guard self.client === client, let list: [PtyInfo] = try? await client.request(.init(op: "list")),
                  list.contains(where: { $0.id == termID }) else { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if self.client === client { disconnect() }
    }

    func viewportText() async -> String? {
        await pipe.drain()
        return surface.attachedPlatformView?.text()
    }
}

extension TerminalSession {
    /// How long after one pasted line its Enter is typed, so an agent never takes it as part of the paste.
    static let linePasteSettles = Duration.milliseconds(150)

    static func paste(_ command: String) throws -> String {
        guard !command.isEmpty, command.utf8.count <= 64 * 1024,
              !command.unicodeScalars.contains(where: { ($0.value < 32 && $0.value != 9 && $0.value != 10) || $0.value == 127 }) else {
            throw BackendError.operation(String(localized: "Messages must contain text without terminal control characters and fit within 64 KiB."))
        }
        // Both interactive agents take a bracketed paste, one line or several. Without the brackets
        // Codex guesses: text arriving faster than a person types is a paste to it, and the Enter
        // that follows a line break in it, so the message stays in its prompt unsent.
        // Enter is acknowledged separately after the pasted text has arrived.
        return "\u{1b}[200~" + command + "\u{1b}[201~"
    }
}

extension TerminalSession {
    /// A terminal can keep the same surface after its agent exits.
    struct DraftDestination {
        let run: String
        let surface: UUID
        let process: ForegroundProcess
        let agent: String?

        func validate(_ current: ForegroundProcess, launched: ForegroundProcess?, asking: Bool, rows: [String]?, atPrompt: Bool = false) throws {
            guard let group = process.pgid, group > 0, current == process else {
                throw DictationFailure("The foreground process changed. Check the terminal before sending.")
            }
            if process.atShell { return }
            guard launched?.pgid == group || atPrompt && launched == nil, let driver = AgentDrivers.of(agent),
                  !asking, let rows, driver.menuReader?(rows) == nil, TerminalText.menu(in: rows) == nil else {
                throw DictationFailure("Return to the agent prompt before inserting text.")
            }
        }
    }

    /// `atPrompt`: hooks may still tell of a question long answered, or missed while the app was away. The agent's own prompt on the
    /// screen says there is none.
    func draftDestination(atPrompt: Bool = false) async throws -> DraftDestination {
        guard ready, let run = termID else { throw PtyError.closed }
        let generation = surfaceGeneration
        let process = try await foregroundProcess()
        let target = DraftDestination(run: run, surface: generation, process: process, agent: atPrompt ? promptAgent : launchedAgent)
        try await checkDestination(target, atPrompt: atPrompt)
        return target
    }

    private func checkDestination(_ target: DraftDestination, atPrompt: Bool = false) async throws {
        // A scrolled viewport can hide an active menu or question.
        let rows = target.process.atShell ? nil : await liveGridText()?.components(separatedBy: "\n")
        let current = try await foregroundProcess()
        var asking = agentTurns.mayBeAsking
        if asking, atPrompt { asking = await promptField() == nil }
        try Task.checkCancellation()
        guard ready, termID == target.run, surfaceGeneration == target.surface,
              (atPrompt ? promptAgent : launchedAgent) == target.agent else { throw PtyError.closed }
        try target.validate(current, launched: launchedAgentForeground, asking: asking, rows: rows, atPrompt: atPrompt)
    }

    /// Types at the prompt for dictation, unless the person has typed there since. `reserving` keeps the
    /// prompt for the Return that follows (`submitDraft`): the daemon takes no one else's keys until then,
    /// and an agent's words only while that agent is in the foreground, checked as it writes them.
    func typeDraft(_ data: String, to target: DraftDestination, reserving: Bool = false) async throws {
        try await writeDraft(data, part: reserving ? .paste : nil, to: target)
        // A key pressed now is refused, so it is no reason to stop.
        if reserving { pipe.watchTyping(nil) }
    }

    /// Presses Return on a prompt that was reserved, and on no other.
    func submitDraft(to target: DraftDestination) async throws {
        try await writeDraft("\r", part: .return, to: target)
    }

    func releaseDraft(to target: DraftDestination) async {
        guard !target.process.atShell else { return }
        await releaseAgentReservation(run: target.run)
    }

    /// The daemon drops our reservation without writing Return when the group is not in the
    /// foreground. Group 1 can never be the foreground agent of this PTY.
    func releaseAgentReservation(run: String) async {
        guard let client else { return }
        _ = try? await client.request(.init(op: "write", term: run, data: "\r", agentPgid: 1)) as Bool?
    }

    private func writeDraft(_ data: String, part: PtyRequest.LinePart?, to target: DraftDestination, atPrompt: Bool = false) async throws {
        guard let client, commandWrites == 0 else { throw PtyError.inputBusy }
        commandWrites += 1
        defer { commandWrites -= 1 }
        try await checkDestination(target, atPrompt: atPrompt)
        guard !pipe.personTyped else { throw CancellationError() }
        let shell = target.process.atShell
        let _: Bool? = try await client.request(.init(op: "write", term: target.run, data: data,
            agentPgid: part != nil && !shell ? target.process.pgid : nil,
            foregroundPgid: atPrompt ? target.process.pgid : nil, linePart: shell ? part : nil))
        // Dictated words are written there as the person's own keys are.
        if !atPrompt { promptMirror.typedThere() }
    }

    /// Calls `typed` once when the person types here themselves; nil stops watching.
    func watchTyping(_ typed: (@MainActor @Sendable () -> Void)?) {
        pipe.watchTyping(typed.map { typed in { @Sendable in Task { @MainActor in typed() } } })
    }

    /// Check again after the paste settles. Return must never pick a menu item
    /// or execute an agent's message in a shell that just regained control.
    func deliverDraft(_ line: String, send: Bool, to target: DraftDestination, sharedVersion: UUID? = nil) async throws {
        guard !line.isEmpty, line.utf8.count <= 64 * 1024,
              !line.unicodeScalars.contains(where: CharacterSet.controlCharacters.union(.newlines).contains) else {
            throw DictationFailure("Enter one line without control characters.")
        }
        // Sent, it goes by itself, not after a draft that is there.
        if send { await promptMirror.hold(for: line) }
        defer { if send { promptMirror.release() } else { promptMirror.typedThere() } }
        guard let client, commandWrites == 0 else { throw PtyError.inputBusy }
        commandWrites += 1
        defer { commandWrites -= 1 }
        let shell = target.process.atShell
        let data = try send && !shell ? Self.paste(line) : line
        // The daemon checks the agent's foreground group under its write lock
        // and reserves the corresponding Return for this client.
        let group = send && !shell ? target.process.pgid : nil
        func write(_ data: String, part: PtyRequest.LinePart) async throws {
            try await checkDestination(target)
            if let sharedVersion, lineInput.version != sharedVersion {
                throw DictationFailure("The shared draft changed. Review the terminal before sending.")
            }
            let _: Bool? = try await client.request(.init(op: "write", term: target.run, data: data,
                agentPgid: group, linePart: send && shell ? part : nil))
        }
        try await write(data, part: .paste)
        guard send else { return }
        try await Task.sleep(for: shell ? .milliseconds(60) : Self.linePasteSettles)
        try await write("\r", part: .return)
    }
}
