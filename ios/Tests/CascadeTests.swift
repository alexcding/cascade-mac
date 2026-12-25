import Foundation
import Testing
@testable import Cascade

private let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "new")
private let session = Session(id: "s", projectId: "p", name: "Fix login", title: "", branch: "fix",
                              worktree: "/work/fix", cli: "test-agent")

private actor Store: MacStoring {
    var saved = [PairedMac(id: "host", name: "Studio", address: "old.local:8000", token: "old")]
    var fail = false
    func rejectChanges() { fail = true }
    func load() -> [PairedMac] { saved }
    func save(_ macs: [PairedMac]) throws {
        if fail { throw RemoteError(message: "Keychain unavailable") }
        saved = macs
    }
}

private struct Discovery: Discovering {
    var results: [NearbyMac] = []
    func browse() -> AsyncStream<[NearbyMac]> {
        AsyncStream { $0.yield(results); $0.finish() }
    }
}

private actor Remote: RemoteServing {
    nonisolated let events = AsyncThrowingStream<RemoteChanges, Error>.makeStream()
    @MainActor func changes(on mac: PairedMac) throws -> RemoteFeed<RemoteChanges> {
        RemoteFeed(values: events.stream)
    }
    var sidebar: [SidebarGroup]?
    var tasks = [session]
    var threads: [ChatSummary] = []
    func arrange(_ order: [SidebarGroup], tasks: [Session], threads: [ChatSummary]) {
        sidebar = order
        self.tasks = tasks
        self.threads = threads
    }
    var stateReads = 0
    var checkedMacs = [PairedMac]()
    func states(on mac: PairedMac) throws -> SessionReport {
        checkedMacs.append(mac)
        if failNext {
            failNext = false
            throw RemoteError(message: "Connection lost")
        }
        stateReads += 1
        return SessionReport(states: ["s": SessionState(live: true, busy: true, needsInput: false, runId: "live", said: "", active: nil)], sidebar: sidebar)
    }
    var listReads = 0
    var chatListReads = 0
    var threadReads = [String]()
    private var chatGate: AsyncStream<Void>?
    func pauseChatList() -> AsyncStream<Void>.Continuation {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        chatGate = stream
        return continuation
    }
    func chats(on mac: PairedMac) async -> [ChatSummary] {
        chatListReads += 1
        if let chatGate { for await _ in chatGate {} }
        return threads
    }
    func chat(on mac: PairedMac, thread: String, since: String?) -> Transcript {
        threadReads.append(thread)
        return Transcript(revision: "1", snapshot: nil)
    }
    var commandHosts = [String]()
    func command(on mac: PairedMac, _ command: SessionCommand) -> CommandReply {
        commandHosts.append(mac.id)
        return CommandReply()
    }
    func completions(on mac: PairedMac, task: String, files: String?) -> CompletionReply {
        CompletionReply(commands: [.init(name: "help", description: "Help", hint: "")],
                        entries: [.init(path: "My File.swift", kind: "file")])
    }

    var previous: [String: String]?
    var cursors = [String?]()

    func pair(address: String, code: String, label: String, held: [String: String]) -> PairedMac {
        previous = held
        return mac
    }

    var failNext = false
    func disconnect() { failNext = true }
    func sessions(on mac: PairedMac) throws -> SessionSnapshot {
        listReads += 1
        if failNext {
            failNext = false
            throw RemoteError(message: "Connection lost")
        }
        return SessionSnapshot(projects: [.init(id: "p", name: "Cascade")], tasks: tasks, states: [:], sidebar: sidebar)
    }

    func transcript(on mac: PairedMac, task: String, since: String?) throws -> Transcript {
        cursors.append(since)
        return Transcript(revision: "v1", snapshot: since == nil ? "snapshot" : nil)
    }

    var messages: [String] = []
    private var gate: AsyncStream<Void>?
    func pauseSends() -> AsyncStream<Void>.Continuation {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        gate = stream
        return continuation
    }

    func message(on mac: PairedMac, task: String, run: String, text: String) async throws {
        guard task == session.id, run == "live" else { throw RemoteError(message: "Session changed") }
        messages.append(text)
        if let gate { for await _ in gate {} }
    }
}

@MainActor private final class Terminal: TerminalServing {
    var writes = [String]()
    var open = false
    var ready = true
    private var frames: TerminalFrames.Continuation?
    var completed: UInt64 = 0 { didSet { publish() } }
    private func publish() {
        frames?.yield(TerminalScreen(text: "ready", truncated: false, completedLines: completed))
    }
    func connect(mac: PairedMac, task: String, run: String) -> TerminalFrames {
        let (stream, continuation) = TerminalFrames.makeStream()
        frames = continuation
        open = true
        publish()
        return stream
    }
    func close() {
        open = false
        frames?.finish()
        frames = nil
    }
    func write(_ data: String, line: Bool) -> Bool {
        if ready { writes.append(data) }
        return ready
    }
}

@MainActor struct CascadeTests {
    private let store = Store()
    private let remote = Remote()
    private let terminal = Terminal()
    private var container: AppContainer {
        AppContainer(remote: remote, store: store, discovery: Discovery(), makeTerminal: { terminal })
    }

    @Test func pairingRequiresAddressAndSixASCIIDigits() async {
        let model = container.connections()
        await model.load()
        model.address = "studio.local:8010"
        for code in ["", "12345", "1234567", "１２３４５６", "12345a"] {
            model.code = code
            #expect(!model.canPair)
        }
        model.code = "012345"
        for address in ["host", "host:0", "host:65536", "https://host:443", "host:123/a"] {
            model.address = address
            #expect(!model.canPair)
        }
        model.address = "[::1]:8010"
        #expect(model.canPair)
    }

    @Test func pairingReplacesThePinnedHostAndNavigates() async throws {
        let model = container.connections()
        await model.load()
        model.address = mac.address
        model.code = "123456"
        let paired = await model.pair(label: "iPhone")
        let coordinator = AppCoordinator()
        coordinator.pairing = true
        coordinator.paired(try #require(paired))
        #expect(!coordinator.pairing)
        #expect(coordinator.macID == "host")
        #expect(await remote.previous == ["host": "old"])
        #expect(await store.saved.map(\.token) == ["new"])
        #expect(model.macs.count == 1)
        await model.forget(mac.id)
        #expect(await store.saved.isEmpty)
        #expect(model.macs.isEmpty)
    }

    @Test func pairingAnotherMacRetainsTheFirstGrant() async throws {
        let other = PairedMac(id: "other", name: "Studio", address: "other.local:8000", token: "kept")
        try await store.save([other])
        let model = container.connections()
        await model.load()
        model.address = mac.address
        model.code = "123456"
        _ = await model.pair(label: "iPhone")
        #expect(model.macs.map(\.id) == [mac.id, other.id])
        let reopened = container.connections()
        await reopened.load()
        #expect(reopened.mac(other.id)?.token == other.token)
        #expect(reopened.mac(mac.id)?.token == mac.token)
        await reopened.forget(mac.id)
        #expect(await store.saved.map(\.id) == [other.id])
    }

    @Test func launchRestoresLastMacAndRespectsSettingsTab() async throws {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        try await store.save([other, mac])
        let model = container.connections()
        let coordinator = AppCoordinator()
        coordinator.restore(model, lastMacID: mac.id)
        #expect(coordinator.macID == nil)
        await model.load()
        coordinator.restore(model, lastMacID: mac.id)
        #expect(coordinator.macID == mac.id)
        coordinator.tab = .settings
        coordinator.restore(model, lastMacID: mac.id)
        #expect(coordinator.tab == .settings)
    }

    @Test func launchUsesMostRecentPairingUntilTheLastMacIsForgotten() async {
        let model = container.connections()
        await model.load()
        let first = AppCoordinator()
        first.restore(model, lastMacID: "forgotten")
        #expect(first.macID == mac.id)
        await model.forget(mac.id)
        let next = AppCoordinator()
        next.restore(model, lastMacID: mac.id)
        #expect(next.macID == nil)
        #expect(!next.pairing)
    }

    @Test func failedStorageDoesNotPublishAnUnrecoverablePairing() async {
        let model = container.connections()
        await model.load()
        await store.rejectChanges()
        model.address = mac.address
        model.code = "123456"
        let result = await model.pair(label: "iPad")
        #expect(result == nil)
        #expect(model.mac(mac.id)?.token == "old")
        #expect(model.pairingError != nil)
    }

    @Test func rediscoveryVerifiesTheNewEndpointAndKeepsTheSelectedDrafts() async throws {
        let other = try #require(NearbyMac(["id": "other", "host": "other.local", "port": "1234"]))
        let nearby = try #require(NearbyMac(["id": mac.id, "host": "new.local", "port": "9010"]))
        let moved = PairedMac(id: mac.id, name: mac.name, address: nearby.address, token: mac.token)
        try await store.save([mac])
        let connections = ConnectionsViewModel(remote: remote, store: store, discovery: Discovery(results: [other, nearby]))
        await connections.load()
        let app = AppCoordinator()
        app.focus(mac)
        let list = SessionDirectory(macs: [mac], app: app, container: container)
        list.active?.workspace.select(session, run: "live")
        list.active?.workspace.conversation?.draft = "keep"
        list.active?.workspace.terminal?.draft = "pwd"
        await remote.disconnect()
        await connections.rediscover(mac)
        #expect(connections.macs == [mac])
        #expect(await store.saved == [mac])
        await connections.rediscover(mac)
        #expect(await remote.checkedMacs == [moved, moved])
        #expect(await store.saved == [moved])
        list.sync(connections.macs)
        let host = try #require(list.active)
        #expect(host.workspace.selected == session)
        #expect(host.workspace.conversation?.mac == moved)
        #expect(host.workspace.conversation?.draft == "keep")
        host.workspace.select(session, run: "live")
        #expect(host.workspace.terminal?.draft == "pwd")
    }

    @Test func firstSelectionWaitsForALeadingChatAndRespectsManualSelection() async throws {
        let chat = ChatSummary(id: "c", projectId: "p", title: "Notes", workingDirectory: nil,
                               parentThreadId: nil, worktreePath: nil, updatedAt: nil)
        await remote.arrange([.init(folder: "chats", items: ["chat:c"]), .init(folder: "p", items: ["s"])],
                             tasks: [session], threads: [chat])
        let model = container.sessions(mac)
        let workspace = SessionCoordinator(container: container, mac: mac)
        let manual = SessionCoordinator(container: container, mac: mac)
        let gate = await remote.pauseChatList()
        defer { gate.finish() }
        let load = Task { await model.refresh() }
        for _ in 0..<100 where model.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.snapshot != nil)
        workspace.reconcile(model)
        #expect(workspace.selected == nil)
        manual.select(session, run: nil)
        gate.finish()
        await load.value
        workspace.reconcile(model)
        manual.reconcile(model)
        #expect(workspace.selected?.chatID == "c")
        #expect(manual.selected == session)
    }

    @Test func eventStreamRefreshesOnlyChangedListsAndRecoversOnDisconnect() async throws {
        let sessions = container.sessions(mac)
        let events = remote.events.continuation
        var updates = 0
        let monitor = Task { await sessions.monitor { _ in updates += 1 } }
        defer { monitor.cancel() }
        events.yield(RemoteChanges(full: true))
        events.yield(RemoteChanges(status: true))
        events.yield(RemoteChanges(threads: ["unrelated"]))
        for _ in 0..<100 where updates < 3 { try await Task.sleep(for: .milliseconds(5)) }
        try #require(updates == 3)
        #expect(sessions.eventsLive)
        #expect(sessions.snapshot?.states["s"]?.busy == true)
        #expect(await remote.listReads == 1)
        #expect(await remote.chatListReads == 1)
        #expect(await remote.stateReads == 1)
        events.yield(RemoteChanges(chats: true))
        events.finish(throwing: RemoteError(message: "Disconnected"))
        for _ in 0..<100 where updates < 5 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!sessions.eventsLive)
        #expect(await remote.listReads == 2)
        #expect(await remote.chatListReads == 3)
        #expect(await remote.stateReads == 1)
    }

    @Test func onlySelectedThreadWakesForChatEvents() async throws {
        var selected = session
        selected.chatID = "selected"
        let chat = container.conversation(mac, session: selected)
        let sessions = container.sessions(mac)
        let feed = Task { await sessions.monitor { chat.changed($0, sessions: sessions) } }
        defer { feed.cancel() }
        remote.events.continuation.yield(RemoteChanges(full: true))
        for _ in 0..<100 where sessions.snapshot == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(sessions.eventsLive)
        let monitor = Task { await chat.watch(sessions) }
        defer { monitor.cancel() }
        for _ in 0..<100 where chat.revision == nil { try await Task.sleep(for: .milliseconds(5)) }
        try #require(chat.revision == "1")
        remote.events.continuation.yield(RemoteChanges(threads: ["other"]))
        try await Task.sleep(for: .milliseconds(2100))
        #expect(await remote.threadReads == ["selected"])
        remote.events.continuation.yield(RemoteChanges(threads: ["selected"]))
        for _ in 0..<100 {
            if await remote.threadReads.count == 2 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await remote.threadReads == ["selected", "selected"])
        #expect(chat.refreshDelay(eventsLive: true, busy: false) == .seconds(60))
        #expect(chat.refreshDelay(eventsLive: false, busy: false) == .seconds(2))
        let agent = container.conversation(mac, session: session)
        #expect(agent.refreshDelay(eventsLive: true, busy: true) == .seconds(2))
        #expect(agent.refreshDelay(eventsLive: true, busy: false) == .seconds(15))
    }

    @Test func nativeStreamReportsConnectionFailureAndCloses() async throws {
        let local = PairedMac(id: mac.id, name: "Test", address: "127.0.0.1:0", token: "unused")
        let service = TerminalService()
        let frames = try service.connect(mac: local, task: session.id, run: "test")
        defer { service.close() }
        do {
            for try await _ in frames { Issue.record("Unexpected terminal frame") }
            Issue.record("Missing stream error")
        } catch { #expect(error is RemoteError) }
    }

    @Test func sidebarFollowsMacOrderAndChangesWithoutResortingOrChangingSelection() async {
        let second = Session(id: "two", projectId: "p", name: "Zebra", title: "", branch: "", worktree: "", cli: "test-agent")
        let chat = ChatSummary(id: "c", projectId: "other", title: "Notes", workingDirectory: nil,
                               parentThreadId: nil, worktreePath: "/former/session", updatedAt: nil)
        let model = container.sessions(mac)
        let workspace = SessionCoordinator(container: container, mac: mac)
        await remote.arrange([.init(folder: "p", items: ["two", "s"]), .init(folder: "chats", items: ["chat:c"])],
                             tasks: [session, second], threads: [chat])
        await model.refresh()
        workspace.reconcile(model)
        #expect(workspace.selected == second)
        #expect(model.groups().flatMap(\.sessions).map(\.id) == ["two", "s", "chat:c"])
        #expect(model.groups(search: "Cascade").first?.sessions == [second, session])
        await remote.arrange([.init(folder: nil, items: ["s", "chat:c", "two"])], tasks: [session, second], threads: [chat])
        await model.refresh(RemoteChanges(status: true))
        workspace.reconcile(model)
        #expect(workspace.selected == second)
        #expect(model.groups().flatMap(\.sessions).map(\.id) == ["s", "chat:c", "two"])
        #expect(model.groups().first?.name == nil)
        #expect(await remote.listReads == 1)
        await remote.arrange([], tasks: [session, second], threads: [chat])
        await model.refresh(RemoteChanges(status: true))
        #expect(model.groups().isEmpty)
    }

    @Test func projectSearchAndStoppedSessions() async {
        let model = container.sessions(mac)
        await model.refresh()
        #expect(model.groups(search: "CaScAdE").first?.sessions == [session])
        #expect(model.groups(search: "missing").isEmpty)
        let stopped = SessionState(live: false, busy: false, needsInput: false, runId: "old", said: nil, active: nil)
        #expect(stopped.terminal == nil)
    }

    @Test func switchingMacsAndForgettingCurrentMac() async throws {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        try await store.save([mac, other])
        let model = container.connections()
        await model.load()
        let coordinator = AppCoordinator()
        coordinator.restore(model, lastMacID: mac.id)
        coordinator.tab = .settings
        coordinator.paired(other)
        #expect(coordinator.tab == .sessions)
        #expect(coordinator.macID == other.id)
        await model.forget(other.id)
        coordinator.reconcile(model)
        #expect(coordinator.macID == mac.id)
        await model.forget(mac.id)
        coordinator.reconcile(model)
        #expect(coordinator.macID == nil)
    }

    @Test func sidebarMonitorsAllMacsButKeepsOnlyOneDetail() async throws {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        let app = AppCoordinator()
        app.focus(mac)
        let list = SessionDirectory(macs: [mac, other], app: app, container: container)
        let first = list.hosts[0], second = list.hosts[1]
        #expect(list.monitored.map { $0.model.mac } == [mac])
        list.sidebar = true
        #expect(list.monitored.map { $0.model.mac } == [mac, other])
        await list.refreshAll()
        list.reconcile()
        #expect(first.workspace.selected == session)
        #expect(second.model.snapshot?.tasks == [session])
        #expect(second.workspace.conversation == nil)
        #expect(await remote.cursors.isEmpty)

        first.workspace.select(session, run: "live")
        first.workspace.conversation?.draft = "first draft"
        first.workspace.terminal?.draft = "first command"
        list.select(session, on: second)
        #expect(first.workspace.conversation == nil)
        #expect(first.workspace.terminal == nil)
        #expect(second.workspace.conversation?.mac == other)
        #expect(second.workspace.conversation?.draft == "")
        #expect(list.monitored.map { $0.model.mac } == [other])
        second.workspace.conversation?.draft = "second draft"
        list.select(session, on: first)
        first.workspace.select(session, run: "live")
        #expect(first.workspace.conversation?.draft == "first draft")
        #expect(first.workspace.terminal?.draft == "first command")
        #expect(second.workspace.conversation == nil)
        app.tab = .settings
        #expect(list.monitored.isEmpty)
    }

    @Test func offlineMacDoesNotBlockSessionsAndActionsOnAnotherMac() async throws {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        let app = AppCoordinator()
        app.focus(mac)
        let list = SessionDirectory(macs: [mac, other], app: app, container: container)
        let first = list.hosts[0], second = list.hosts[1]
        await remote.disconnect()
        await first.model.refresh()
        await second.model.refresh()
        #expect(first.model.error != nil)
        #expect(second.model.snapshot?.tasks == [session])
        list.form = .init(host: second, action: .start(session))
        let form = try #require(list.form)
        _ = try await form.host.model.perform(.init(op: .start, task: session.id))
        #expect(await remote.commandHosts == [other.id])
        #expect(app.macID == mac.id)
        list.sync([mac])
        #expect(list.form == nil)
        #expect(list.active === first)
    }

    @Test func replacingCredentialsDropsOldSessionState() async {
        let app = AppCoordinator()
        app.focus(mac)
        let list = SessionDirectory(macs: [mac], app: app, container: container)
        let old = list.hosts[0]
        await list.refreshAll()
        list.reconcile()
        #expect(old.workspace.selected == session)
        let replacement = PairedMac(id: mac.id, name: mac.name, address: mac.address, token: "replacement")
        list.sync([replacement])
        #expect(old.workspace.selected == nil)
        #expect(list.active?.model.mac == replacement)
        #expect(list.active?.model.snapshot == nil)
    }

    @Test func sidebarUsesMacPreviewAndChatStatus() throws {
        func state(_ said: String?, busy: Bool = false, waiting: Bool = false) -> SessionState {
            SessionState(live: true, busy: busy, needsInput: waiting, runId: nil, said: said, active: 100)
        }
        #expect(state(nil).preview == nil)
        #expect(state("").preview == "No messages yet")
        #expect(state("", busy: true).preview == "Thinking")
        #expect(state("", busy: true, waiting: true).preview == "Waiting for your answer")
        #expect(state("Ready").preview == "Ready")
        #expect(state("").age(now: Date(timeIntervalSince1970: 120)) == "now")
        let chat = try JSONDecoder().decode(ChatSummary.self, from: Data(#"{"id":"a","projectId":"p","title":"Test","session":{"status":"starting"},"hasPendingUserInput":true}"#.utf8))
        #expect(chat.state.busy)
        #expect(chat.state.needsInput)
    }

    @Test func transientErrorKeepsLastSnapshotAndAllowsFurtherRefresh() async {
        let model = container.sessions(mac)
        await model.refresh()
        let previous = model.revision
        await remote.disconnect()
        await model.refresh()
        #expect(model.error != nil)
        #expect(model.groups().first?.sessions == [session])
        await model.refresh()
        #expect(model.error == nil)
        #expect(model.revision == previous)
    }

    @Test func changingSessionsKeepsDraftsSeparateAndNeverSends() async {
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: "one")
        workspace.conversation?.draft = "First message"
        workspace.terminal?.draft = "echo first"
        workspace.showingTerminal = true
        let shell = Session(id: "shell", projectId: "p", name: "Shell", title: "", branch: "", worktree: "", cli: "")
        workspace.select(shell, run: "two")
        #expect(workspace.showingTerminal)
        #expect(workspace.terminal?.draft.isEmpty == true)
        workspace.select(session, run: "new")
        #expect(!workspace.showingTerminal)
        #expect(workspace.terminal?.run == "new")
        #expect(workspace.conversation?.draft == "First message")
        #expect(workspace.terminal?.draft == "echo first")
        #expect(terminal.writes.isEmpty)
        #expect(await remote.messages.isEmpty)
    }

    @Test func dialogOffersToolsForTheCurrentComposer() {
        #expect(ComposerTool.available(draft: "", mode: .chat, agent: true) == [.commands, .mention, .code])
        #expect(ComposerTool.available(draft: "review", mode: .chat, agent: true) == [.mention, .code, .clear])
        #expect(ComposerTool.available(draft: "", mode: .terminal, agent: true) == [.commands, .mention, .keys])
        #expect(ComposerTool.available(draft: "echo", mode: .terminal, agent: false) == [.keys, .clear])
    }

    @Test func dismissingActionsOnlyTargetsTheOriginalComposer() async {
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: "original")
        workspace.pendingTool = .commands
        workspace.finishActions()
        #expect(workspace.conversation?.composerTool == .commands)
        #expect(workspace.terminal?.composerTool == nil)
        #expect(workspace.pendingTool == nil)
        workspace.showingTerminal = true
        workspace.pendingTool = .keys
        workspace.finishActions()
        #expect(workspace.terminal?.composerTool == .keys)
        workspace.showingActions = true
        workspace.pendingTool = .clear
        workspace.select(session, run: "replacement")
        workspace.finishActions()
        #expect(!workspace.showingActions)
        #expect(workspace.pendingTool == nil)
        #expect(workspace.terminal?.composerTool == nil)
        #expect(workspace.conversation?.composerTool == .commands)
        #expect(terminal.writes.isEmpty)
        #expect(await remote.messages.isEmpty)
    }

    @Test func olderHostsExcludeSubagentsAndWorktreeChats() {
        func chat(parent: String? = nil, worktree: String? = nil) -> Session? {
            ChatSummary(id: "a", projectId: "p", title: "First", workingDirectory: nil,
                        parentThreadId: parent, worktreePath: worktree, updatedAt: nil).listedSession(usingMacSidebar: false)
        }
        #expect(chat()?.chatID == "a")
        #expect(chat(parent: "parent") == nil)
        #expect(chat(worktree: "/work") == nil)
    }

    @Test func remoteCommandsRequireAProjectOrCompleteRemovalPlan() async {
        let model = container.sessions(mac)
        await model.refresh()
        let removal = SessionActionModel(action: .remove(session), sessions: model)
        #expect(removal.command == nil)
        await removal.load()
        #expect(removal.error != nil)
        #expect(removal.command == nil)
        let create = SessionActionModel(action: .create(nil), sessions: model)
        #expect(create.command == nil)
        create.branch = "  feature/login  "
        #expect(create.command?.args.branch == "feature/login")
        create.prompt = "Test"
        #expect(create.command?.project == "p")
        #expect(create.command?.args.prompt == "Test")
        create.agent = .shell
        #expect(create.command?.args.prompt == nil)
        create.project = ""
        #expect(create.command == nil)
    }

    @Test func commandAndFileSuggestionsFollowTheCaret() async throws {
        let suggestions = ComposerSuggestions(mac: mac, task: session.id, remote: remote)
        func word(_ text: String) -> ComposerSuggestions.Word? { .init(text, at: text.endIndex) }
        #expect(word("path /tmp") == nil)
        #expect(word("user@host") == nil)
        #expect(word("/tmp/file") == nil)
        await suggestions.update(word("/he"))
        #expect(suggestions.items.first?.insert == "/help ")
        let draft = "Check @MyFile before committing"
        let caret = draft.index(draft.startIndex, offsetBy: 9)
        let match = try #require(ComposerSuggestions.Word(draft, at: caret))
        #expect(match.query == "My")
        #expect(draft[match.range] == "@MyFile")
        await suggestions.update(match)
        #expect(suggestions.items.first?.insert == "@My\\ File.swift ")
        await suggestions.update(nil)
        #expect(suggestions.items.isEmpty)
    }

    @Test func unchangedTranscriptKeepsItsSnapshot() async {
        let model = container.conversation(mac, session: session)
        await model.refresh()
        await model.refresh()
        #expect(await remote.cursors == [nil, "v1"])
        #expect(model.snapshot == "snapshot")
    }

    @Test func renameKeepsThePollingConversation() async throws {
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: "live")
        let chat = try #require(workspace.conversation)
        await chat.refresh()
        let renamed = Session(id: session.id, projectId: session.projectId, name: "Renamed", title: "",
                              branch: session.branch, worktree: session.worktree, cli: session.cli)
        workspace.select(renamed, run: "live")
        #expect(workspace.conversation === chat)
        #expect(workspace.selected?.label == "Renamed")
        #expect(workspace.conversation?.snapshot == "snapshot")
    }

    @Test func sendingSurvivesSwitchingSessions() async throws {
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: "live")
        let chat = try #require(workspace.conversation)
        let gate = await remote.pauseSends()
        defer { gate.finish() }
        chat.draft = "once"
        let sending = Task { await chat.send(run: "live") }
        while !chat.sending { await Task.yield() }
        workspace.select(nil, run: nil)
        workspace.select(session, run: "live")
        #expect(workspace.conversation?.sending == true)
        #expect(workspace.conversation?.draft == "once")
        workspace.select(nil, run: nil)
        gate.finish()
        await sending.value
        workspace.select(session, run: "live")
        #expect(workspace.conversation?.draft.isEmpty == true)
        #expect(workspace.conversation?.sending == false)
        #expect(await remote.messages == ["once"])
    }

    @Test func cachedSnapshotOnlyAnswersForItsOwnThread() {
        let request: [String: Any] = ["method": "orchestration.getThreadDetailSnapshot", "params": ["threadId": "parent"]]
        #expect(ChatTranscriptView.readsSnapshot(request, displayed: "parent"))
        #expect(!ChatTranscriptView.readsSnapshot(request, displayed: "child"))
        #expect(!ChatTranscriptView.readsSnapshot(["method": "orchestration.getThreadDetailSnapshot"], displayed: "parent"))
    }

    @Test func addingAnExistingFolderRequiresGit() {
        let form = SessionActionModel(action: .project, sessions: container.sessions(mac))
        form.folders = CommandReply(path: "/work")
        form.name = "Project"
        form.detection = CommandReply(git: false)
        #expect(form.command == nil)
        form.detection = CommandReply(git: true)
        #expect(form.command?.op == .createProject)
        #expect(form.command?.args.initGit == false)
    }

    @Test func chatPreservesUnsentTextAndSendsOnce() async {
        let model = container.conversation(mac, session: session)
        model.draft = "one\ntwo"
        await model.send(run: "stopped")
        #expect(model.sendError != nil)
        #expect(model.draft == "one\ntwo")
        await model.send(run: "live")
        await model.send(run: "live")
        #expect(model.sendError == nil)
        #expect(model.draft.isEmpty)
        #expect(await remote.messages == ["one\ntwo"])
    }

    @Test func chatAssetsStayInTheBundle() throws {
        #expect(ChatAssets.asset(ChatAssets.index) != nil)
        #expect(ChatAssets.asset(try #require(URL(string: "cascade-chat://page/ChatPage.js"))) != nil)
        #expect(ChatAssets.asset(try #require(URL(string: "https://page/ChatPage.js"))) == nil)
        #expect(ChatAssets.asset(try #require(URL(string: "cascade-chat://page/sub/ChatPage.js"))) == nil)
    }

    @Test func switchingMacsBeforeReturnAcknowledgementRequiresExplicitRecovery() async throws {
        let app = AppCoordinator()
        app.focus(mac)
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        let list = SessionDirectory(macs: [mac, other], app: app, container: container)
        let first = list.hosts[0], second = list.hosts[1]
        first.workspace.select(session, run: "pty")
        let original = try #require(first.workspace.terminal)
        let watcher = Task { await original.watch() }
        defer { watcher.cancel() }
        for _ in 0..<100 where !original.connected { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(original.connected)
        original.draft = "make install"
        original.submit()
        #expect(original.sending)
        // A metadata refresh should leave the original delivery alone.
        first.workspace.select(session, run: "pty")
        #expect(original.sending)
        list.select(session, on: second)
        #expect(!terminal.open)
        second.workspace.select(session, run: "pty")
        #expect(second.workspace.terminal?.input.isEmpty == true)
        list.select(session, on: first)
        first.workspace.select(session, run: "pty")
        let restored = try #require(first.workspace.terminal)
        #expect(first.workspace.showingTerminal)
        #expect(restored.draft.isEmpty)
        #expect(restored.input.unconfirmed == "make install")
        terminal.completed = 1
        let reconnect = Task { await restored.watch() }
        defer { reconnect.cancel() }
        for _ in 0..<100 where !restored.connected { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(restored.connected)
        await watcher.value
        #expect(terminal.open)
        #expect(!restored.canWrite)
        restored.submit()
        #expect(!restored.send("\r"))
        restored.resolveLine(restore: true)
        #expect(restored.draft == "make install")
        #expect(restored.canWrite)
        #expect(terminal.writes == ["make install"])
    }

    @Test func interruptedLineCanBeDismissedWithoutReplayingReturn() async throws {
        let model = container.terminal(mac, session: session, run: "pty")
        let watcher = Task { await model.watch() }
        defer { watcher.cancel() }
        for _ in 0..<100 where !model.connected { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(model.connected)
        model.draft = "echo once"
        model.submit()
        watcher.cancel()
        await watcher.value
        #expect(model.input.unconfirmed == "echo once")
        model.resolveLine(restore: false)
        #expect(model.input.isEmpty)
        #expect(terminal.writes == ["echo once"])
    }

    @Test func terminalCancelsWithoutResubmittingDraft() async {
        let model = container.terminal(mac, session: session, run: "pty1")
        let watcher = Task { await model.watch() }
        for _ in 0..<100 where !model.connected { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(model.connected)
        model.draft = "one\ntwo"
        model.submit()
        #expect(terminal.writes.isEmpty)
        model.draft = "hello"
        model.submit()
        #expect(terminal.writes == ["hello"])
        #expect(model.draft == "hello")
        model.submit()
        #expect(terminal.writes.count == 1)
        terminal.completed = 1
        for _ in 0..<100 where model.sending { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(model.draft.isEmpty)
        #expect(model.input.unconfirmed == nil)
        terminal.ready = false
        model.draft = "keep"
        model.submit()
        #expect(model.draft == "keep")
        watcher.cancel()
        await watcher.value
        #expect(!terminal.open)
        #expect(!model.connected)
        #expect(terminal.writes.count == 1)
    }
}
