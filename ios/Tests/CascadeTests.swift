import Foundation
import Testing
import UIKit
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
    private(set) var dictationFrames: [DictationFrame] = []
    func dictate(on mac: PairedMac, frame: DictationFrame) async throws {
        checkedMacs.append(mac)
        dictationFrames.append(frame)
        if lostPieces > 0 { lostPieces -= 1; throw RemoteError(message: "The network is gone.", unreachable: true) }
    }
    /// How many pieces of a recording are taken with their answer lost.
    private(set) var lostPieces = 0
    func losePieces(_ count: Int) { lostPieces = count }
    /// A Mac that holds a read of its draft until there is another, and knows a message by its name.
    private(set) var newer = false
    func update() { newer = true }
    /// Edits that are under way until it ends.
    private var slow: (stream: AsyncStream<Void>, end: AsyncStream<Void>.Continuation)?
    func slowEdits() -> AsyncStream<Void>.Continuation {
        let gate = AsyncStream<Void>.makeStream()
        slow = (gate.stream, gate.continuation)
        return gate.continuation
    }
    private var typed = Set<UUID>()
    private(set) var lostSends = 0
    func loseSends(_ count: Int) { lostSends = count }
    private(set) var sharedDraft = ""
    /// Every edit that was made.
    private(set) var edits = [String]()
    func setDraft(_ text: String) { sharedDraft = text; change += 1 }
    private var change = 0.0
    var numbered: SharedDraft { SharedDraft(text: sharedDraft, n: change) }
    /// A Mac that tells its draft with the conversation, and takes an edit whatever it has.
    private(set) var numbers = false
    func number() { newer = true; numbers = true }
    /// How many edits are made with their answer lost on the way back.
    private(set) var lostAnswers = 0
    func loseAnswers(_ count: Int) { lostAnswers = count }
    func input(on mac: PairedMac, request: InputRequest) async throws -> String {
        checkedMacs.append(mac)
        if request.recording != nil { return request.consume ? "final" : "partial" }
        if request.replacement != nil, let slow { for await _ in slow.stream {} }
        if newer, let seen = request.seen, let wait = request.wait {
            let until = ContinuousClock.now + .seconds(wait)
            while sharedDraft == seen, .now < until { try await Task.sleep(for: .milliseconds(5)) }
        }
        if let replacement = request.replacement, request.previous == sharedDraft || numbers && request.numbered == true { setDraft(replacement); edits.append(replacement) }
        if request.replacement != nil, lostAnswers > 0 { lostAnswers -= 1; throw RemoteError(message: "The answer was lost.") }
        if numbers, request.numbered == true { return String(decoding: try JSONEncoder().encode(numbered), as: UTF8.self) }
        return sharedDraft
    }
    nonisolated let events = AsyncThrowingStream<RemoteChanges, Error>.makeStream()
    @MainActor private(set) var feeds = 0
    /// What the next connections meet, one each.
    @MainActor var downs = [RemoteError]()
    @MainActor func changes(on mac: PairedMac) throws -> RemoteFeed<RemoteChanges> {
        feeds += 1
        if !downs.isEmpty { throw downs.removeFirst() }
        if hangs > 0 {
            hangs -= 1
            let silent = AsyncThrowingStream<RemoteChanges, Error>.makeStream()
            return RemoteFeed(values: silent.stream, onClose: { silent.continuation.finish() })
        }
        return RemoteFeed(values: events.stream)
    }
    /// The next connections that are neither made nor refused, as to an address of another network.
    @MainActor var hangs = 0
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
    func chat(on mac: PairedMac, thread: String, since: String?, part: ChatPart) -> Transcript {
        threadReads.append(thread)
        if !turns.isEmpty { return page(since: since, part) }
        if let requests { return Transcript(revision: transcriptVersion, snapshot: "snapshot", requests: requests) }
        return Transcript(revision: "1", snapshot: since == "1" ? nil : "snapshot", latestTurn: latestTurn)
    }
    var commandHosts = [String]()
    func command(on mac: PairedMac, _ command: SessionCommand) -> CommandReply {
        commandHosts.append(mac.id)
        if command.op == .switchModel { switched.append(command.args) }
        if command.op == .interrupt { interrupted.append("\(command.task ?? "") \(command.args.runId ?? "")") }
        return CommandReply()
    }
    /// The model the agent says it runs on, and what it was asked to switch to.
    var running = AgentStatus(model: "opus", effort: "high", tokens: 84_000, window: 200_000, percent: 42)
    var switched: [SessionCommand.Arguments] = []
    var interrupted = [String]()
    func runs(_ status: AgentStatus) { running = status }
    func usage(on mac: PairedMac) -> MacUsage { MacUsage(agents: [:], refreshing: false) }
    func agent(on mac: PairedMac, task: String, models: Bool) -> SessionAgentReadout {
        let levels = ["medium", "high"].map { AgentCatalog.Effort(id: $0, name: $0.capitalized) }
        return SessionAgentReadout(status: running, busy: false, limits: nil, models: models ? [
            .init(id: "opus", alias: "opus", name: "Opus", efforts: levels, defaultEffort: "medium"),
            .init(id: "haiku", alias: "haiku", name: "Haiku", efforts: [], defaultEffort: nil)
        ] : nil)
    }
    func browserFrame(on mac: PairedMac, _ request: RemoteBrowserRequest) -> RemoteBrowserFrame {
        .init(cursor: mac.id, tab: "tab", tabs: [])
    }
    @MainActor func line(on mac: PairedMac, task: String, show: RemoteLine.Show) throws -> RemoteLine {
        let (told, tells) = AsyncThrowingStream<RemoteLive, Error>.makeStream()
        tells.yield(.init(refused: 404))
        return RemoteLine(told: told, say: { _ in }, end: { tells.finish() })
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
    var requests: JSONValue?
    func request(_ requests: JSONValue) { self.requests = requests }
    var prompts: [AgentAsk]?, answers = [AgentAnswer](), refusesAnswer: RemoteError?
    func ask(_ asks: [AgentAsk]?, refusing: RemoteError? = nil) { prompts = asks; refusesAnswer = refusing }
    func answer(on mac: PairedMac, _ answer: AgentAnswer) throws {
        if let refusesAnswer { throw refusesAnswer }
        answers.append(answer)
    }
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

    /// The turns a conversation read in parts has, the oldest first; none, and it is an older Mac's.
    var turns = [String](), parts = [ChatPart]()
    func have(turns: [String]) {
        if !self.turns.isEmpty { transcriptVersion += "+" }
        self.turns = turns
    }
    /// No conversation can be read.
    private var lost = false
    func lose(_ lost: Bool) { self.lost = lost }
    func transcript(on mac: PairedMac, task: String, since: String?, wait: Int?, part: ChatPart) throws -> Transcript {
        cursors.append(since)
        if lost { throw RemoteError(message: "Connection lost", unreachable: true) }
        if !turns.isEmpty { return page(since: since, part) }
        parts.append(part)
        return Transcript(revision: transcriptVersion, snapshot: since == transcriptVersion ? nil : "snapshot",
                          latestTurn: latestTurn, asks: since == transcriptVersion ? nil : prompts)
    }

    func step(on mac: PairedMac, task: String, step: String) -> String { "{}" }

    private func page(since: String?, _ part: ChatPart) -> Transcript {
        parts.append(part)
        let first = max(0, (turns.firstIndex { $0 == part.from } ?? turns.count) - part.last)
        return Transcript(revision: transcriptVersion, snapshot: since == transcriptVersion ? nil : turns[first...].joined(separator: " "),
                          latestTurn: latestTurn, from: turns[first], earlier: first > 0)
    }

    var messages: [String] = []
    var composerRequests = 0
    var pieces: [FilePiece] = [], sentFiles: [[UUID]] = []
    var refusesFiles: RemoteError?
    func refuseFiles(_ error: RemoteError?) { refusesFiles = error }
    func sendFile(on mac: PairedMac, _ piece: FilePiece) throws {
        if let refusesFiles { throw refusesFiles }
        pieces.append(piece)
    }
    func sendChat(on mac: PairedMac, target: InputTarget, text: String, files: [UUID], id: UUID, was: [String]) async throws {
        if newer {
            if typed.insert(id).inserted {
                messages.append(text)
                if (was + [text]).contains(sharedDraft) { sharedDraft = "" }
            }
            if lostSends > 0 { lostSends -= 1; throw RemoteError(message: "The network is gone.", unreachable: true) }
            return
        }
        sentFiles.append(files)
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

@MainActor struct CascadeTests {
    private let store = Store()
    private let remote = Remote()
    private var container: AppContainer {
        AppContainer(remote: remote, store: store, discovery: Discovery(), reach: ReachStore())
    }

    @Test func aMacIsDrawnAsItIs() {
        let symbols = ["Mac Studio (2025)": "macstudio", "Mac mini (2024)": "macmini", "MacBook Pro (14-inch, M4, 2024)": "macbook", "MacBook Air (13-inch, M4, 2025)": "macbook",
                       "iMac (24-inch, 2024)": "desktopcomputer", "Mac Pro (2023)": "macpro.gen3"]
        for (model, symbol) in symbols {
            #expect(MacReach.symbol(model) == symbol)
            #expect(UIImage(systemName: symbol) != nil, "\(symbol)")
        }
        #expect(MacReach.symbol(nil) == "desktopcomputer")
        // An older Mac says nothing of it but its name.
        #expect(MacReach.symbol(nil, name: "Chen’s Mac Studio") == "macstudio")
        #expect(MacReach.symbol(nil, name: "Home Mac mini") == "macmini")
        #expect(MacReach.symbol("MacBook Air (13-inch, M4, 2025)", name: "Mac mini") == "macbook")
        #expect((try? JSONDecoder().decode(MacReach.self, from: Data(#"{"addresses":["a:1"]}"#.utf8))) == MacReach(addresses: ["a:1"]))
    }

    @Test func eachRunHasItsOwnMessageBoxAndTheDraftOutlivesIt() {
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: nil)
        #expect(workspace.composer == nil)
        workspace.select(session, run: "one")
        let first = workspace.composer
        first?.draft = "unsent"
        #expect(first?.canSend == true && workspace.conversation?.draft == "unsent")
        workspace.select(session, run: "one")
        #expect(workspace.composer === first)
        workspace.select(session, run: "two")
        #expect(workspace.composer !== first && workspace.composer?.draft == "unsent")
        #expect(workspace.composer?.target.run == "two")
        let shell = Session(id: "shell", projectId: "p", name: "Shell", title: "", branch: "", worktree: "", cli: "")
        workspace.select(shell, run: "three")
        #expect(workspace.composer == nil, "a shell has no agent to write to")
        workspace.select(nil, run: nil)
        #expect(workspace.composer == nil)
    }

    @Test func stopAsksTheMacOnceToEndThisRunsTurn() async throws {
        let composer = container.composer(container.conversation(mac, session: session), run: "live")
        composer.stop()
        composer.stop()
        #expect(composer.stopping)
        for _ in 0..<200 where composer.stopping { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!composer.stopping && composer.voice.failure == nil)
        #expect(await remote.interrupted == ["s live"])
    }

    @Test func dictationUsesTheSelectedMacWithoutWritingToTheSession() async throws {
        let model = container.conversation(mac, session: session)
        let id = UUID()
        let composer = container.composer(model, run: "live")
        let ack = try await composer.exchange(.init(id: id, sequence: 1, action: .audio, packets: [Data([1, 0])]))
        #expect(ack.isEmpty)
        let partial = try await remote.draft(on: mac)(.init(target: composer.target, recording: id))
        let final = try await composer.exchange(.init(id: id, sequence: 2, action: .finish))
        #expect(partial == "partial" && final == "final")
        #expect(await remote.checkedMacs == [mac, mac, mac, mac])
        #expect(model.draft.isEmpty)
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

    /// A task pinned on the Mac stands in no folder, yet it and its project's others are neighbours.
    @Test func aRemovedTaskGivesWayToItsProjectsPinnedOne() async throws {
        func task(_ id: String, _ project: String) -> Session {
            Session(id: id, projectId: project, name: id, title: "", branch: id, worktree: "/\(id)", cli: "claude")
        }
        let other = task("x", "q"), pinned = task("a", "p"), last = task("b", "p")
        let all = [SidebarGroup(folder: nil, items: ["x"]), .init(folder: nil, items: ["a"]), .init(folder: "p", items: ["b"])]
        for (shown, next) in [(last, pinned), (pinned, last)] {
            await remote.arrange(all, tasks: [other, pinned, last], threads: [])
            let model = container.sessions(mac), workspace = SessionCoordinator(container: container, mac: mac)
            await model.refresh()
            workspace.select(shown, run: nil)
            workspace.reconcile(model)
            #expect(workspace.selected?.id == shown.id)
            await remote.arrange(all.filter { $0.items != [shown.id] }, tasks: [other, next], threads: [])
            await model.refresh()
            workspace.reconcile(model)
            #expect(workspace.selected?.id == next.id)
        }
    }

    /// The app opens on the one task that was shown last, whichever Mac's it is, and on the first once that one is gone.
    @Test func aRelaunchOpensOnTheTaskShownLast() async throws {
        let suite = "chat-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var app = container
        app.defaults = defaults
        let second = Session(id: "s2", projectId: "p", name: "Second", title: "", branch: "two", worktree: "/two", cli: "claude")
        await remote.arrange([.init(folder: "p", items: ["s", "s2"])], tasks: [session, second], threads: [])
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        func launch(on mac: PairedMac) async -> SessionCoordinator {
            let model = app.sessions(mac), workspace = SessionCoordinator(container: app, mac: mac)
            await model.refresh()
            workspace.reconcile(model)
            return workspace
        }
        let first = await launch(on: mac)
        #expect(first.selected?.id == "s")
        first.select(second, run: nil)
        first.select(nil, run: nil)
        #expect(await launch(on: mac).selected?.id == "s2")
        // Shown on another Mac: that one is the last now, and this Mac's is not kept beside it.
        await launch(on: other).select(second, run: nil)
        #expect(await launch(on: other).selected?.id == "s2")
        #expect(await launch(on: mac).selected?.id == "s")
        await launch(on: mac).select(second, run: nil)
        await remote.arrange([.init(folder: "p", items: ["s"])], tasks: [session], threads: [])
        #expect(await launch(on: mac).selected?.id == "s")
        // Missing from the list kept on the phone, it is opened once the Mac names it.
        await launch(on: mac).select(second, run: nil)
        let model = app.sessions(mac), workspace = SessionCoordinator(container: app, mac: mac)
        await model.refresh()
        workspace.select(session, run: nil, kept: false)
        await remote.arrange([.init(folder: "p", items: ["s", "s2"])], tasks: [session, second], threads: [])
        await model.refresh()
        workspace.reconcile(model)
        #expect(workspace.selected?.id == "s2")
        workspace.select(session, run: nil)
        workspace.reconcile(model)
        #expect(workspace.selected?.id == "s", "chosen by hand")
        SessionCoordinator.forget(other.id, defaults: defaults)
        #expect(defaults.stringArray(forKey: "session.last") == [mac.id, "s"])
        SessionCoordinator.forget(mac.id, defaults: defaults)
        #expect(defaults.stringArray(forKey: "session.last") == nil)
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
        #expect(chat.refreshDelay(eventsLive: true) == .seconds(60))
        #expect(chat.refreshDelay(eventsLive: false) == .seconds(2))
        let agent = container.conversation(mac, session: session)
        #expect(agent.refreshDelay(eventsLive: true) == .zero, "the read itself waits")
    }

    @Test func nativeStreamReportsConnectionFailureAndCloses() async throws {
        let local = PairedMac(id: mac.id, name: "Test", address: "127.0.0.1:0", token: "unused")
        let feed = try RemoteService().changes(on: local)
        defer { feed.close() }
        do {
            for try await _ in feed.values { Issue.record("Unexpected change") }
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

    @Test func aPinchChangesTheTextsSizeWithinItsRange() {
        #expect(ChatTextSize.pinched(20, scale: 0.9) == 18)
        #expect(ChatTextSize.pinched(20, scale: 0.1) == 14)
        #expect(ChatTextSize.pinched(20, scale: 3) == 24)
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
        list.select(session, on: second)
        #expect(first.workspace.conversation == nil)
        #expect(first.workspace.composer == nil)
        #expect(second.workspace.conversation?.mac == other)
        #expect(second.workspace.conversation?.draft == "")
        list.arrived(session.id)
        #expect(list.monitored.map { $0.model.mac } == [other])
        second.workspace.conversation?.draft = "second draft"
        list.select(session, on: first)
        first.workspace.select(session, run: "live")
        #expect(first.workspace.conversation?.draft == "first draft")
        #expect(second.workspace.conversation == nil)
        app.settings = true
        #expect(!list.showsDetail(of: first))
        #expect(list.monitored.isEmpty)
    }

    @Test func splitSidebarKeepsTheChatVisibleAndTheMacsConnected() {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        let app = AppCoordinator()
        app.focus(mac)
        let list = SessionDirectory(macs: [mac, other], app: app, container: container)
        let first = list.hosts[0], second = list.hosts[1]
        list.sidebar = true
        list.select(session, on: first)
        #expect(list.arriving == session.id)
        list.split = true
        list.arrived(session.id)
        #expect(list.sidebar && list.arriving == nil && list.showsDetail(of: first))

        list.select(session, on: second)
        list.dismissOverlay()
        #expect(list.sidebar && list.arriving == nil && list.showsDetail(of: second))
        #expect(list.monitored.count == 2)
        list.sidebar = false
        #expect(list.monitored.map { $0.model.mac } == [other])
        #expect(list.showsDetail(of: second))
        list.sidebar = true
        list.split = false
        #expect(!list.sidebar && list.showsDetail(of: second))
    }

    /// The sidebar goes once the chat picked is there, or after a moment; one picked before it is not waited for.
    @Test func theSidebarStaysUntilThePickedChatIsThere() async throws {
        let other = PairedMac(id: "other", name: "Mini", address: "mini.local:8000", token: "other")
        let app = AppCoordinator()
        app.focus(mac)
        let list = SessionDirectory(macs: [mac, other], app: app, container: container), host = list.hosts[0]
        func task(_ id: String, cli: String = "claude") -> Session { Session(id: id, projectId: "p", name: id, title: "", branch: id, worktree: "/work/\(id)", cli: cli) }
        func pick(_ task: Session, on host: SessionHost) { list.sidebar = true; list.search = "a"; list.select(task, on: host) }
        let gone = { !list.sidebar && list.arriving == nil && list.search == "" }

        pick(task("a"), on: host)
        #expect(list.sidebar && list.search == "a" && host.workspace.selected?.id == "a", "it loads behind the list")
        list.select(task("b"), on: host)
        list.arrived("a")
        #expect(list.sidebar && list.arriving == "b")
        list.arrived("b")
        #expect(gone())

        // The same again, and one with no chat: there is nothing to wait for.
        pick(task("b"), on: host)
        #expect(gone())
        pick(task("shell", cli: ""), on: host)
        #expect(gone())

        // A Mac that does not answer, here another one.
        pick(task("c"), on: list.hosts[1])
        #expect(list.sidebar && app.macID == other.id)
        for _ in 0..<200 where list.sidebar { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gone())

        // Put away by hand meanwhile, and opened again: it stays open.
        pick(task("d"), on: list.hosts[1])
        list.sidebar = false
        #expect(gone())
        list.sidebar = true
        try await Task.sleep(for: SessionDirectory.waits * 2)
        #expect(list.sidebar)
    }

    /// Where the list is a screen of its own a tap is answered at once, one on the task already shown too.
    @Test func aStackedListPushesThePickedChatAtOnce() {
        let app = AppCoordinator()
        app.focus(mac)
        let list = SessionDirectory(macs: [mac], app: app, container: container), host = list.hosts[0]
        list.stacked = true
        for _ in 0..<2 {
            list.sidebar = true
            list.search = "a"
            list.select(session, on: host)
            #expect(!list.sidebar && list.arriving == nil && list.search == "")
            #expect(host.workspace.selected == session)
        }
    }

    /// Its rows are the only way back to the open chat there.
    @Test func aStackedListKeepsTheMacInUseWhenItNoLongerAnswers() async throws {
        let app = AppCoordinator()
        app.focus(mac)
        let list = SessionDirectory(macs: [mac], app: app, container: container), host = list.hosts[0]
        await host.model.refresh()
        try #require(host.model.snapshot != nil)
        await remote.disconnect()
        await host.model.refresh()
        try #require(host.model.error != nil)
        #expect(list.connected.isEmpty)
        list.stacked = true
        #expect(list.connected.map { $0.model.mac } == [mac])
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
        #expect(list.connected.map { $0.model.mac } == [other], "the sidebar lists the connected ones alone")
        list.stacked = true
        #expect(list.connected.map { $0.model.mac } == [other], "nothing is known of the first one")
        list.form = .init(host: second, action: .fork(session))
        let form = try #require(list.form)
        _ = try await form.host.model.perform(.init(op: .fork, task: session.id))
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
        let shell = Session(id: "shell", projectId: "p", name: "Shell", title: "", branch: "", worktree: "", cli: "")
        workspace.select(shell, run: "two")
        #expect(workspace.conversation?.draft.isEmpty == true)
        workspace.select(session, run: "new")
        #expect(workspace.run == "new")
        #expect(workspace.conversation?.draft == "First message")
        #expect(await remote.messages.isEmpty)
    }

    @Test func dialogOffersToolsForTheCurrentDraft() {
        #expect(ComposerTool.available(draft: "") == [.commands, .mention])
        #expect(ComposerTool.available(draft: "review") == [.mention, .clear])
    }

    @Test func dismissingActionsOnlyTargetsTheOriginalComposer() async {
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: "original")
        workspace.pendingTool = .commands
        workspace.finishActions()
        #expect(workspace.conversation?.composerTool == .commands)
        #expect(workspace.pendingTool == nil)
        workspace.showingActions = true
        workspace.pendingTool = .clear
        workspace.select(session, run: "replacement")
        workspace.finishActions()
        #expect(!workspace.showingActions)
        #expect(workspace.pendingTool == nil)
        #expect(workspace.conversation?.composerTool == .commands)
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

    @Test func viewingTabsSurvivesANewRunUntilLeavingTheTask() {
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: "old")
        workspace.show(tab: "diff")
        let browser = workspace.browser
        #expect(workspace.showingTabs && browser?.tab == "diff")
        workspace.show(tab: "files")
        #expect(workspace.browser === browser && browser?.tab == "files", "another tab is switched to, not opened over it")
        workspace.showChat()
        #expect(!workspace.showingTabs && workspace.tabs == nil)
        // A Mac that names its tabs only once one is shown: the names stay in the menu over the chat.
        let named = [RemoteBrowserFrame.Tab(id: "diff", title: "Diff")]
        workspace.show(tab: "diff", of: named)
        workspace.showChat()
        #expect(workspace.tabs == named)
        workspace.show(tab: "diff")
        workspace.select(session, run: nil)
        #expect(workspace.showingTabs)
        workspace.select(session, run: "new")
        #expect(workspace.showingTabs)
        workspace.select(nil, run: nil)
        #expect(!workspace.showingTabs)
    }

    @Test func aMacSaysWhetherATaskHasTabs() throws {
        func state(_ more: String) throws -> SessionState {
            try JSONDecoder().decode(SessionState.self, from: Data(#"{"live":true,"busy":false,"needsInput":false\#(more)}"#.utf8))
        }
        #expect(try state(#","hasTabs":true"#).hasTabs == true)
        #expect(try state(#","hasTabs":false"#).hasTabs == false)
        #expect(try state("").hasTabs == nil, "an older Mac")
        #expect(try state(#","hasTabs":true,"tabs":[{"id":"a","title":"Diff"}]"#).tabs == [.init(id: "a", title: "Diff")])
    }

    @Test func tabsWithNothingInThemAreNotListed() throws {
        func state(_ more: String) throws -> SessionState {
            try JSONDecoder().decode(SessionState.self, from: Data(#"{"live":true,"busy":false,"needsInput":false\#(more)}"#.utf8))
        }
        let workspace = SessionCoordinator(container: container, mac: mac)
        workspace.select(session, run: nil)
        let files = #"{"id":"files","title":"Files","kind":"files","empty":true}"#
        #expect(try workspace.listed(state(#","hasTabs":true,"tabs":[\#(files),{"id":"diff","title":"Diff","kind":"changes"}]"#))?.map(\.id) == ["diff"])
        let bare = try state(#","hasTabs":true,"tabs":[\#(files)]"#)
        #expect(workspace.listed(bare) == nil, "none to look at: no tabs button")
        #expect(try workspace.listed(state(#","hasTabs":false"#)) == nil)
        #expect(try workspace.listed(state(#","hasTabs":true"#)) == [], "a Mac that does not name them")
        #expect(try workspace.listed(state("")) == [], "an older Mac")
        // Emptied while it is on screen, it stays in the menu until it is left.
        workspace.show(tab: "files")
        #expect(workspace.listed(bare)?.map(\.id) == ["files"])
        workspace.showChat()
        #expect(workspace.listed(bare) == nil)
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
        #expect(workspace.run == "new")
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
        #expect(workspace.conversation?.draft == "" && workspace.conversation?.sent.map(\.text) == ["once"])
        workspace.select(nil, run: nil)
        gate.finish()
        await sending.value
        workspace.select(session, run: "live")
        #expect(workspace.conversation?.draft.isEmpty == true)
        #expect(workspace.conversation?.sending == false)
        #expect(await remote.messages == ["once"])
        #expect(await remote.sharedDraft.isEmpty)
    }

    /// An older Mac sends only what its own draft is, which is made this one first: the last to write has it.
    @Test func anotherDraftOnAnOlderMacDoesNotStopSend() async {
        let chat = container.conversation(mac, session: session)
        chat.draft = "submitted"
        await remote.setDraft("new Mac draft")
        await chat.send(run: "live")
        #expect(await remote.messages == ["submitted"])
        #expect(await remote.sharedDraft.isEmpty)
        #expect(chat.draft.isEmpty && chat.sendError == nil)
    }

    @Test func sendFlushesTheLastEditAndPreservesTheNextMacDraft() async throws {
        let chat = container.conversation(mac, session: session)
        try await chat.delivery.sync.write("par", target: InputTarget(task: session.id, run: "live", mode: .chat), using: remote.draft(on: mac))
        chat.draft = "paragraph"
        let gate = await remote.pauseSends()
        let send = Task { await chat.send(run: "live") }
        for _ in 0..<1000 {
            // An older Mac refuses it until its own draft is this one.
            if await remote.composerRequests > 1 { break }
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

    @Test func aFileGoesInPiecesAndIsNamedByTheMessage() async throws {
        let model = container.conversation(mac, session: session)
        let bytes = Data((0..<(DraftFile.piece * 2 + 5)).map { UInt8(truncatingIfNeeded: $0) })
        let file = DraftFile(name: "Report.pdf") { bytes }
        model.attach([file])
        // No words are needed with it, and Send waits for it.
        await model.send(run: "live")
        #expect(model.sendError == nil && model.files.isEmpty && file.state == .there)
        #expect(await remote.sentFiles == [[file.id]])
        let pieces = await remote.pieces
        #expect(pieces.map(\.offset) == [0, DraftFile.piece, DraftFile.piece * 2])
        #expect(pieces.allSatisfy { $0.id == file.id && $0.name == "Report.pdf" && $0.size == bytes.count })
        #expect(pieces.reduce(Data()) { $0 + $1.data } == bytes)
    }

    @Test func aFileTheMacRefusesStaysWithTheMessage() async throws {
        await remote.refuseFiles(RemoteError(message: "Update Cascade on your Mac to send files."))
        let model = container.conversation(mac, session: session)
        let file = DraftFile(name: "a.txt") { Data("a".utf8) }
        model.draft = "look"
        model.attach([file])
        await model.send(run: "live")
        #expect(model.sendError == "Update Cascade on your Mac to send files.")
        #expect(model.draft == "look" && model.files.map(\.id) == [file.id])
        #expect(await remote.messages.isEmpty)
        await remote.refuseFiles(nil)
        model.retry(file)
        await model.send(run: "live")
        #expect(await remote.messages == ["look"] && model.files.isEmpty)
        // More than a message takes are left out, and one taken out is not sent.
        model.attach((0..<12).map { n in DraftFile(name: "\(n)") { Data() } })
        #expect(model.files.count == 10)
        model.remove(model.files[0])
        #expect(model.files.first?.name == "1")
    }

    @Test func aPhotoIsMadeSmallAndUpright() throws {
        let big = UIGraphicsImageRenderer(size: CGSize(width: 1600, height: 1200)).image { context in
            for n in 0..<4000 { UIColor(hue: Double(n % 97) / 97, saturation: 1, brightness: 1, alpha: 1).setFill(); context.fill(CGRect(x: n % 80 * 20, y: n / 80 * 24, width: 20, height: 24)) }
        }
        let turned = UIImage(cgImage: try #require(big.cgImage), scale: 1, orientation: .right)
        let data = try #require(turned.jpegData(compressionQuality: 1))
        let small = try #require(UIImage(data: try DraftFile.photo(data + Data(count: 1_500_000))))
        #expect(small.imageOrientation == .up && small.size.height == 2048 && small.size.width < small.size.height)
        #expect(throws: RemoteError.self) { try DraftFile.photo(Data("no".utf8)) }
    }

    @Test func aScreenshotIsNamedAsThePNGItStays() async throws {
        let shot = try #require(UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { $0.fill(CGRect(x: 0, y: 0, width: 20, height: 20)) }.pngData())
        let file = DraftFile(name: "Photo.jpg") { try DraftFile.photo(shot) }
        file.send(to: PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token"), through: Remote())
        try await file.arrives()
        #expect(file.name == "Photo.png")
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

@MainActor @Test func aModelPickedHereIsAskedOfTheMacAndShownUntilTheAgentSays() async throws {
    let remote = Remote(), mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token")
    let agent = AgentControls(mac: mac, target: .init(task: "s", run: "live", mode: .chat), remote: remote)
    #expect(!agent.known && !agent.canSwitch)
    let watch = Task { await agent.watch() }
    defer { watch.cancel() }
    func until(_ met: () -> Bool) async throws { for _ in 0..<600 where !met() { try await Task.sleep(for: .milliseconds(10)) } }
    try await until { agent.canSwitch }
    #expect(agent.name == "Opus" && agent.effort == "High" && agent.readout?.status?.percent == 42)
    let haiku = try #require(agent.catalog.model("haiku"))
    try await agent.change(to: agent.selection(of: haiku))
    let asked = await remote.switched
    #expect(asked.count == 1 && asked.first?.runId == "live" && asked.first?.model == "haiku" && asked.first?.effort == nil)
    // The agent still says the old one: what was picked stands.
    #expect(agent.name == "Haiku" && agent.effort == nil)
    await remote.runs(AgentStatus(model: "opus", effort: "medium", tokens: 90_000, window: 200_000, percent: 45))
    try await until { agent.readout?.status?.percent == 45 }
    #expect(agent.name == "Opus" && agent.effort == "Medium", "changed on the Mac")
}

@MainActor @Test func aSimulatorsScreenTakesTouchesInItsOwnPoints() throws {
    // SPS, PPS and a picture, with either start code.
    let bytes: [UInt8] = [9, 0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 0, 0, 3, 4]
    #expect(SimulatorVideo.units(bytes, from: 1).map { Array(bytes[$0]) } == [[0x67, 1, 2], [0x68, 3], [0x65, 0, 0, 3, 4]])
    var video = SimulatorVideo()
    #expect(throws: (any Error).self) { try video.sample(of: Data("nothing of the kind".utf8)) }
    // A picture of others that were never seen is not shown.
    let header: [UInt8] = [0x46, 0x53, 1, 0] + [UInt8](repeating: 0, count: 12) + [1, 0x41]
    #expect(throws: (any Error).self) { try video.sample(of: Data(header + [0, 0, 1, 0x41, 7])) }
    #expect(video.waiting)
    // What only describes the video asks for nothing.
    #expect(try video.sample(of: Data(header + [0, 0, 1, 0x68, 7])) == nil)
}

@MainActor @Test func whatTheAgentAsksIsAnsweredFromHereOnce() async throws {
    // As the Mac lists it.
    let told = #"[{"id":"one","request":{"tool":"Bash","kind":"run","detail":"git push","reason":"","truncated":false,"terminalAsks":true,"prompt":{"kind":"approval","choices":[{"id":"allow","role":"allow"},{"id":"allow-always","role":"allow","detail":"Bash(git push:*) — this project"},{"id":"deny","role":"deny","takesText":true}]}}},{"id":"two","request":{"tool":"Edit","kind":"edit","detail":"/a.swift","reason":"","old":"x","new":"y","truncated":true,"prompt":{"kind":"approval","choices":[{"id":"allow","role":"allow"},{"id":"allow-always","role":"allow","sessionOnly":true},{"id":"deny","role":"deny"}]}}}]"#
    let asks = try JSONDecoder().decode([AgentAsk].self, from: Data(told.utf8))
    #expect(asks[0].whole && asks[0].lasting == nil, "a rule for later is given on the Mac")
    #expect(!asks[1].whole && asks[1].lasting != nil && asks[1].shown == "/a.swift\n- x\n+ y")
    let remote = Remote(), kept = KeptAnswers(folder: .temporaryDirectory.appending(path: UUID().uuidString))
    let model = ConversationViewModel(mac: mac, session: session, remote: remote, kept: kept)
    await remote.ask(asks, refusing: RemoteError(message: "Connection lost", unreachable: true))
    await model.refresh()
    let first = try #require(model.ask)
    await model.answer(first, .init(choice: "allow"))
    #expect(model.ask?.id == "one" && model.answerError == "Connection lost", "it still waits, and is not answered again by itself")
    await remote.ask(asks)
    await model.answer(first, .init(choice: "allow"))
    #expect(await remote.answers == [AgentAnswer(to: first, in: session, .init(choice: "allow"))])
    #expect(model.ask?.id == "two", "gone before the Mac says so, and the next is up")
    await model.answer(first, .init(choice: "allow"))
    #expect(await remote.answers.count == 1, "a late press answers nothing that came after")
    await remote.ask([])
    await remote.setTranscriptVersion("v2")
    await model.refresh()
    #expect(model.ask == nil)
}

@MainActor @Test func aPageKeptWhileItsAgentAskedIsReadAgain() async throws {
    let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    func until(_ met: () -> Bool) async throws {
        for _ in 0..<600 where !met() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(met())
    }
    let remote = Remote(), kept = KeptAnswers(folder: folder)
    let ask = AgentAsk(id: "one", request: .init(tool: "Bash", detail: "ls", reason: "", truncated: false))
    await remote.ask([ask])
    let sessions = SessionsViewModel(mac: mac, remote: remote)
    let before = ConversationViewModel(mac: mac, session: session, remote: remote, kept: kept)
    let shown = Task { await before.watch(sessions) }
    try await until { before.ask != nil }
    shown.cancel()
    await shown.value
    try await until { kept.transcript(mac.id, session) != nil }
    let after = ConversationViewModel(mac: mac, session: session, remote: remote, kept: kept)
    let again = Task { await after.watch(sessions) }
    try await until { after.ask == ask }
    again.cancel()
}

@MainActor @Test func whatAChatAsksIsAnsweredInItsOwnTerms() async throws {
    func told(_ json: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)) }
    let remote = Remote()
    let chat = Session(id: "chat:t1", projectId: "p", name: "Chat", title: "", branch: "", worktree: "/w", cli: "", chatID: "t1")
    let model = ConversationViewModel(mac: mac, session: chat, remote: remote)
    let approval = #"{"kind":"approval.requested","payload":{"requestId":"r1","lifecycleGeneration":"g2","requestKind":"command","detail":"npm test"}}"#
    let question = #"{"kind":"user-input.requested","payload":{"requestId":"q1","questions":[{"id":"a","question":"Which?","options":[{"label":"Red","value":"red"},{"label":"Blue"}]}]}}"#
    await remote.request(try told(#"{"activities":[\#(approval),\#(question)],"pendingInteractions":null}"#))
    await model.refresh()
    let first = try #require(model.ask)
    #expect(first.shown == "npm test" && first.whole && first.lasting != nil)
    await model.answer(first, .init(choice: "allow"))
    let second = try #require(model.ask)
    await model.answer(second, .init(choice: "answer", answers: ["a": ["Red"]]))
    #expect(model.ask == nil)
    let sent = await remote.answers.map { (try? JSONValue.from($0))?.jsonText }
    #expect(sent == [#"{"decision":"accept","generation":"g2","id":"r1","thread":"t1"}"#, #"{"answers":{"a":"red"},"id":"q1","thread":"t1"}"#])
    // The answer did not get through: it is asked again, and says why.
    let failed = #"{"kind":"provider.approval.respond.failed","payload":{"requestId":"r1","lifecycleGeneration":"g2","settlementStatus":"retryable","detail":"Try again"}}"#
    await remote.request(try told(#"{"activities":[\#(approval),\#(failed)],"pendingInteractions":[{"requestId":"r1","lifecycleGeneration":"g2","status":"retryable"}]}"#))
    await remote.setTranscriptVersion("v2")
    await model.refresh()
    #expect(model.ask?.refusal == "Try again")
}
