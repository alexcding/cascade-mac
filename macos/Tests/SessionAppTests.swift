import AppKit
import Foundation
import Testing

// Sessions end to end: real shells in an isolated daemon, with stub agents.

private actor SessionBackend: BackendTransport {
    let worktree: String
    let ids: [String]
    /// Sessions with no conversation id yet, which a Claude launch reserves one for.
    let unreserved: Set<String>
    /// Conversations that are not on disk, by id. The first look at one still finds it, as a look
    /// made just before its transcript went would.
    let missing: Set<String>
    private var looked: Set<String> = []
    private(set) var paths: [String] = []
    /// Each PATCH's path and body.
    private(set) var patches: [(path: String, body: String)] = []
    /// Where a session moved to another agent stands: its CLI and the conversation to resume.
    private var moved: [String: (cli: String, conversation: String)] = [:]
    /// The conversation each agent has of its own to come back to.
    private let own = ["claude": "conversation-a", "codex": ""]
    /// The file a session's agent has yet to be told, and whether the next move is refused.
    private var handoff: String?
    private var refusesMove = false
    func tell(_ file: String?) { handoff = file }
    func refuseMove(_ refuse: Bool) { refusesMove = refuse }
    /// Moves wait while this is set.
    private var holdsMove = false
    func holdMove(_ hold: Bool) { holdsMove = hold }
    private var removed: Set<String> = []
    init(worktree: String, ids: [String], unreserved: Set<String> = [], missing: Set<String> = []) {
        self.worktree = worktree; self.ids = ids; self.unreserved = unreserved; self.missing = missing
    }

    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        paths.append(url.path)
        if request.httpMethod == "PATCH" { patches.append((url.path, String(decoding: request.httpBody ?? Data(), as: UTF8.self))) }
        let body: String
        func task(_ id: String) -> String {
            let agent = moved[id] ?? ("claude", unreserved.contains(id) ? "" : "conversation-\(id)")
            return #"{"id":"\#(id)","projectId":"p","workspace":"\#(worktree)","worktree":"\#(worktree)","title":"\#(id)","branch":"\#(id)","url":"","cli":"\#(agent.0)","sessionId":"\#(agent.1)"}"#
        }
        if let id = ids.first(where: { url.path == Routes.taskContinue($0) }) {
            while holdsMove { try await Task.sleep(for: .milliseconds(20)) }
            if refusesMove {
                return (Data(#"{"error":"Codex is not installed"}"#.utf8), HTTPURLResponse(url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!)
            }
            let asked = try JSONDecoder().decode([String: String].self, from: request.httpBody ?? Data())["cli"] ?? ""
            moved[id] = (asked, own[asked] ?? "")
            return (Data(#"{"task":\#(task(id))}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        if ids.contains(where: { url.path == Routes.taskHandoff($0) }) {
            let prompt = handoff.map { "\"\($0)\"" } ?? "null"
            return (Data(#"{"prompt":\#(prompt)}"#.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        switch url.path {
        case Routes.PROJECTS: body = #"[{"id":"p","name":"Project","repo":"example/repo","workspace":"\#(worktree)"}]"#
        case Routes.TASKS:
            if request.httpMethod == "DELETE", let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value {
                removed.insert(id)
                body = #"{"ok":true}"#
            } else { body = "[" + ids.filter { !removed.contains($0) }.map(task).joined(separator: ",") + "]" }
        case Routes.WORKTREES: body = "[]"
        case Routes.AGENT_CATALOG: body = #"{"models":[{"id":"claude-haiku","alias":"haiku","name":"Haiku","efforts":[]}]}"#
        case Routes.AGENT_TRANSCRIPT: body = #"{"revision":"r","turns":[],"asking":false}"#
        case Routes.AGENT_CONVERSATION:
            let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value ?? ""
            body = #"{"exists":\#(!missing.contains(id) || looked.insert(id).inserted)}"#
        case Routes.DASHBOARD, Routes.PRS_TRAY: body = "[]"
        default: body = "{}"
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor private final class SessionRuntime: BackendRuntimeServing {
    var onEvent: (BackendRuntimeEvent) -> Void = { _ in }
    let transport: SessionBackend
    init(worktree: String, ids: [String], unreserved: Set<String> = [], missing: Set<String> = []) {
        transport = SessionBackend(worktree: worktree, ids: ids, unreserved: unreserved, missing: missing)
    }
    func start() throws -> APIClient { try APIClient(baseURL: URL(string: "http://127.0.0.1:43188")!, transport: transport) }
    func startEvents() { onEvent(.connected) }
    func stopEvents() {}
    func stop() {}
    /// What the `BROWSER` a terminal's programs have sends when one opens a link.
    func openURL(_ url: String, terminal: String) {
        var event = ServerEvent(type: "terminal-open-url", projectId: nil, id: nil, runId: terminal)
        event.url = url
        onEvent(.message(event))
    }
}

/// Every terminal in the fixture's daemon and shell.
@MainActor private struct SessionPlatform: AppPlatformFactory {
    let fixture: DaemonFixture
    /// A shell the daemon will not start an agent in, so creating a session's terminal fails.
    var refusedShell = false
    var homeDirectory: String { fixture.directory.path }
    private var native: NativeAppPlatformFactory {
        let config = fixture.config
        return NativeAppPlatformFactory(homeDirectory: homeDirectory, configuration: { config })
    }
    func viewer(dialogs: BrowserDialogCoordinator, documents: any DocumentFeatureFactory, close: EditorCloseCoordinator) -> ViewerStore {
        native.viewer(dialogs: dialogs, documents: documents, close: close)
    }
    func workspaceLauncher() -> WorkspaceLaunchViewModel { native.workspaceLauncher() }
    func terminal(_ request: AppTerminalRequest) -> TerminalSession {
        TerminalSession(pairKey: request.key, cwd: request.directory, paired: request.paired, configuration: fixture.config,
                        shellPath: refusedShell ? "/bin/sh" : fixture.shell)
    }
    func detachedShell(_ request: AppTerminalRequest) -> DetachedShell {
        let config = fixture.config
        return DetachedShell(pairKey: request.key, cwd: request.directory, shellPath: fixture.shell, configurationProvider: { config })
    }
    func terminalControl() -> any TerminalRuntimeControlling { native.terminalControl() }
    func resources(api: APIClient?) -> any ResourceUsageService { native.resources(api: api) }
    func pageActions(open: @escaping (OpenPageRequest) async throws -> Void,
                     session: @escaping (OpenPageRequest) -> PageSessionMark?) -> any PageActionServing {
        native.pageActions(open: open, session: session)
    }
}

@MainActor private func sessionEventually(timeout: Duration = .seconds(15), _ condition: () async throws -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(try await condition()) {
        guard ContinuousClock.now < deadline else { throw BackendError.operation("The sessions did not settle") }
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// Cascade over its own daemon, with a Claude session per id, each resuming
/// `conversation-<id>` in a stub agent.
@MainActor private final class SessionHarness {
    let fixture: DaemonFixture
    let defaults = TestDefaults.store("session-app")
    let runtime: SessionRuntime
    let model: AppViewModel
    private let ids: [String]
    private let control = PtydClient(onEvent: { _ in })
    private var daemon: Int32?
    private var opened: [(TerminalSession, NSWindow)] = []

    init(sessions ids: [String], unreserved: Set<String> = [], refusedShell: Bool = false, missing: [String] = [], missingOnDisk: Set<String> = []) throws {
        _ = NSApplication.shared
        fixture = try DaemonFixture()
        try missing.map { "conversation-\($0)\n" }.joined().write(to: fixture.missingConversations, atomically: true, encoding: .utf8)
        self.ids = ids
        runtime = SessionRuntime(worktree: fixture.directory.path, ids: ids, unreserved: unreserved, missing: missingOnDisk)
        model = AppViewModel(creationFactory: NativeCreationFlowFactory(chooseFolder: { nil }), backendRuntime: runtime,
            shellFactory: NativeShellFeatureFactory(preferences: defaults, fileIcons: nil), platformFactory: SessionPlatform(fixture: fixture, refusedShell: refusedShell),
            welcomeStore: TransientWelcomeStore(shown: true),
            selectionStore: TransientSidebarSelectionStore(.overview), orderStore: TransientSidebarOrderStore())
    }

    func installIdlePrompts() throws {
        for (name, prompt) in [("codex", "› Ask Codex to do anything"), ("claude", "────────────\n❯ \n────────────")] {
            let file = fixture.directory.appendingPathComponent("bin/" + name)
            let script = try String(contentsOf: file, encoding: .utf8)
            try script.replacingOccurrences(of: "exec /bin/sleep", with: "printf '%s\\n' '\(prompt)'\nexec /bin/sleep")
                .write(to: file, atomically: false, encoding: .utf8)
        }
    }

    /// Starts the daemon, then Cascade, and waits for the sidebar to list the sessions.
    func start() async throws {
        daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
        await model.start()
        try await sessionEventually { Set(self.model.sessions.map(\.id)) == Set(self.ids) }
    }

    /// Opens each session in turn, the next once the one before has its agent up.
    func openAll() async throws {
        for id in ids {
            try await open(id)
            try await sessionEventually { self.terminal(id)?.launchedAgentForeground != nil }
        }
        try await sessionEventually { self.launches().count == self.ids.count }
    }

    func terminal(_ id: String) -> TerminalSession? { model.terminals["task:\(id)"] }

    /// Selects session `id` and mounts its pane offscreen, which starts its shell if it has none.
    func open(_ id: String) async throws {
        model.select(.session(id))
        let terminal = try #require(terminal(id))
        opened.append((terminal, mountOffscreen(terminal)))
        await terminal.start()
    }

    /// One line per stub agent launch: its name and arguments.
    func launches() -> [String] {
        ((try? String(contentsOf: fixture.launches, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// Stops Cascade, then the daemon and every shell in it.
    func finish() async throws {
        for (terminal, _) in opened { terminal.disconnect() }
        await model.stop()
        try await PtydHost(configuration: fixture.config).stopExisting()
    }

    /// Removes what the test made, however far it got.
    func tearDown() {
        for (_, window) in opened { window.close() }
        control.close()
        if let daemon { kill(daemon, SIGTERM) }
        fixture.remove()
    }
}

@MainActor struct ScheduledAccountTests {
    @Test(.timeLimit(.minutes(1))) func scheduledPromptRefusesAnAlreadyRunningManagedAgent() async throws {
        let app = try SessionHarness(sessions: ["scheduled"])
        defer { app.tearDown() }
        let bin = app.fixture.directory.appendingPathComponent("bin")
        try FileManager.default.copyItem(at: bin.appendingPathComponent("claude"), to: bin.appendingPathComponent("cswap"))
        AccountProvider.claude.store(.saved("work"), in: app.defaults)
        try await app.start()
        try await app.openAll()
        let terminal = try #require(app.terminal("scheduled"))
        #expect(terminal.launchedAccount == .saved("work"))
        #expect(app.launches().first?.contains("run work --") == true)
        AccountProvider.claude.store(.standard, in: app.defaults)
        app.model.automationLaunch(.init(taskID: "scheduled", prompt: "scheduled prompt", fresh: false,
                                         automation: "Daily", automationID: "daily", key: "run"))
        let reason = String(localized: "Scheduled runs require an agent using the default login.")
        try await sessionEventually { app.model.error?.contains(reason) == true }
        #expect(app.launches().count == 1)
        try await app.finish()
    }
}

@MainActor struct RemoteChatDeliveryTests {
    enum AfterPaste: Sendable { case unchanged, turnEnded, asked }

    /// Typed as the Mac's own chat types it, after whatever is at the prompt; only a question stops its Return.
    @Test(.timeLimit(.minutes(1)), arguments: [AfterPaste.unchanged, .turnEnded, .asked])
    func aPhonesMessageIsTypedAsTheMacsIs(_ change: AfterPaste) async throws {
        let app = try SessionHarness(sessions: ["mobile-chat"])
        defer { app.tearDown() }
        let stub = app.fixture.directory.appendingPathComponent("bin/claude")
        let received = app.fixture.directory.appendingPathComponent("received")
        // Redraw the paste and record the very next key, whether Return or manual recovery.
        try """
            #!/bin/bash
            stty -echo -icanon -icrnl min 1 time 0
            printf '────────────\\n❯ a draft \\n────────────\\n'
            paste=$(dd bs=1 count=17 2>/dev/null)
            printf '────────────\\n❯ a draft %s\\n────────────\\n' "${paste:6:5}"
            printf '%s' "$paste" > '\(received.path).tmp'
            dd bs=1 count=1 >> '\(received.path).tmp' 2>/dev/null
            mv '\(received.path).tmp' '\(received.path)'
            exec /bin/sleep 60
            """.write(to: stub, atomically: false, encoding: .utf8)
        try await app.start()
        try await app.open("mobile-chat")
        let terminal = try #require(app.terminal("mobile-chat"))
        try await sessionEventually { terminal.launchedAgentForeground != nil }
        terminal.agentTurns.setStreamAvailable(true)
        let target = InputTarget(task: "mobile-chat", run: try #require(terminal.termID), mode: .chat)
        let input = terminal.chatInput
        input.text = "hel"
        let edit = try await app.model.remoteCompose(.init(target: target, action: .edit, text: "hel", tool: .mention))
        #expect(edit.draft == "hel @")
        #expect(input.text == "hel")
        #expect(try input.exchange(.init(target: target, previous: "hel", replacement: "hello")) == "hello")
        let turns = terminal.agentTurns
        func hook(_ type: String) -> ServerEvent {
            ServerEvent(type: type, projectId: nil, id: nil, runId: target.run, cli: "claude", sessionId: "conversation-mobile-chat")
        }
        #expect(turns.receive(hook("agent-turn-start")))
        let sending = Task { try await app.model.sendRemoteChat(target, text: "hello") }
        if change != .unchanged {
            try await sessionEventually { FileManager.default.fileExists(atPath: received.path + ".tmp") }
            if change == .turnEnded {
                #expect(turns.receive(hook("agent-turn-done")))
            } else {
                #expect(turns.receivePermission(ServerEvent(type: "agent-permission", projectId: nil, id: "asks", runId: target.run, cli: "claude", sessionId: "conversation-mobile-chat")))
            }
        }
        if change != .asked {
            try await sending.value
            #expect(input.text.isEmpty)
            await #expect(throws: DictationFailure.self) { try await app.model.sendRemoteChat(target, text: "hello") }
        } else {
            await #expect(throws: DictationFailure.self) { try await sending.value }
            #expect(input.text == "hello")
            // No wait for the daemon's five-second reservation timeout.
            try await terminal.writeAgentInput("x")
        }
        try await sessionEventually { FileManager.default.fileExists(atPath: received.path) }
        let bytes = try Data(contentsOf: received)
        let expected = try TerminalSession.paste("hello") + (change == .asked ? "x" : "\r")
        #expect(Array(bytes) == Array(expected.utf8))
        try await app.finish()
    }
}

/// A model picked on a phone is typed to the agent it was picked for, and to none at work.
@MainActor @Test(.timeLimit(.minutes(1))) func aPhoneSwitchesTheModelOfAnIdleAgentAlone() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    let received = app.fixture.directory.appendingPathComponent("received")
    let typed = try TerminalSession.paste("/model haiku") + "\r"
    try """
        #!/bin/bash
        stty -echo -icanon -icrnl min 1 time 0
        printf '────────────\\n❯ a draft\\n────────────\\n'
        while [ ! -e '\(received.path).clear' ]; do /bin/sleep 0.05; done
        printf '\\033[2J\\033[H────────────\\n❯ \\n────────────\\n'
        dd bs=1 count=\(typed.utf8.count) > '\(received.path).tmp' 2>/dev/null
        mv '\(received.path).tmp' '\(received.path)'
        exec /bin/sleep 60
        """.write(to: app.fixture.directory.appendingPathComponent("bin/claude"), atomically: false, encoding: .utf8)
    try await app.start()
    try await app.open("a")
    let terminal = try #require(app.terminal("a"))
    try await sessionEventually { terminal.launchedAgentForeground != nil }
    terminal.agentTurns.setStreamAvailable(true)
    let run = try #require(terminal.termID), haiku = AgentSelection(model: "claude-haiku", effort: nil)
    try await sessionEventually { try await app.model.remoteAgentPrompt(task: "a", run: run, pasted: nil).draft }
    await #expect(throws: (any Error).self, "it would be sent with the draft") { try await app.model.switchRemoteAgent(task: "a", run: run, to: haiku) }
    try Data().write(to: URL(fileURLWithPath: received.path + ".clear"))
    try await sessionEventually { try await app.model.remoteAgentPrompt(task: "a", run: run, pasted: nil).ready }
    func hook(_ type: String) -> ServerEvent {
        ServerEvent(type: type, projectId: nil, id: nil, runId: run, cli: "claude", sessionId: "conversation-a")
    }
    #expect(terminal.agentTurns.receive(hook("agent-turn-start")))
    await #expect(throws: (any Error).self) { try await app.model.switchRemoteAgent(task: "a", run: run, to: haiku) }
    #expect(terminal.agentTurns.receive(hook("agent-turn-done")))
    await #expect(throws: (any Error).self) { try await app.model.switchRemoteAgent(task: "a", run: "another", to: haiku) }
    await #expect(throws: (any Error).self) { try await app.model.switchRemoteAgent(task: "a", run: run, to: .init(model: "unknown")) }
    try await app.model.switchRemoteAgent(task: "a", run: run, to: haiku)
    try await sessionEventually { FileManager.default.fileExists(atPath: received.path) }
    #expect(try String(contentsOf: received, encoding: .utf8) == typed, "that alone was typed")
    try await app.finish()
}

/// Stop on a phone presses the key that stops a turn, in a turn alone: at its prompt, or over a question, it would do something else.
@MainActor @Test(.timeLimit(.minutes(1))) func aPhoneStopsTheTurnOfAnAgentAtWorkAlone() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    let received = app.fixture.directory.appendingPathComponent("received")
    try """
        #!/bin/bash
        stty -echo -icanon -icrnl min 1 time 0
        printf '────────────\\n❯ \\n────────────\\n'
        exec cat > '\(received.path)'
        """.write(to: app.fixture.directory.appendingPathComponent("bin/claude"), atomically: false, encoding: .utf8)
    try await app.start()
    try await app.open("a")
    let terminal = try #require(app.terminal("a"))
    try await sessionEventually { terminal.launchedAgentForeground != nil }
    terminal.agentTurns.setStreamAvailable(true)
    let run = try #require(terminal.termID)
    try await sessionEventually { try await app.model.remoteAgentPrompt(task: "a", run: run, pasted: nil).ready }
    func typed() -> Data { (try? Data(contentsOf: received)) ?? Data() }
    func hook(_ type: String) -> ServerEvent {
        ServerEvent(type: type, projectId: nil, id: nil, runId: run, cli: "claude", sessionId: "conversation-a")
    }
    try await app.model.interruptRemoteAgent(task: "a", run: run)
    #expect(terminal.agentTurns.receive(hook("agent-turn-start")))
    await #expect(throws: (any Error).self) { try await app.model.interruptRemoteAgent(task: "a", run: "another") }
    #expect(terminal.agentTurns.receivePermission(ServerEvent(type: "agent-permission", projectId: nil, id: "asks", runId: run, cli: "claude", sessionId: "conversation-a")))
    await #expect(throws: (any Error).self) { try await app.model.interruptRemoteAgent(task: "a", run: run) }
    #expect(terminal.agentTurns.receivePermission(ServerEvent(type: "agent-permission-done", projectId: nil, id: "asks", runId: run, cli: "claude", sessionId: "conversation-a")))
    #expect(typed().isEmpty, "nothing was typed so far")
    try await app.model.interruptRemoteAgent(task: "a", run: run)
    try await sessionEventually { !typed().isEmpty }
    #expect(terminal.agentTurns.receive(hook("agent-turn-done")))
    try await app.model.interruptRemoteAgent(task: "a", run: run)
    try await Task.sleep(for: .milliseconds(300))
    #expect(Array(typed()) == [0x1b])
    try await app.finish()
}

/// The shell starts the agent itself once its startup files have run, so it is never typed ahead of
/// the prompt, where it would echo twice, and it starts once.
@MainActor @Test(.timeLimit(.minutes(1))) func theShellStartsTheAgentItselfOnce() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try await app.start()
    try await app.open("a")
    try await sessionEventually { app.launches() == ["claude --resume conversation-a"] }
    try await sessionEventually { app.terminal("a")?.launchedAgentForeground != nil }
    try await Task.sleep(for: .milliseconds(1500))
    #expect(app.launches().count == 1)
    try await app.finish()
}

/// ⌘1–9 and ⌘0 go to the sidebar's sessions in its order, past the end do nothing, and ⌘[ ] step.
/// Removing the session on screen shows the one next to it, and removing another leaves the screen alone.
@MainActor @Test(.timeLimit(.minutes(1))) func removingTheSessionOnScreenShowsTheOneNextToIt() async throws {
    let app = try SessionHarness(sessions: ["a", "b", "c", "d"])
    defer { app.tearDown() }
    try await app.start()
    let order = app.model.root.entries.flatMap(\.descendants).compactMap(\.sessionID)
    try #require(order.count == 4)
    func remove(_ id: String) async throws {
        let removal = try #require(app.model.makeSessionRemoval(id))
        await removal.load()
        await removal.remove()
        #expect(removal.completed, "\(removal.error ?? "")")
        try await sessionEventually { !app.model.sessions.contains { $0.id == id } }
        // The refresh that follows leaves it where it is.
        try await Task.sleep(for: .milliseconds(300))
    }
    app.model.select(.session(order[1]))
    try await remove(order[1])
    #expect(app.model.selection == .session(order[2]))
    try await remove(order[0])
    #expect(app.model.selection == .session(order[2]))
    try await remove(order[2])
    #expect(app.model.selection == .session(order[3]))
    try await remove(order[3])
    #expect(app.model.selection == .overview)
    try await app.finish()
}

@MainActor @Test(.timeLimit(.minutes(1))) func numberShortcutsSelectSessionsInSidebarOrder() async throws {
    let app = try SessionHarness(sessions: ["a", "b", "c"])
    defer { app.tearDown() }
    try await app.start()
    let order = app.model.root.entries.flatMap(\.descendants).compactMap(\.sessionID)
    #expect(order.count == 3)
    // What the sidebar shows beside them while ⌘ is held.
    #expect(app.model.root.sessionShortcuts == [order[0]: "⌘1", order[1]: "⌘2", order[2]: "⌘3"])
    app.model.perform(.session2)
    #expect(app.model.selection == .session(order[1]))
    app.model.perform(.session3)
    #expect(app.model.selection == .session(order[2]))
    #expect(!app.model.canPerform(.session4) && !app.model.canPerform(.session10))
    app.model.perform(.session10)
    #expect(app.model.selection == .session(order[2]))
    app.model.perform(.session1)
    #expect(app.model.selection == .session(order[0]))
    // ⌘[ ] step through them and wrap; from anything but a session they start at either end.
    app.model.perform(.previousSession)
    #expect(app.model.selection == .session(order[2]))
    app.model.perform(.nextSession)
    #expect(app.model.selection == .session(order[0]))
    app.model.perform(.nextSession)
    #expect(app.model.selection == .session(order[1]))
    app.model.select(.overview)
    app.model.perform(.previousSession)
    #expect(app.model.selection == .session(order[2]))

    // Folding the sessions' section keeps their keys; going to one opens its section again, once.
    var heading: String?, found: String?
    for entry in app.model.root.entries where found == nil {
        if entry.isHeading { heading = entry.id }
        if entry.descendants.contains(where: { $0.sessionID == order[0] }) { found = heading }
    }
    let section = try #require(found)
    func listed() -> Bool { app.model.root.entries.flatMap(\.descendants).contains { $0.sessionID == order[0] } }
    func wait(_ step: Comment, _ condition: @escaping () -> Bool) async throws {
        do { try await sessionEventually { condition() } } catch { Issue.record(step); throw error }
    }
    app.model.select(.overview)
    app.model.toggleSection(section)
    try await wait("folding hides its sessions") { !listed() }
    #expect(app.model.root.sessionShortcuts == [order[0]: "⌘1", order[1]: "⌘2", order[2]: "⌘3"])
    #expect(app.model.canPerform(.session3))
    app.model.perform(.session1)
    #expect(app.model.selection == .session(order[0]))
    try await wait("going to a folded session opens its section") { listed() }
    // Folding it again with that session still shown keeps it folded.
    app.model.toggleSection(section)
    try await wait("folding again hides it") { !listed() }
    try await Task.sleep(for: .milliseconds(200))
    #expect(!listed())
    app.model.toggleSection(section)
    try await app.finish()
}

/// A new Claude session's conversation id goes on its record once its shell exists and starts the
/// agent under it; a shell that is never created leaves the record as it was.
@MainActor @Test(.timeLimit(.minutes(1))) func aNewConversationIdIsSavedOnlyOnceItsShellExists() async throws {
    let app = try SessionHarness(sessions: ["a"], unreserved: ["a"])
    defer { app.tearDown() }
    try await app.start()
    try await app.open("a")
    try await sessionEventually { app.launches().count == 1 }
    let words = app.launches()[0].split(separator: " ").map(String.init)
    #expect(words.prefix(2) == ["claude", "--session-id"])
    let id = try #require(words.dropFirst(2).first)
    try await sessionEventually { await app.runtime.transport.patches.contains { $0.path == Routes.task("a") && $0.body.contains(id) } }
    #expect(app.model.sessions.first { $0.id == "a" }?.sessionId == id)
    try await app.finish()

    let refused = try SessionHarness(sessions: ["b"], unreserved: ["b"], refusedShell: true)
    defer { refused.tearDown() }
    try await refused.start()
    try await refused.open("b")
    try await sessionEventually { refused.terminal("b")?.error != nil }
    try await Task.sleep(for: .milliseconds(300))
    #expect(await refused.runtime.transport.patches.isEmpty)
    #expect(refused.model.sessions.first { $0.id == "b" }?.sessionId?.isEmpty != false)
    #expect(refused.launches().isEmpty)
    try await refused.finish()
}

/// A conversation Claude cannot find ends its resume at the shell, and is gone from disk. The session
/// starts a new one under a new id, keeps that id, and follows the new agent, with nothing reported.
/// One quit at once, its conversation still on disk, is left at the shell.
@MainActor @Test(.timeLimit(.minutes(1))) func aResumeClaudeCannotFindStartsANewConversation() async throws {
    let app = try SessionHarness(sessions: ["a"], missing: ["a"], missingOnDisk: ["conversation-a"])
    defer { app.tearDown() }
    try await app.start()
    try await app.open("a")
    // Recovery first exhausts 500 foreground checks, then waits for the exited agent.
    // Leave room for daemon round trips as well as those deliberate waits.
    try await sessionEventually(timeout: .seconds(30)) { app.launches().count == 2 }
    #expect(app.launches()[0] == "claude --resume conversation-a")
    let words = app.launches()[1].split(separator: " ").map(String.init)
    #expect(words.prefix(2) == ["claude", "--session-id"])
    let id = try #require(words.dropFirst(2).first)
    #expect(id != "conversation-a")
    try await sessionEventually { await app.runtime.transport.patches.contains { $0.path == Routes.task("a") && $0.body.contains(id) } }
    try await sessionEventually { try await app.terminal("a")?.atShell() == false }
    try await Task.sleep(for: .seconds(3.5))
    #expect(app.launches().count == 2, "a new conversation that starts is not started again")
    #expect(app.model.error == nil)
    #expect(app.model.sessions.first { $0.id == "a" }?.sessionId == id)
    try await app.finish()
}

/// A session goes on in the other agent and back, any number of times: its shell is ended and a new
/// one starts that agent in the same worktree, in its own conversation if it has one, told what it
/// missed. A move that fails brings the agent it had back where it was.
@MainActor @Test(.timeLimit(.minutes(1))) func aSessionGoesOnInTheOtherAgentAndBack() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try await app.start()
    try await app.open("a")
    try await sessionEventually { app.launches().count == 1 }
    let backend = app.runtime.transport
    let file = app.fixture.directory.appendingPathComponent("handoff.md")
    func go(_ cli: String, telling text: String) async throws -> String {
        try text.write(to: file, atomically: true, encoding: .utf8)
        await backend.tell(file.path)
        let (before, launched) = (app.terminal("a"), app.launches().count)
        try await sessionEventually { before?.launchedAgentForeground != nil }
        app.model.continueSession("a", in: cli)
        try await sessionEventually { app.terminal("a") != nil && app.terminal("a") !== before }
        #expect(app.model.selection == .session("a"))
        try await app.open("a")
        try await sessionEventually { app.launches().count == launched + 1 }
        return try #require(app.launches().last)
    }
    let codex = try await go("codex", telling: "TOLD-1")
    #expect(codex.hasPrefix("codex ") && codex.hasSuffix(" TOLD-1") && !codex.contains("resume"), "\(codex)")
    #expect(app.model.sessions.first?.cli == "codex")
    #expect(app.model.sessions.first?.worktree == app.fixture.directory.path)
    let claude = try await go("claude", telling: "TOLD-2")
    #expect(claude.hasPrefix("claude --resume conversation-a") && claude.hasSuffix(" TOLD-2"), "\(claude)")
    _ = try await go("codex", telling: "TOLD-3")
    let back = try await go("claude", telling: "TOLD-4")
    #expect(back.hasPrefix("claude --resume conversation-a") && back.hasSuffix(" TOLD-4"), "\(back)")
    #expect(app.model.error == nil)

    await backend.refuseMove(true)
    let stayed = try await go("codex", telling: "TOLD-5")
    #expect(stayed.hasPrefix("claude --resume conversation-a"), "\(stayed)")
    #expect(app.model.sessions.first?.cli == "claude")
    // Said on the session's own screen, the only place a person looking at it can read it.
    func said() -> String? { app.model.viewer.contexts["task:a"]?.error }
    #expect(said()?.contains("Codex is not installed") == true, "\(said() ?? "none")")
    await backend.refuseMove(false)
    _ = try await go("codex", telling: "TOLD-6")
    #expect(said() == nil, "what a failed try said goes with the next")
    try await app.finish()
}

@MainActor @Test(.timeLimit(.minutes(1))) func aPeerCanHandOffAndReturnWithoutMovingTheHostWindow() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try app.installIdlePrompts()
    try await app.start()
    let file = app.fixture.directory.appendingPathComponent("handoff.md")
    try "FROM-PEER".write(to: file, atomically: true, encoding: .utf8)
    await app.runtime.transport.tell(file.path)
    let selection = app.model.selection
    let warning = try await app.model.handoffSession("a", in: "codex", fromPeer: "claude")
    #expect(warning == nil)
    try await sessionEventually { app.terminal("a")?.launchedAgentForeground != nil && app.launches().count == 1 }
    #expect(app.launches()[0].hasPrefix("codex ") && app.launches()[0].hasSuffix(" FROM-PEER"))
    #expect(app.model.selection == selection)
    let first = app.terminal("a")
    for (from, to) in [("claude", "codex"), ("claude", "claude"), ("codex", "unknown")] {
        await #expect(throws: BackendError.self) { try await app.model.handoffSession("a", in: to, fromPeer: from) }
    }
    let run = try #require(first?.termID)
    let turns = try #require(first?.agentTurns)
    turns.setStreamAvailable(true)
    func hook(_ type: String) -> ServerEvent {
        ServerEvent(type: type, projectId: nil, id: nil, runId: run, cli: "codex", sessionId: "codex-a")
    }
    #expect(!turns.idle)
    await #expect(throws: BackendError.self) { try await app.model.handoffSession("a", in: "claude", fromPeer: "codex") }
    #expect(turns.receive(hook("agent-turn-start")))
    await #expect(throws: BackendError.self) { try await app.model.handoffSession("a", in: "claude", fromPeer: "codex") }
    #expect(app.terminal("a") === first)
    #expect(turns.receive(hook("agent-turn-done")))
    _ = try await app.model.handoffSession("a", in: "claude", fromPeer: "codex")
    try await sessionEventually { app.launches().count == 2 && app.terminal("a")?.launchedAgentForeground != nil }
    #expect(app.launches()[1].hasPrefix("claude --resume conversation-a"))
    #expect(app.model.sessions.first?.worktree == app.fixture.directory.path)
    #expect(app.model.selection == selection)
    let replacement = try #require(app.terminal("a"))
    #expect(replacement.ready)
    replacement.agentTurns.setStreamAvailable(true)
    #expect(replacement.agentTurns.receive(ServerEvent(type: "agent-turn-done", projectId: nil, id: nil,
        runId: replacement.termID, cli: "claude", sessionId: "conversation-a")))
    await app.runtime.transport.refuseMove(true)
    await #expect(throws: BackendError.self) { try await app.model.handoffSession("a", in: "codex", fromPeer: "claude") }
    try await sessionEventually { app.launches().count == 3 }
    #expect(app.launches()[2].hasPrefix("claude --resume conversation-a"))
    #expect(app.model.selection == selection)
    try await app.finish()
}

@MainActor @Test(.timeLimit(.minutes(1))) func aPeerWaitsForTheReplacementInTheSelectedTask() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try app.installIdlePrompts()
    try await app.start()
    try await app.model.startUnseen("a")
    let old = try #require(app.terminal("a"))
    #expect(old.ready && old.termID != nil)
    try await sessionEventually { old.launchedAgentForeground != nil }
    app.model.select(.session("a"))
    old.agentTurns.setStreamAvailable(true)
    #expect(old.agentTurns.receive(ServerEvent(type: "agent-turn-done", projectId: nil, id: nil,
        runId: old.termID, cli: "claude", sessionId: "conversation-a")))
    // A stale turn-done hook cannot authorize stopping a different job.
    let known = try #require(old.launchedAgentForeground)
    old.launchedAgentForeground = .init(atShell: false, process: known.process, pgid: Int32.max)
    await #expect(throws: BackendError.self) { try await app.model.handoffSession("a", in: "codex", fromPeer: "claude") }
    #expect(app.terminal("a") === old && old.ready)
    old.launchedAgentForeground = known
    let file = app.fixture.directory.appendingPathComponent("handoff.md")
    try "FROM-PEER".write(to: file, atomically: true, encoding: .utf8)
    await app.runtime.transport.tell(file.path)
    var answered = false
    let handoff = Task {
        defer { answered = true }
        return try await app.model.handoffSession("a", in: "codex", fromPeer: "claude")
    }
    defer { handoff.cancel() }
    try await sessionEventually { app.terminal("a") != nil && app.terminal("a") !== old }
    let replacement = try #require(app.terminal("a"))
    #expect(!answered && !replacement.ready)
    try await app.open("a")
    #expect(try await handoff.value == nil)
    #expect(replacement.ready && replacement.termID != nil)
    #expect(replacement.launchedAgent == "codex" && replacement.launchedAgentForeground?.pgid != nil)
    try await app.finish()
}

@MainActor @Test(.timeLimit(.minutes(1))) func aPeerGetsAWarningIfTheReplacementAgentExitsAtLaunch() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    let stub = app.fixture.directory.appendingPathComponent("bin/codex")
    let original = try String(contentsOf: stub, encoding: .utf8)
    try "#!/bin/sh\nexit 1\n".write(to: stub, atomically: false, encoding: .utf8)
    try await app.start()
    let file = app.fixture.directory.appendingPathComponent("handoff.md")
    try "FROM-PEER".write(to: file, atomically: true, encoding: .utf8)
    await app.runtime.transport.tell(file.path)
    let warning = try await app.model.handoffSession("a", in: "codex", fromPeer: "claude")
    #expect(warning != nil)
    #expect(app.model.sessions.first?.cli == "codex")
    #expect(app.terminal("a")?.launchedAgentForeground == nil)
    #expect(app.terminal("a")?.isLive != true)
    try original.write(to: stub, atomically: false, encoding: .utf8)
    try await app.model.startUnseen("a")
    try await sessionEventually { app.terminal("a")?.launchedAgentForeground != nil }
    #expect(app.terminal("a")?.launchedAgent == "codex")
    try await app.finish()
}

/// A refresh while a session is moving makes it no terminal, which would start the agent that is
/// leaving in the shell the one that comes is to have.
@MainActor @Test(.timeLimit(.minutes(1))) func aRefreshDuringAMoveDoesNotBringTheOldAgentBack() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try await app.start()
    try await app.open("a")
    try await sessionEventually { app.terminal("a")?.launchedAgentForeground != nil }
    let backend = app.runtime.transport
    await backend.holdMove(true)
    app.model.continueSession("a", in: "codex")
    try await sessionEventually { await backend.paths.contains(Routes.taskContinue("a")) }
    let reads = await backend.paths.filter { $0 == Routes.TASKS }.count
    app.model.refresh()
    try await sessionEventually { await backend.paths.filter { $0 == Routes.TASKS }.count > reads }
    try await Task.sleep(for: .milliseconds(300))
    #expect(app.terminal("a") == nil)
    await backend.holdMove(false)
    try await sessionEventually { app.terminal("a") != nil }
    try await app.open("a")
    try await sessionEventually { app.launches().count == 2 }
    #expect(app.launches()[1].hasPrefix("codex"))
    try await app.finish()
}

/// A shell that outlived a relaunch, in a session not opened since, may have its agent mid-turn:
/// the session is shown, and nothing is ended or moved.
@MainActor @Test(.timeLimit(.minutes(1))) func aSurvivingShellNotOpenedYetIsShownRatherThanEnded() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try await app.start()
    let before = TerminalSession(pairKey: "a", cwd: app.fixture.directory.path, paired: true, configuration: app.fixture.config,
                                 shellPath: app.fixture.shell)
    let window = mountOffscreen(before)
    defer { window.close() }
    await before.start()
    try await sessionEventually { before.termID != nil }
    before.disconnect()
    let host = PtydHost(configuration: app.fixture.config)
    let shell = try #require(try await host.pairedShells()["a"])
    #expect(app.terminal("a")?.termID == nil)
    app.model.briefNotice = .seconds(2)
    app.model.continueSession("a", in: "codex")
    func said() -> String? { app.model.viewer.contexts["task:a"]?.error }
    try await sessionEventually { said() != nil }
    #expect(said()?.contains("may still be working") == true, "\(said() ?? "none")")
    #expect(app.model.selection == .session("a"))
    #expect(app.model.sessions.first?.cli == "claude")
    #expect(try await host.pairedShells()["a"] == shell)
    #expect(await !app.runtime.transport.paths.contains(Routes.taskContinue("a")))
    try await sessionEventually { said() == nil }
    try await app.finish()
}

/// A pane's shell that outlived the app, a crash's, is its tab's again: shown, told of to paired devices, and there to be closed.
@MainActor @Test(.timeLimit(.minutes(1))) func aPaneShellThatOutlivedTheAppIsItsTabsAgain() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    let key = AppViewModel.shellKey(.terminal, contextID: "task:a")
    let before = TerminalSession(pairKey: key, cwd: app.fixture.directory.path, paired: true, configuration: app.fixture.config, shellPath: app.fixture.shell)
    let window = mountOffscreen(before)
    defer { window.close() }
    await before.start()
    try await sessionEventually { before.termID != nil }
    before.disconnect()
    let host = PtydHost(configuration: app.fixture.config)
    let shell = try #require(try await host.pairedShells()[key])
    try await app.start()
    let context = app.model.viewer.restore(id: "task:a", url: "", title: "a")
    context.openTool(.terminal)
    try await sessionEventually { !context.isBlank(.tool(.terminal)) }
    #expect(BrowserViewport.shared(context).map(\.id) == [WorkspaceToolTab.terminal.id])
    await context.workspaceViewModel?.prepareShell(.terminal)
    #expect(app.model.workspaceShell(.terminal, in: context) != nil)
    #expect(try await host.pairedShells()[key] == shell, "the same one")
    context.closeByHand(.tool(.terminal))
    #expect(context.isBlank(.tool(.terminal)))
    for _ in 0..<200 where try await host.pairedShells()[key] != nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(try await host.pairedShells()[key] == nil, "ended with its tab")
    try await app.finish()
}

/// A link a background session's CLI opens goes in that session's own panel, and the person stays in
/// the session they are working in. A link they click still shows the session it is in.
@MainActor @Test(.timeLimit(.minutes(1))) func aLinkABackgroundSessionOpensDoesNotSwitchToIt() async throws {
    let app = try SessionHarness(sessions: ["a", "b"])
    defer { app.tearDown() }
    try await app.start()
    try await app.openAll()
    let behind = try #require(app.model.viewer.contexts["task:a"]), shown = try #require(app.model.viewer.contexts["task:b"])
    let terminal = try #require(app.terminal("a")), link = "http://127.0.0.1:1/login"
    #expect(app.model.selection == .session("b"))

    app.runtime.openURL(link, terminal: try #require(terminal.termID))
    #expect(app.model.selection == .session("b") && app.model.viewer.activeContextID == "task:b")
    #expect(behind.activePage?.url == link && behind.pane == .term, "waiting in its own session's panel")
    #expect(!shown.pages.contains { $0.url == link })

    // Nor away from a page that is no session at all.
    app.model.select(.overview)
    app.runtime.openURL("http://127.0.0.1:1/again", terminal: try #require(terminal.termID))
    #expect(app.model.selection == .overview && behind.activePage?.url == "http://127.0.0.1:1/again")

    terminal.openLink(link, terminal.cwd, false)
    #expect(app.model.selection == .session("a") && behind.activePage?.url == link)
    try await app.finish()
}

@MainActor @Test func aFailedPeerMoveLeavesAnUnopenedTaskStopped() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try await app.start()
    await app.runtime.transport.refuseMove(true)
    await #expect(throws: BackendError.self) { try await app.model.handoffSession("a", in: "codex", fromPeer: "claude") }
    #expect(app.terminal("a")?.started != true && app.launches().isEmpty)
    try await app.finish()
}

@MainActor @Test func aPeerCannotDiscardADraftOrInterruptWorkBeforeTheHookArrives() {
    for screen in ["› host draft", "› \n  second line", "Continue?", "• Working (esc to interrupt)\n› Ask Codex to do anything"] {
        #expect(!RemoteAgentPrompt.canLeave(driver: CodexDriver(), screen: screen))
    }
    for screen in ["❯", "────────────\n❯ host draft\n────────────", "esc to interrupt\n────────────\n❯\n────────────"] {
        #expect(!RemoteAgentPrompt.canLeave(driver: ClaudeDriver(), screen: screen))
    }
}

/// A paired Mac works a session's panel here with nothing of it on this Mac's screen: a terminal opened, typed in and
/// closed, and a page opened by what was typed for an address.
@MainActor @Test(.timeLimit(.minutes(1))) func aPairedMacOpensTypesInAndClosesASessionsTabs() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try await app.start()
    let model = app.model, session = try #require(model.sessions.first { $0.id == "a" })
    #expect(model.tabKinds(for: session) == ["changes", "page", "terminal"], "no simulator for what is no Xcode project")
    func change(_ op: String, _ args: JSONValue) async throws -> JSONValue? { try await model.changeRemoteTab(op, task: "a", args: args) }
    func open(_ args: JSONValue) async throws -> RemoteBrowserFrame.Tab { try #require(try await change("open-tab", args)).decode(RemoteBrowserFrame.Tab.self) }

    let tab = try await open(["kind": "terminal"])
    let context = try #require(model.viewer.contexts["task:a"])
    #expect(tab.kind == "terminal" && context.activeID == tab.id)
    let tool = try #require(WorkspaceToolTab(id: tab.id)), shell = try #require(model.workspaceShell(tool, in: context))
    var request = RemoteBrowserRequest(task: "a", tab: tab.id, width: 640, height: 400), frame = try await BrowserViewport.frame(in: context, viewer: "mac", request: request)
    func look(_ typed: [RemoteStroke]? = nil) async throws {
        request.cursor = frame.cursor
        request.input = typed.map { .init(x: 0.5, y: 0.5, typed: $0) }
        frame = try await BrowserViewport.frame(in: context, viewer: "mac", request: request)
    }
    // It starts because it is looked at, and says when it can be typed in.
    try await sessionEventually { if frame.types != true { try await look() }; return frame.types == true }
    #expect(!frame.acceptsInput && frame.page == nil, "typed in, and not clicked")
    let made = app.fixture.directory.appendingPathComponent("typed")
    // The wrong word is taken back by ⌘⌫ there, as here.
    try await look([.words("wrong"), .key(.delete, [.command]), .words("printf 'né%s' 1x > '\(made.path)'"), .key(.left), .key(.right), .key(.enter)])
    try await sessionEventually { (try? String(contentsOf: made, encoding: .utf8)) == "né1x" }
    // Control-C ends what runs: the line after it is run.
    let after = app.fixture.directory.appendingPathComponent("after")
    try await look([.words("sleep 50"), .key(.enter)])
    try await Task.sleep(for: .milliseconds(300))
    try await look([.letter("c", [.control]), .words("touch '\(after.path)'"), .key(.enter)])
    try await sessionEventually { FileManager.default.fileExists(atPath: after.path) }

    _ = try await change("close-tab", ["tab": .string(tab.id)])
    // The empty tab is left here, which that Mac is told nothing of, and the next one asked for is opened in it.
    #expect(context.tabs.map(\.id) == [tab.id] && context.isBlank(.tool(tool)) && context.remotePanel == nil && model.workspaceShell(tool, in: context) == nil)
    #expect(BrowserViewport.shared(context).isEmpty)
    let again = try await open(["kind": "terminal"]), other = try #require(model.workspaceShell(tool, in: context))
    #expect(again.id == tab.id && other !== shell && context.tabs.count == 1)
    _ = try await change("close-tab", ["tab": .string(tab.id)])
    #expect(try await change("close-tab", ["tab": .string(tab.id)]) == nil, "closed already is what was asked for")

    // As this Mac's own field reads it.
    let page = try await open(["kind": "page", "address": "localhost:1"])
    #expect(page.kind == "page" && context.tabs.map(\.id) == [tab.id, page.id])
    #expect(context.activePage?.url == "http://localhost:1")
    #expect(try AppViewModel.remoteAddress("two words").host == "www.google.com")
    for refused: JSONValue in [["kind": "page", "address": "file:///etc/passwd"], ["kind": "page"], ["kind": "chat"], ["kind": "files"], [:]] {
        await #expect(throws: BackendError.self) { _ = try await change("open-tab", refused) }
    }
    #expect(context.tabs.map(\.id) == [tab.id, page.id])
    await #expect(throws: BackendError.self) { _ = try await model.changeRemoteTab("open-tab", task: "gone", args: ["kind": "terminal"]) }
}

/// A session a paired Mac started, or one open here, takes the size that Mac has room for, until it is opened here.
@MainActor @Test(.timeLimit(.minutes(1))) func aSessionIsAsLargeAsThePairedMacUsingItUntilItIsOpenedHere() async throws {
    let app = try SessionHarness(sessions: ["a"])
    defer { app.tearDown() }
    try await app.start()
    func fit(_ cols: Double, _ rows: Double) async throws { _ = try await app.model.performRemoteCommand(op: "fit-terminal", task: "a", project: nil, args: ["cols": .number(cols), "rows": .number(rows)]) }
    await #expect(throws: BackendError.self, "not running") { try await fit(150, 60) }
    try await app.model.startUnseen("a")
    let terminal = try #require(app.terminal("a")), first = try #require(terminal.sharedGrid)
    try await fit(150, 60)
    try await sessionEventually { terminal.sharedGrid == PtyGrid(cols: 150, rows: 60) }
    for (cols, rows) in [(5.0, 60.0), (150, 2), (9000, 60), (99.5, 60), (-3, 60)] { await #expect(throws: BackendError.self) { try await fit(cols, rows) } }
    #expect(first != PtyGrid(cols: 150, rows: 60) && terminal.surface.fitted?.cols == 150)
    try await app.open("a")
    try await sessionEventually { terminal.sharedGrid.map { $0.cols != 150 && $0.rows != 60 } == true }
    #expect(terminal.surface.fitted == nil)
}
