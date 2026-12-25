import Foundation
import Observation
import GhosttyTerminal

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
    /// The NSView Ghostty draws into. The view owns the surface — grid, scrollback,
    /// parser — so the session keeps it alive across SwiftUI mounting it and taking it
    /// down again as the sidebar selection moves; a fresh view per mount would start an
    /// empty terminal. One per `surfaceGeneration`, mirroring how `BrowserPage` keeps its
    /// `WKWebView`.
    @ObservationIgnored private var platformView: WorkspaceTerminalView?
    @ObservationIgnored private var client: PtydClient?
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
    @ObservationIgnored var launchedAgentForeground: ForegroundProcess?
    /// Another Mac's session terminal, reached through a socket the backend relays to that Mac's
    /// daemon (`RemoteServing.openTerminal`), asked for again on each connect: this session only
    /// attaches to the terminal there and types into it. It never creates one, and never changes
    /// its size or colours, which stay that Mac's.
    @ObservationIgnored var remote: RemoteTerminalSource?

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
        let wasVisible = surface.isSurfaceVisible
        surfaceGeneration = UUID()
        let generation = surfaceGeneration
        platformView = nil
        var resolved = style.resolve()
        var issues = resolved.issues
        surface = TerminalViewState(theme: resolved.theme, terminalConfiguration: resolved.configuration)
        // A line Ghostty rejects discards the whole config, font and theme included, and the
        // package quietly falls back to its stock config. Keybinds are the only free-form
        // input, so drop them and rebuild rather than lose the styling.
        if let issue = surface.controller.lastConfigurationIssue {
            if !style.keybinds.isEmpty {
                resolved = style.withoutKeybinds.resolve()
                surface = TerminalViewState(theme: resolved.theme, terminalConfiguration: resolved.configuration)
                issues.append(String(localized: "Ghostty rejected the terminal keybinds, so they are off until fixed in Settings: \(issue)"))
            } else {
                issues.append(issue)
            }
        }
        styleError = issues.isEmpty ? nil : issues.joined(separator: " ")
        surface.isSurfaceVisible = wasVisible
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
        surface.configuration = .init(backend: .inMemory(pipe.memory))
        surface.makePlatformView = { [weak self] in
            if let view = self?.platformView { return view }
            let view = WorkspaceTerminalView(frame: .zero)
            view.openLink = { [weak self] raw, directory, external in
                guard let self, self.surfaceGeneration == generation else { return }
                self.openLink(raw, directory ?? self.cwd, external)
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
        surface.onClose = { [weak self] _ in
            guard let self, self.surfaceGeneration == generation else { return }
            self.connectionState = .exited(nil); self.ready = false
            self.agentTurns.invalidate()
        }
    }

    func setStyle(_ value: TerminalStyle) {
        guard style != value else { return }
        let previous = style
        let resolved = value.resolve()
        var issues = resolved.issues
        // Changing surface.configuration would rebuild the emulator. Reconfigure
        // its controller in place, preserving parser/surface and daemon ownership.
        //
        // The difference is checked here first because setTerminalConfiguration also returns
        // false for a configuration equal to the one already applied. Calling it unguarded
        // reports "could not apply" for every style change that leaves the font alone — a
        // theme switch, say — which is the opposite of what happened.
        if resolved.configuration != surface.terminalConfiguration,
           !surface.setTerminalConfiguration(resolved.configuration) {
            let issue = surface.controller.lastConfigurationIssue ?? String(localized: "Could not apply the terminal font.")
            // Same recovery as makeSurface: keep the font and theme, shed the keybinds.
            if !value.keybinds.isEmpty, surface.setTerminalConfiguration(value.withoutKeybinds.resolve().configuration) {
                issues.append(String(localized: "Ghostty rejected the terminal keybinds, so they are off until fixed in Settings: \(issue)"))
            } else {
                issues.append(issue)
            }
        }
        if resolved.theme != surface.theme, !surface.setTheme(resolved.theme) {
            issues.append(surface.controller.lastConfigurationIssue ?? String(localized: "Could not apply the terminal theme."))
        }
        style = value
        styleError = issues.isEmpty ? nil : issues.joined(separator: " ")
        // A prior native zoom action marks the size as manually adjusted; reset
        // to the newly configured size so future preference updates keep working.
        // Only a font change needs it: resetting after a theme or smoothing change
        // would throw away a zoom the surface was legitimately holding.
        if previous.font != value.font { _ = surface.performBindingAction("reset_font_size") }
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
        // The engine must exist before replay; the package's pre-surface buffer
        // drops old bytes past 1 MiB and is not a substitute for our flow control.
        for _ in 0..<50 {
            if surface.surface != nil { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        guard surface.surface != nil else { throw PtyError.connection(String(localized: "Ghostty could not create a native surface.")) }
        guard pipe.memory.enableGeometryCallbacks() else {
            throw PtyError.connection(String(localized: "Ghostty could not report complete terminal geometry."))
        }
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
        try hello?.validateStateResponseOwner()
        let negotiated: PtyHello = try await client.request(.init(op: "hello", dataEncoding: "base64",
                                                                  snapshotRevision: PtySnapshot.revision))
        try negotiated.validateSnapshots()
        try negotiated.validateStateResponseOwner()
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
            try negotiated.validateIdentityResponseOwner()
            try negotiated.validateShellIntegration()
            try negotiated.validateGeometryResponseOwner()
            try negotiated.validateAppearanceResponseOwner()
            let profile = try PtyTerminalProfile.current()
            let geometry = try await pipe.measuredGeometry()
            let appearance = try pipe.prepareAppearance()
            let command = try await startupCommand?()
            if command != nil { try negotiated.validateStartupCommand() }
            try Task.checkCancellation()
            info = try await client.request(.init(op: "create", opts: .init(
                cwd: cwd, shell: shellPath, paired: paired, pairKey: pairKey,
                stateResponseOwner: PtyHello.identityResponseOwnerVersion, terminalProfile: profile,
                geometryResponseOwner: PtyHello.geometryResponseOwnerVersion, geometry: geometry,
                appearanceResponseOwner: PtyHello.appearanceResponseOwnerVersion, appearance: appearance,
                startupCommand: command)))
            created = true
            if command != nil { agentStartedAt = Date(); await startupCommandStarted?() }
        }
        guard !created || info.geometryResponseOwner == PtyHello.geometryResponseOwnerVersion else {
            throw PtyError.connection(String(localized: "The PTY helper did not preserve the requested terminal geometry owner. The created shell has been preserved."))
        }
        guard !created || info.appearanceResponseOwner == PtyHello.appearanceResponseOwnerVersion else {
            throw PtyError.connection(String(localized: "The PTY helper did not preserve native color ownership. The created shell has been preserved."))
        }
        try info.validateStateResponseOwner()
        if info.stateResponseOwner == PtyHello.identityResponseOwnerVersion {
            try negotiated.validateIdentityResponseOwner()
        }
        if info.geometryResponseOwner != nil { try negotiated.validateGeometryResponseOwner() }
        shellPID = info.pid
        if termID != info.id { chatInput.reset(); lineInput.reset() }
        termID = info.id
        agentTurns.bind(terminalID: info.id)
        if info.appearanceResponseOwner != nil {
            try negotiated.validateAppearanceResponseOwner()
            _ = try pipe.prepareAppearance()
        }
        pipe.bind(client: client, id: info.id, geometryOwned: info.geometryResponseOwner != nil,
                  appearanceOwned: info.appearanceResponseOwner != nil, guest: remote != nil)
        // Another Mac's terminal keeps its size and colours: the snapshot brings both.
        if remote == nil {
            if info.appearanceResponseOwner != nil { try await pipe.synchronizeAppearance() }
            try await pipe.synchronizeGrid()
        }
        connectionState = .restoring
        let snapshot = try await PtySnapshotDownloader(client: client).fetch(term: info.id)
        try await pipe.attach(snapshot, daemonOwnsStateResponses: true,
                              daemonOwnsIdentityResponses: info.stateResponseOwner == PtyHello.identityResponseOwnerVersion,
                              daemonOwnsGeometryResponses: info.geometryResponseOwner != nil,
                              daemonOwnsAppearanceResponses: info.appearanceResponseOwner != nil) { [weak self] in
            Task { @MainActor in
                guard let self, self.started, self.surfaceGeneration == generation, self.error == nil else { return }
                self.connectionState = .connected
                self.ready = true
                self.presentation.becameReady()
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

    /// Read the daemon's active grid even if Ghostty is scrolled or hidden.
    /// An older daemon cannot verify the prompt, so never fall back to history.
    func liveGridText() async -> String? {
        guard ready, let client, let termID else { return nil }
        let text: String? = try? await client.request(.init(op: "activeText", term: termID))
        guard self.client === client, self.termID == termID, ready else { return nil }
        return text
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
        let memory = pipe.memory!
        return await Task.detached {
            memory.waitForPendingOutput()
            return memory.readViewportText()
        }.value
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

        func validate(_ current: ForegroundProcess, launched: ForegroundProcess?, asking: Bool, rows: [String]?) throws {
            guard let group = process.pgid, group > 0, current == process else {
                throw DictationFailure("The foreground process changed. Check the terminal before sending.")
            }
            if process.atShell { return }
            guard launched?.pgid == group, let driver = AgentDrivers.of(agent),
                  !asking, let rows, driver.menuReader?(rows) == nil, TerminalText.menu(in: rows) == nil else {
                throw DictationFailure("Return to the agent prompt before inserting text.")
            }
        }
    }

    func draftDestination() async throws -> DraftDestination {
        guard ready, let run = termID else { throw PtyError.closed }
        let generation = surfaceGeneration
        let process = try await foregroundProcess()
        let target = DraftDestination(run: run, surface: generation, process: process, agent: launchedAgent)
        try await checkDestination(target)
        return target
    }

    private func checkDestination(_ target: DraftDestination) async throws {
        // A scrolled viewport can hide an active menu or question.
        let rows = target.process.atShell ? nil : await liveGridText()?.components(separatedBy: "\n")
        let current = try await foregroundProcess()
        try Task.checkCancellation()
        guard ready, termID == target.run, surfaceGeneration == target.surface,
              launchedAgent == target.agent else { throw PtyError.closed }
        try target.validate(current, launched: launchedAgentForeground, asking: agentTurns.mayBeAsking, rows: rows)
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

    private func writeDraft(_ data: String, part: PtyRequest.LinePart?, to target: DraftDestination) async throws {
        guard let client, commandWrites == 0 else { throw PtyError.inputBusy }
        commandWrites += 1
        defer { commandWrites -= 1 }
        try await checkDestination(target)
        guard !pipe.personTyped else { throw CancellationError() }
        let shell = target.process.atShell
        let _: Bool? = try await client.request(.init(op: "write", term: target.run, data: data,
            agentPgid: part != nil && !shell ? target.process.pgid : nil, linePart: shell ? part : nil))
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
