import Foundation
import Testing
import WebKit
@testable import Cascade

private let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "new")
private let session = Session(id: "s", projectId: "p", name: "Fix login", title: "", branch: "fix",
                              worktree: "/work/fix", cli: "test-agent")

actor Store: MacStoring {
    var saved = [PairedMac(id: "host", name: "Studio", address: "old.local:8000", token: "old")]
    var fail = false
    func rejectChanges() { fail = true }
    var unreadable = false
    func lock(_ value: Bool) { unreadable = value }
    func load() throws -> [PairedMac] {
        if unreadable { throw RemoteError(message: "Keychain locked") }
        return saved
    }
    func save(_ macs: [PairedMac]) throws {
        if fail { throw RemoteError(message: "Keychain unavailable") }
        saved = macs
    }
}

struct Discovery: Discovering {
    var results: [NearbyMac] = []
    func browse() -> AsyncStream<[NearbyMac]> {
        AsyncStream { $0.yield(results); $0.finish() }
    }
}

actor ReachStore: ReachStoring {
    private(set) var saved = [String: MacReach]()
    func load() -> [String: MacReach] { saved }
    func save(_ reach: [String: MacReach]) { saved = reach }
    private(set) var silences = [Unsilenced]()
    func unsilenced() -> [Unsilenced] { silences }
    func save(unsilenced: [Unsilenced]) { silences = unsilenced }
}

actor Remote: RemoteServing {
    private(set) var known = [String: MacReach]()
    private(set) var moves = 0
    private(set) var reported = [ConnectionDrop]()
    private(set) var notes = [Bool]()
    private(set) var asks = 0
    private(set) var replaced: String?
    /// The Mac lets nobody in.
    private var closed = false
    var told = MacReach()
    func refuse(_ closed: Bool) { self.closed = closed }
    func tell(_ reach: MacReach) { told = reach }
    func accept(_ link: PairingLink, label: String, replaces: String?) throws -> String {
        asks += 1
        replaced = replaces
        guard !closed else { throw RemoteError(message: "The Mac didn’t let this device in.") }
        return "own"
    }
    private(set) var joined = [RemoteAnswer]()
    private(set) var left = [String]()
    private(set) var abandoned = [String]()
    func offer(to mac: PairedMac) -> RemoteOffer {
        RemoteOffer(id: "offer", host: mac.id, candidates: ["198.51.100.1:1"], expires: 0, proof: "proof")
    }
    func join(_ mac: PairedMac, offer: RemoteOffer, answer: RemoteAnswer) { joined.append(answer) }
    func redeem(_ mac: PairedMac, offer: RemoteOffer, answer: RemoteAnswer, label: String, replaces: String?) throws -> String {
        guard mac.token == "ask" else { throw RemoteError(message: "The Mac didn’t let this device in.") }
        joined.append(answer)
        replaced = replaces
        return "own"
    }
    func abandon(_ offer: RemoteOffer) { abandoned.append(offer.id) }
    func leave(_ id: String) { left.append(id) }
    func check(_ mac: PairedMac) throws { _ = try states(on: mac) }
    func know(_ reach: [String: MacReach]) { known = reach }
    func reach(_ mac: PairedMac) -> MacReach { told }
    func moved() { moves += 1 }
    /// What the next notes about notifications meet.
    var away: RemoteError?
    func goAway(_ error: RemoteError?) { away = error }
    func notify(_ mac: PairedMac, wanted: Bool) throws {
        if let away { throw away }
        notes.append(wanted)
    }
    func report(_ drops: [ConnectionDrop], to mac: PairedMac) { reported += drops }
    func dictate(on mac: PairedMac, frame: DictationFrame) async throws {
        checkedMacs.append(mac)
    }
    private(set) var dictatedLines: [String] = []
    func sendDictation(on mac: PairedMac, delivery: DictationSend) async throws {
        guard delivery.target.run == "live" else { throw RemoteError(message: "The foreground process changed.") }
        dictatedLines.append(delivery.line)
    }
    private(set) var sharedDraft = ""
    func setDraft(_ text: String) { sharedDraft = text }
    func input(on mac: PairedMac, request: InputRequest) async throws -> String {
        checkedMacs.append(mac)
        if request.recording != nil { return request.consume ? "final" : "partial" }
        if let replacement = request.replacement, request.previous == sharedDraft { sharedDraft = replacement }
        return sharedDraft
    }
    nonisolated let events = AsyncThrowingStream<RemoteChanges, Error>.makeStream()
    @MainActor private(set) var feeds = 0
    /// What the next connections meet, one each.
    @MainActor var downs = [RemoteError]()
    @MainActor func changes(on mac: PairedMac) throws -> RemoteFeed<RemoteChanges> {
        feeds += 1
        if !downs.isEmpty { throw downs.removeFirst() }
        return RemoteFeed(values: events.stream)
    }
    var sidebar: [SidebarGroup]?
    var tasks = [session]
    var sessionStates = [String: SessionState]()
    func setState(_ state: SessionState) { sessionStates[session.id] = state }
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
        return Transcript(revision: "1", snapshot: since == "1" ? nil : "snapshot", latestTurn: latestTurn)
    }
    var commandHosts = [String]()
    func command(on mac: PairedMac, _ command: SessionCommand) -> CommandReply {
        commandHosts.append(mac.id)
        return CommandReply()
    }
    func browserFrame(on mac: PairedMac, _ request: RemoteBrowserRequest) -> RemoteBrowserFrame {
        .init(cursor: mac.id, tab: "tab", tabs: [])
    }
    func compose(on mac: PairedMac, request: ComposerRequest) -> ComposerReply {
        switch request.action {
        case .commands: .init(items: [.init(title: "/help", detail: "Help", insert: "/help ", kind: .command)])
        case .files: .init(items: [.init(title: "My File.swift", detail: "", insert: "@\"My File.swift\" ", kind: .file)])
        case .edit where request.tool == .clear:
            request.text.isEmpty ? .init(draft: "", caret: 0) : .init()
        case .edit: .init(draft: "Mac edit of " + request.text)
        }
    }

    var previous: [String: String]?
    var cursors = [String?]()
    var transcriptVersion = "v1"
    var latestTurn: ChatSummary.Turn?
    func setTranscriptVersion(_ version: String, turn: ChatSummary.Turn? = nil) {
        transcriptVersion = version
        latestTurn = turn
    }

    func pair(address: String, code: String, label: String, held: [String: String]) -> PairedMac {
        previous = held
        return mac
    }

    var failNext = false
    private var failure = "Connection lost"
    func disconnect(_ message: String = "Connection lost") { failNext = true; failure = message }
    func sessions(on mac: PairedMac) throws -> SessionSnapshot {
        listReads += 1
        if failNext {
            failNext = false
            throw RemoteError(message: failure, unreachable: failure == "Connection lost")
        }
        return SessionSnapshot(projects: [.init(id: "p", name: "Cascade")], tasks: tasks, states: sessionStates, sidebar: sidebar)
    }

    func transcript(on mac: PairedMac, task: String, since: String?) throws -> Transcript {
        cursors.append(since)
        return Transcript(revision: transcriptVersion, snapshot: since == transcriptVersion ? nil : "snapshot",
                          latestTurn: latestTurn)
    }

    var messages: [String] = []
    var composerRequests = 0
    func sendChat(on mac: PairedMac, target: InputTarget, text: String) async throws {
        composerRequests += 1
        guard target.mode == .chat, target.task == session.id, target.run == "live", sharedDraft == text else {
            throw RemoteError(message: "Session or draft changed")
        }
        messages.append(text)
        if let gate { for await _ in gate {} }
        if sharedDraft == text { sharedDraft = "" }
    }
    private var gate: AsyncStream<Void>?
    func pauseSends() -> AsyncStream<Void>.Continuation {
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        gate = stream
        return continuation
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
        AppContainer(remote: remote, store: store, discovery: Discovery(), reach: ReachStore(), makeTerminal: { terminal })
    }

    @Test func dictationUsesTheSelectedMacWithoutWritingToTheSession() async throws {
        let model = container.conversation(mac, session: session)
        let id = UUID()
        let target = InputTarget(task: session.id, run: "live", mode: .chat)
        let ack = try await model.dictate(.init(id: id, sequence: 1, action: .audio, target: target, packets: [Data([1, 0])]))
        #expect(ack.isEmpty)
        let partial = try await model.input(.init(target: target, recording: id))
        let final = try await model.dictate(.init(id: id, sequence: 2, action: .finish, target: target))
        #expect(partial == "partial" && final == "final")
        #expect(await remote.checkedMacs == [mac, mac, mac, mac])
        #expect(terminal.writes.isEmpty && model.draft.isEmpty)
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

    @Test func deviceOrderPersistsWithoutSwitchingSessionsOrLosingDrafts() async throws {
        let other = PairedMac(id: "other", name: mac.name, address: "mini.local:8000", token: "other")
        try await store.save([mac, other])
        let devices = container.connections()
        await devices.load()
        let app = AppCoordinator()
        app.restore(devices, lastMacID: mac.id)
        let directory = SessionDirectory(macs: devices.macs, app: app, container: container)
        let current = try #require(directory.active)
        directory.select(session, on: current)
        current.workspace.conversation?.draft = "in progress"
        app.settings = true
        await devices.move(from: [0], to: 2)
        directory.sync(devices.macs)
        #expect(directory.hosts.map { $0.model.mac } == [other, mac])
        #expect(directory.active === current && app.settings)
        #expect(current.workspace.conversation?.draft == "in progress")

        let restored = container.connections()
        await restored.load()
        #expect(restored.macs == [other, mac])
        restored.address = mac.address
        restored.code = "123456"
        _ = await restored.pair(label: "iPhone")
        #expect(restored.macs == [other, mac])
        await restored.move(from: [1], to: 0)
        #expect(await store.saved == [mac, other])
    }

    @Test func failedDeviceReorderKeepsTheSavedOrder() async throws {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        try await store.save([mac, other])
        let devices = container.connections()
        await devices.load()
        await store.rejectChanges()
        await devices.move(from: [1], to: 0)
        #expect(devices.macs == [mac, other])
        #expect(devices.error != nil && !devices.saving)
    }

    @Test func launchRestoresLastMacAndLeavesSettingsOpen() async throws {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        try await store.save([other, mac])
        let model = container.connections()
        let coordinator = AppCoordinator()
        coordinator.restore(model, lastMacID: mac.id)
        #expect(coordinator.macID == nil)
        await model.load()
        coordinator.restore(model, lastMacID: mac.id)
        #expect(coordinator.macID == mac.id)
        coordinator.settings = true
        coordinator.restore(model, lastMacID: mac.id)
        #expect(coordinator.settings)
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
        let connections = ConnectionsViewModel(remote: remote, store: store, discovery: Discovery(results: [other, nearby]),
                                               roads: MacRoads(remote: remote, store: ReachStore(), defaults: nil))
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

    @Test func sidebarIndicatorsFollowAgentAndTurnState() async throws {
        let model = container.sessions(mac)
        let decoder = JSONDecoder()
        var state = try decoder.decode(SessionState.self, from: Data(#"{"live":true,"busy":true,"needsInput":false,"cli":"codex"}"#.utf8))
        #expect(SessionIndicator.status(state, fallbackCLI: "claude") == .working(.codex))
        state.cli = nil
        #expect(SessionIndicator.status(state, fallbackCLI: "claude") == .working(.claude))
        #expect(SessionIndicator.status(state, fallbackCLI: "other") == .working(nil))
        let waiting = SessionState(live: true, busy: true, needsInput: true, runId: nil, said: nil, active: nil)
        #expect(SessionIndicator.status(waiting, fallbackCLI: "claude") == .needsInput)
        for live in [true, false] {
            let quiet = SessionState(live: live, busy: false, needsInput: false, runId: nil, said: nil, active: nil)
            #expect(SessionIndicator.status(quiet, fallbackCLI: "codex") == nil)
        }
        let chat = try decoder.decode(ChatSummary.self, from: Data(#"{"id":"c","projectId":"p","title":"Work","modelSelection":{"provider":"claudeAgent"},"latestTurn":{"state":"running"},"updatedAt":"2026-10-05T10:00:00.000Z"}"#.utf8))
        #expect(SessionIndicator.status(chat.state, fallbackCLI: "") == .working(.claude))
        let updated = try #require(chat.state.active)
        #expect(chat.state.age(now: Date(timeIntervalSince1970: updated + 7_300)).hasPrefix("2"), "a chat tells its time too")

        for time in [100.0, 200.0] {
            await remote.setState(.init(live: true, busy: false, needsInput: false, runId: "live", said: "OK", active: time, done: true))
            await model.refresh()
            #expect(model.indicator(for: session) == .done)
            model.markSeen(session)
            await model.refresh()
            #expect(model.indicator(for: session) == nil)
        }
    }

    @Test func unseenRepliesSurviveRelaunchAndStayLocalToThePairedMac() async throws {
        let suite = "chat-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var app = container
        app.defaults = defaults
        func model() async -> SessionsViewModel {
            let sessions = app.sessions(mac)
            await sessions.refresh()
            return sessions
        }
        let finished = SessionState(live: true, busy: false, needsInput: false, runId: "r",
                                    said: "private reply", active: 100, done: true)
        await remote.setState(finished)
        #expect(await model().indicator(for: session) == .done)
        // The host's own user read the same message while iOS was closed.
        var readOnMac = finished
        readOnMac.done = false
        await remote.setState(readOnMac)
        let reopened = await model()
        #expect(reopened.indicator(for: session) == .done)
        #expect(ChatReadState(mac: "other", defaults: defaults).unread(session.id) == nil)
        reopened.markSeen(session)
        #expect(await model().indicator(for: session) == nil)
        await remote.setState(.init(live: true, busy: false, needsInput: false, runId: "r",
                                    said: "private reply", active: 200, done: false))
        #expect(await model().indicator(for: session) == .done)
        let bytes = try #require(defaults.data(forKey: "chat.receipts.\(mac.id)"))
        #expect(!String(decoding: bytes, as: UTF8.self).contains("private reply"))
        try await store.save([mac])
        let connections = app.connections()
        await connections.load()
        await connections.forget(mac.id)
        #expect(ChatReadState(mac: mac.id, defaults: defaults).unread(session.id) == nil)
    }

    @Test func taskReceiptsDistinguishFastCompletionsAndIgnoreOlderPreviews() throws {
        var receipts = ChatReadState(mac: mac.id, defaults: nil)
        func report(_ at: Double?, _ completion: String? = nil, done: Bool = false) {
            let state = SessionState(live: true, busy: false, needsInput: false, runId: "r",
                                     said: at == nil ? nil : "reply", active: at, done: done, completionId: completion)
            receipts.update(tasks: [session], states: [session.id: state])
        }
        receipts.update(tasks: [session], states: [:])
        report(nil)
        report(100)
        #expect(receipts.unread(session.id) == nil)
        report(101, "first")
        #expect(receipts.unread(session.id) != nil)
        receipts.markSeen(session.id)
        report(101, "first", done: true)
        #expect(receipts.unread(session.id) == nil)
        report(101, "second")
        #expect(receipts.unread(session.id) == "turn:second")
        receipts.markSeen(session.id)
        report(99)
        report(101)
        #expect(receipts.unread(session.id) == nil)
    }

    @Test func onlyTheLoadedAndRenderedReplyCanBeMarkedSeen() async throws {
        let sessions = container.sessions(mac)
        let chat = container.conversation(mac, session: session)
        func finish(at time: Double) async {
            await remote.setState(.init(live: true, busy: false, needsInput: false, runId: "r",
                                        said: "reply", active: time, done: true))
            await sessions.refresh()
        }
        await finish(at: 100)
        await remote.setTranscriptVersion("v1", turn: .init(state: "completed", turnId: "one",
                                                            completedAt: "1970-01-01T00:01:40.250Z"))
        let monitor = Task { await chat.watch(sessions) }
        defer { monitor.cancel() }
        for _ in 0..<100 where chat.revision == nil { try await Task.sleep(for: .milliseconds(5)) }
        let revision = try #require(chat.revision)
        #expect(chat.displayedReceipt(renderedRevision: nil, sessions: sessions) == nil)
        #expect(chat.displayedReceipt(renderedRevision: "old", sessions: sessions) == nil)
        chat.renderError = "failed"
        #expect(chat.displayedReceipt(renderedRevision: revision, sessions: sessions) == nil)
        chat.renderError = nil
        #expect(chat.displayedReceipt(renderedRevision: revision, sessions: sessions) != nil)
        await finish(at: 200)
        let receipt = try #require(sessions.receipts.unread(session.id))
        await chat.refresh()
        #expect(chat.displayedReceipt(renderedRevision: revision, sessions: sessions) == nil)
        await remote.setTranscriptVersion("working", turn: .init(state: "running", turnId: "two"))
        await chat.refresh()
        #expect(chat.displayedReceipt(renderedRevision: "working", sessions: sessions) == nil)
        await remote.setTranscriptVersion("v2", turn: .init(state: "completed", turnId: "two",
                                                            completedAt: "1970-01-01T00:03:20Z"))
        await chat.refresh()
        #expect(chat.displayedReceipt(renderedRevision: revision, sessions: sessions) == nil)
        #expect(chat.displayedReceipt(renderedRevision: "v2", sessions: sessions) == receipt)
        #expect(sessions.indicator(for: session) == .done)
    }

    @Test func firstTaskLoadRequiresEvidenceOfTheReportedCompletion() async throws {
        let sessions = container.sessions(mac)
        let chat = container.conversation(mac, session: session)
        await remote.setState(.init(live: true, busy: false, needsInput: false, runId: "r", said: "reply",
                                    active: 200, done: true, completionId: "hook", completionStartedAt: 150))
        await sessions.refresh()
        let receipt = try #require(sessions.receipts.unread(session.id))
        await remote.setTranscriptVersion("older", turn: .init(state: "completed", turnId: "A",
                                                               completedAt: "1970-01-01T00:01:40Z"))
        await chat.refresh()
        #expect(chat.displayedReceipt(renderedRevision: "older", sessions: sessions) == nil)
        await remote.setTranscriptVersion("unknown")
        await chat.refresh()
        #expect(chat.displayedReceipt(renderedRevision: "unknown", sessions: sessions) == nil)
        await remote.setTranscriptVersion("new", turn: .init(state: "completed", turnId: "B",
                                                             completedAt: "1970-01-01T00:03:19.980Z"))
        await chat.refresh()
        #expect(chat.displayedReceipt(renderedRevision: "new", sessions: sessions) == receipt)
    }

    @Test func standaloneReceiptCanArriveAfterThePageRendered() async throws {
        let sessions = container.sessions(mac)
        var summary = ChatSummary(id: "c", projectId: "p", title: "Chat", workingDirectory: nil,
                                  parentThreadId: nil, worktreePath: nil, updatedAt: nil,
                                  latestTurn: .init(state: "completed", turnId: "A"))
        let selected = Session(id: "chat:c", projectId: "p", name: "", title: "Chat",
                               branch: "", worktree: "", cli: "", chatID: "c")
        let chat = container.conversation(mac, session: selected)
        await remote.arrange([], tasks: [session], threads: [summary])
        await sessions.refresh()
        summary.latestTurn = .init(state: "completed", turnId: "B")
        await remote.setTranscriptVersion("1", turn: summary.latestTurn)
        await chat.refresh()
        #expect(chat.displayedReceipt(renderedRevision: "1", sessions: sessions) == nil)
        await remote.arrange([], tasks: [session], threads: [summary])
        await sessions.refresh()
        await chat.refresh()
        #expect(chat.displayedReceipt(renderedRevision: "1", sessions: sessions) == "B")
    }

    @Test func standaloneChatTracksFinishedTurnsWithoutMarkingHistoryOrRenames() throws {
        let suite = "thread-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var receipts = ChatReadState(mac: mac.id, defaults: defaults)
        func chat(_ turn: String, _ status: String, _ updated: String) -> ChatSummary {
            ChatSummary(id: "c", projectId: "p", title: "Chat", workingDirectory: nil,
                        parentThreadId: nil, worktreePath: nil, updatedAt: updated, latestTurn: .init(state: status, turnId: turn))
        }
        receipts.update(chats: [chat("one", "completed", "1")])
        receipts.update(chats: [chat("one", "completed", "2")])
        receipts.update(chats: [chat("two", "running", "3")])
        #expect(receipts.unread("chat:c") == nil)
        receipts.update(chats: [chat("two", "completed", "4")])
        var reopened = ChatReadState(mac: mac.id, defaults: defaults)
        #expect(reopened.unread("chat:c") == "two")
        reopened.markSeen("chat:c")
        #expect(ChatReadState(mac: mac.id, defaults: defaults).unread("chat:c") == nil)
        reopened.update(chats: [chat("three", "completed", "5")])
        reopened.update(chats: [])
        #expect(ChatReadState(mac: mac.id, defaults: defaults).unread("chat:c") == nil)
    }

    @Test func transcriptZoomReflowsWithinTheDeviceViewport() async throws {
        #expect(ChatTextSize.pinched(20, scale: 0.9) == 18)
        #expect(ChatTextSize.pinched(20, scale: 0.1) == 14)
        #expect(ChatTextSize.pinched(20, scale: 3) == 24)
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(ChatAssets(), forURLScheme: "cascade-chat")
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 620), configuration: config)
        web.load(URLRequest(url: ChatAssets.index))
        for _ in 0..<300 where web.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        try #require(web.url == ChatAssets.index && !web.isLoading)
        for width in [390, 700] {
            web.frame.size = CGSize(width: width, height: 390)
            web.layoutIfNeeded()
            let fits = try await web.callAsyncJavaScript("""
                \(ChatTextSize.zoomScript)
                // Changing the native frame reaches the web process asynchronously.
                for (let i = 0; i < 40 && (innerWidth !== \(width) || innerHeight !== 390); i++) {
                    await new Promise(resolve => setTimeout(resolve, 25));
                }
                const chat = document.getElementById('chat');
                const rect = chat.getBoundingClientRect();
                const fits = document.documentElement.scrollWidth <= window.innerWidth + 1 &&
                    Math.abs(rect.width - \(width)) < 2 && Math.abs(rect.height - 390) < 2 &&
                    Math.abs(chat.offsetWidth * (24 / 18) - \(width)) < 2;
                return fits ? "fit" : JSON.stringify({innerWidth, innerHeight, rect, layout: chat.offsetWidth});
                """, arguments: ["zoom": ChatTextSize.zoom(for: 24)], contentWorld: .page)
            #expect(fits as? String == "fit")
        }
    }

    @Test func removedSessionGivesWayToItsNeighborInTheProject() async {
        func row(_ id: String, project: String = "p") -> Session {
            Session(id: id, projectId: project, name: id, title: "", branch: "", worktree: "", cli: "test-agent")
        }
        let top = row("top", project: "q"), a = row("a"), b = row("b"), c = row("c")
        let model = container.sessions(mac)
        let workspace = SessionCoordinator(container: container, mac: mac)
        func list(_ rows: [Session]) async {
            await remote.arrange([.init(folder: nil, items: ["top"]), .init(folder: "p", items: rows.map(\.id))],
                                 tasks: [top] + rows, threads: [])
            await model.refresh()
            workspace.reconcile(model)
        }
        await list([a, b, c])
        workspace.select(b, run: nil)
        await list([a, c])
        #expect(workspace.selected == c)
        await list([a])
        #expect(workspace.selected == a)
        await list([])
        #expect(workspace.selected == top)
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
        coordinator.settings = true
        coordinator.paired(other)
        #expect(!coordinator.settings)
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
        #expect(list.showsDetail(of: first))
        #expect(!list.showsDetail(of: second))
        list.sidebar = true
        #expect(!list.showsDetail(of: first))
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
        app.settings = true
        #expect(!list.showsDetail(of: first))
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

    @Test func viewingTabsSurvivesTerminalChangesUntilLeavingTheTask() {
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: "old")
        workspace.showingActions = true
        workspace.showingTabs = true
        workspace.select(session, run: nil)
        #expect(workspace.showingTabs && workspace.showingActions)
        workspace.select(session, run: "new")
        #expect(workspace.showingTabs && workspace.showingActions)
        workspace.select(nil, run: nil)
        #expect(!workspace.showingTabs && !workspace.showingActions)
    }

    @Test func handoffMenuTargetsTheOtherAgentAndReplacesTheConversation() async throws {
        func task(_ cli: String) -> Session {
            Session(id: session.id, projectId: "p", name: "Work", title: "", branch: "fix",
                    worktree: session.worktree, cli: cli)
        }
        let codex = task("codex"), claude = task("claude")
        #expect(codex.handoffTargets == [.claude])
        #expect(claude.handoffTargets == [.codex])
        #expect(task("").handoffTargets.isEmpty)
        #expect(task("unknown").handoffTargets.isEmpty)
        var standalone = codex
        standalone.chatID = "chat"
        #expect(standalone.handoffTargets.isEmpty)
        let model = container.sessions(mac)
        await remote.arrange([], tasks: [codex], threads: [])
        await model.refresh()
        let form = SessionActionModel(action: .handoff(codex, .claude), sessions: model)
        #expect(form.action.title == "Continue in Claude")
        let command = try #require(form.command)
        #expect(command.op == .handoff && command.task == codex.id)
        #expect(command.args.from == "codex" && command.args.cli == "claude")
        #expect(SessionActionModel(action: .handoff(codex, .codex), sessions: model).command == nil)
        for busy in [true, false] {
            await remote.setState(.init(live: true, busy: busy, needsInput: !busy, runId: "old", said: nil, active: nil))
            await model.refresh()
            #expect(form.command == nil)
        }
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(codex, run: "old")
        let original = try #require(workspace.conversation)
        original.draft = "draft"
        workspace.showingActions = true
        workspace.action = form.action
        await remote.arrange([], tasks: [claude], threads: [])
        await remote.setState(.init(live: true, busy: false, needsInput: false, runId: "new", said: nil, active: nil))
        await model.refresh()
        #expect(form.command == nil)
        workspace.reconcile(model)
        #expect(workspace.conversation !== original)
        #expect(workspace.conversation?.draft == "draft")
        #expect(workspace.terminal?.run == "new")
        #expect(workspace.showingActions)
        let back = SessionActionModel(action: .handoff(claude, .codex), sessions: model)
        #expect(back.action.title == "Continue in Codex")
        #expect(back.command?.args.cli == "codex")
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

    @Test func clearOmitsAnOversizedDraftFromTheMacRequest() async throws {
        let suggestions = ComposerSuggestions(mac: mac, task: session.id, remote: remote)
        let target = InputTarget(task: session.id, run: "live", mode: .chat)
        let large = String(repeating: "a", count: 200 * 1024)
        let edit = try await suggestions.edit(.clear, draft: large, target: target)
        #expect(edit.draft == "" && edit.caret == 0)
    }

    @Test func commandAndFileSuggestionsFollowTheCaret() async throws {
        let suggestions = ComposerSuggestions(mac: mac, task: session.id, remote: remote)
        func word(_ text: String) -> ComposerSuggestions.Word? { .init(text, at: text.endIndex) }
        #expect(word("path /tmp") == nil)
        #expect(word("user@host") == nil)
        #expect(word("/tmp/file") == nil)
        let target = InputTarget(task: session.id, run: "live", mode: .chat)
        let edit = try await suggestions.edit(.mention, draft: "hello", target: target)
        #expect(edit.draft == "Mac edit of hello")
        await suggestions.update(word("/he"), target: target)
        #expect(suggestions.items.first?.insert == "/help ")
        let draft = "Check @MyFile before committing"
        let caret = draft.index(draft.startIndex, offsetBy: 9)
        let match = try #require(ComposerSuggestions.Word(draft, at: caret))
        #expect(match.query == "My")
        #expect(draft[match.range] == "@MyFile")
        await suggestions.update(match, target: target)
        #expect(suggestions.items.first?.insert == "@\"My File.swift\" ")
        await suggestions.update(nil, target: target)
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
        await remote.setDraft("once")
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
        #expect(await remote.sharedDraft.isEmpty)
    }

    @Test func aConflictingMacDraftStopsSend() async {
        let chat = container.conversation(mac, session: session)
        chat.draft = "submitted"
        await remote.setDraft("new Mac draft")
        await chat.send(run: "live")
        #expect(await remote.sharedDraft == "new Mac draft")
        #expect(chat.draft == "submitted" && chat.sendError != nil)
        #expect(await remote.messages.isEmpty)
    }

    @Test func rejectedSyncedDraftNeedsAChoiceOnTheNextRead() async throws {
        let chat = container.conversation(mac, session: session)
        let target = InputTarget(task: session.id, run: "live", mode: .chat)
        let sync = chat.delivery.sync
        sync.select(target.run)
        chat.draft = "phone"
        try await sync.flushChat(chat.draft, target: target, using: chat.input)
        #expect(sync.lastSynced == chat.draft)
        // Hold a read of the old matching draft until after the rejection.
        let gate = AsyncStream<Void>.makeStream()
        var reading = false
        let stale = Task {
            try await sync.exchange(.init(target: target)) { _ in
                reading = true
                for await _ in gate.stream {}
                return "phone"
            }
        }
        while !reading { await Task.yield() }
        await remote.setDraft("Mac")
        await chat.send(run: target.run)
        gate.continuation.finish()
        await #expect(throws: CancellationError.self) { try await stale.value }
        #expect(chat.sendError != nil && chat.draft == "phone")
        #expect(await remote.composerRequests == 1)
        #expect(await remote.messages.isEmpty)

        let local = chat.draft
        let other = try await sync.exchange(.init(target: target), using: chat.input)
        #expect(other == "Mac")
        #expect(!sync.merge(sent: local, current: chat.draft, remote: other))
        #expect(sync.lastSynced == "phone")
        // Choosing the phone draft permits a compare-and-swap against the Mac version we saw.
        sync.resolveConflict(with: other)
        try await sync.flushChat(local, target: target, using: chat.input)
        #expect(await remote.sharedDraft == "phone")
        #expect(sync.merge(sent: local, current: local, remote: "next Mac edit"))
    }

    @Test func sendFlushesTheLastEditAndPreservesTheNextMacDraft() async {
        let chat = container.conversation(mac, session: session)
        chat.delivery.sync.select("live")
        chat.delivery.sync.lastSynced = "par"
        await remote.setDraft("par")
        chat.draft = "paragraph"
        let gate = await remote.pauseSends()
        let send = Task { await chat.send(run: "live") }
        for _ in 0..<1000 {
            if await remote.composerRequests > 0 { break }
            await Task.yield()
        }
        #expect(await remote.sharedDraft == "paragraph")
        await remote.setDraft("new Mac draft")
        gate.finish()
        await send.value
        #expect(await remote.messages == ["paragraph"])
        #expect(await remote.sharedDraft == "new Mac draft")
        #expect(chat.draft.isEmpty)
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

    @Test func pendingChatSendPreservesEditsAndBlocksDuplicateSubmission() async {
        let model = container.conversation(mac, session: session)
        let gate = await remote.pauseSends()
        defer { gate.finish() }
        model.draft = "first"
        let send = Task { await model.send(run: "live") }
        while !model.sending { await Task.yield() }
        model.draft = "second"
        await model.send(run: "live")
        gate.finish()
        await send.value
        #expect(model.draft == "second")
        #expect(await remote.messages == ["first"])
    }

    @Test func chatPreservesUnsentTextAndSendsOnce() async {
        let model = container.conversation(mac, session: session)
        model.draft = "one\ntwo"
        await model.send(run: "stopped")
        #expect(model.sendError != nil)
        #expect(await remote.messages.isEmpty)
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

    @Test func interruptedLineKeepsTheNewDraftEditableUntilRestore() async throws {
        let model = container.terminal(mac, session: session, run: "pty")
        let watcher = Task { await model.watch() }
        for _ in 0..<100 where !model.connected { try? await Task.sleep(for: .milliseconds(5)) }
        try #require(model.connected)
        model.draft = "make install"
        model.submit()
        model.draft = "make test"
        watcher.cancel()
        await watcher.value
        #expect(model.canEdit && !model.canWrite)
        model.resolveLine(restore: true)
        #expect(model.draft == "make test" && model.input.unconfirmed == "make install")
        model.draft = ""
        model.resolveLine(restore: true)
        #expect(model.draft == "make install" && model.input.unconfirmed == nil)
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

    @Test func privateTerminalSubmitDoesNotUploadTheLineForCleanup() async throws {
        let model = container.terminal(mac, session: session, run: "live")
        let watcher = Task { await model.watch() }
        defer { watcher.cancel() }
        for _ in 0..<100 where !model.connected { try await Task.sleep(for: .milliseconds(5)) }
        try #require(model.connected)
        model.draft = "private line"
        model.submit()
        terminal.completed = 1
        for _ in 0..<100 where model.sending { try await Task.sleep(for: .milliseconds(5)) }
        #expect(terminal.writes == ["private line"] && model.draft.isEmpty)
        #expect(await remote.checkedMacs.isEmpty)
    }

    @Test func terminalDictationNeverFallsBackToRawKeys() async throws {
        for run in ["changed", "live"] {
            let model = container.terminal(mac, session: session, run: run)
            let watcher = Task { await model.watch() }
            for _ in 0..<100 where !model.connected { try await Task.sleep(for: .milliseconds(5)) }
            try #require(model.connected)
            model.draft = "review the changes"
            model.submitDictation(UUID())
            for _ in 0..<100 where model.sending { try await Task.sleep(for: .milliseconds(5)) }
            if run == "changed" {
                #expect(model.draft == "review the changes" && model.writeError != nil)
            } else {
                #expect(model.draft.isEmpty && model.writeError == nil)
            }
            #expect(terminal.writes.isEmpty)
            watcher.cancel()
            await watcher.value
        }
        #expect(await remote.dictatedLines == ["review the changes"])
    }

    @Test func terminalCancelsWithoutResubmittingDraft() async {
        let model = container.terminal(mac, session: session, run: "pty1")
        let watcher = Task { await model.watch() }
        for _ in 0..<100 where !model.connected { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(model.connected)
        model.draft = "one\ntwo"
        model.submit()
        #expect(terminal.writes.isEmpty)
        model.draft = ""
        model.input.sync.startSharing(.init(task: session.id, run: "pty1", mode: .terminal), draft: "")
        model.draft = "hello"
        await remote.setDraft("hello")
        model.submit()
        #expect(terminal.writes == ["hello"])
        #expect(model.draft == "hello")
        model.submit()
        #expect(terminal.writes.count == 1)
        terminal.completed = 1
        for _ in 0..<100 where model.sending { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(model.draft.isEmpty)
        for _ in 0..<100 where await !remote.sharedDraft.isEmpty { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(await remote.sharedDraft.isEmpty)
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

@Test func browserUsesTheReceiverPaneAndBoundsLargeViewports() throws {
    #expect(RemoteBrowserRequest.viewport(CGSize(width: 390, height: 698)) == CGSize(width: 390, height: 698))
    #expect(RemoteBrowserRequest.viewport(CGSize(width: 3000, height: 1500)) == CGSize(width: 2048, height: 1024))
    #expect(RemoteBrowserRequest.viewport(.zero) == .zero)
    let request = RemoteBrowserRequest(task: "one", tab: "page", width: 390, height: 698,
                                       cursor: "view", input: .init(x: 0.3, y: 0.7))
    let body = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
    #expect(body["task"] as? String == "one")
    #expect(body["viewer"] == nil && body["url"] == nil)
    #expect(body["input"] != nil)
}
