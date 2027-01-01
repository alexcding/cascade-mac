import AppKit
import Foundation
import IOKit.pwr_mgt
import Testing

// MARK: - Fixtures

/// This Mac's remote routes, answered from what the test sets; every call is kept.
final class FakeRemote: RemoteServing, @unchecked Sendable {
    private let lock = NSLock()
    private var _status = RemoteStatus(enabled: true, port: 52000, fingerprint: "self")
    private var _peers: [RemotePeer] = []
    private var _sessions: [String: [WorkspaceSession]] = [:]
    private var _chats: [String: [JSONValue]] = [:]
    private var _projects: [String: [RemoteProject]] = [:]
    private var _states: [String: [String: RemoteSessionStatus]] = [:]
    private(set) var reported: [[String: RemoteSessionStatus]] = []
    private var _calls: [String] = []
    private var _paired: RemotePeer?
    private var _pairingSeconds = 300

    var calls: [String] { lock.withLock { _calls } }
    func set(peers: [RemotePeer]) { lock.withLock { _peers = peers } }
    func set(sessions: [WorkspaceSession], chats: [JSONValue], for peer: String) {
        lock.withLock { _sessions[peer] = sessions; _chats[peer] = chats }
    }
    func set(projects: [RemoteProject], for peer: String) { lock.withLock { _projects[peer] = projects } }
    func set(states: [String: RemoteSessionStatus], for peer: String) { lock.withLock { _states[peer] = states } }
    func pairs(as peer: RemotePeer) { lock.withLock { _paired = peer } }
    func pairingLasts(_ seconds: Int) { lock.withLock { _pairingSeconds = seconds } }
    private func log(_ call: String) { lock.withLock { _calls.append(call) } }
    private var _failsTranscript = false
    var failsTranscript: Bool { get { lock.withLock { _failsTranscript } } set { lock.withLock { _failsTranscript = newValue } } }

    func status() async throws -> RemoteStatus { log("status"); return lock.withLock { _status } }
    func setEnabled(_ enabled: Bool) async throws -> RemoteStatus {
        log("enabled \(enabled)")
        return lock.withLock { _status.enabled = enabled; return _status }
    }
    func allowTunnels(_ allowed: Bool) async throws { log("tunnels \(allowed)") }
    var tunnelled: [RemoteOffer] = []
    func tunnel(_ offer: RemoteOffer) async throws -> RemoteAnswer {
        if offer.proof == "bad" { throw BackendError.operation("the offer is from no paired device") }
        tunnelled.append(offer)
        return RemoteAnswer(candidates: ["203.0.113.9:4242"])
    }
    private var _invitations: [RemoteInvitationState] = []
    private var _clients: [RemoteClient] = []
    func set(invitations: [RemoteInvitationState], clients: [RemoteClient] = []) { lock.withLock { _invitations = invitations; _clients = clients } }
    func invitations() async throws -> [RemoteInvitationState] { lock.withLock { _invitations } }
    func makeInvitation() async throws -> RemoteInvitationMade {
        log("invite")
        lock.withLock { _invitations.append(.init(id: "guest", expires: 100)) }
        return .init(id: "guest", token: "ask", expires: 100)
    }
    func answer(invitation id: String, asker: String, allow: Bool) async throws { log("answer \(id) \(asker) \(allow)") }
    func cancel(invitation id: String) async throws { log("cancel \(id)"); lock.withLock { _invitations.removeAll { $0.id == id } } }
    func clients() async throws -> [RemoteClient] { lock.withLock { _clients } }
    func revoke(client id: String) async throws { log("revoke \(id)") }
    func notify(client id: String, wanted: Bool) async throws {
        log("notify \(id) \(wanted)")
        lock.withLock { if let index = _clients.firstIndex(where: { $0.id == id }) { _clients[index].notified = wanted } }
    }
    func openPairing(name: String?) async throws -> RemotePairingCode { log("open"); return RemotePairingCode(code: "123456", seconds: lock.withLock { _pairingSeconds }, link: "cascade-pair://mac?token=scan") }
    func pairingWindow() async throws -> RemotePairingWindow { RemotePairingWindow(open: false, attemptsLeft: 3, seconds: 0) }
    func closePairing() async throws { log("close") }
    func peers() async throws -> [RemotePeer] { log("peers"); return lock.withLock { _peers } }
    func pair(address: String, code: String, label: String?) async throws -> RemotePeer {
        log("pair \(address) \(code)")
        guard let peer = lock.withLock({ _paired }) else { throw BackendError.operation("wrong code") }
        return peer
    }
    func forget(peer id: String) async throws { log("forget \(id)") }
    func connect(peer id: String, address: String?) async throws { log("connect \(id) \(address ?? "-")") }
    func sessions(peer id: String) async throws -> [WorkspaceSession] {
        log("sessions \(id)")
        return lock.withLock { _sessions[id] ?? [] }
    }
    func projects(peer id: String) async throws -> [RemoteProject] {
        log("projects \(id)")
        return lock.withLock { _projects[id] ?? [] }
    }
    func setTerminalDaemon(socket: String) async throws { log("daemon \(socket)") }
    func sessionStatus(peer id: String) async throws -> [String: RemoteSessionStatus] {
        log("states \(id)")
        guard let states = lock.withLock({ _states[id] }) else { throw BackendError.http(404) }
        return states
    }
    func browserFrame(peer id: String, _ request: RemoteBrowserRequest) async throws -> RemoteBrowserFrame {
        log("browser \(id) \(request.task)")
        return .init(cursor: id, tab: "tab", tabs: [])
    }
    func sessionTranscript(peer id: String, session: String, since: String?, wait: Int?) async throws -> AgentTranscript {
        log("transcript \(id) \(session)")
        if failsTranscript { throw BackendError.operation("connect to 192.0.2.1") }
        return AgentTranscript(revision: "", turns: [], hooks: nil)
    }
    func sessionTranscriptThread(peer id: String, session: String, threadID: String, since: String?, part: ChatPart) async throws -> JSONValue {
        log("thread \(id) \(session)")
        return ["revision": "", "snapshot": .null]
    }
    /// What a session's chat is answered, one after another, the last again and again.
    private var _sessionChats: [JSONValue] = []
    var sessionChats: [JSONValue] { get { lock.withLock { _sessionChats } } set { lock.withLock { _sessionChats = newValue } } }
    private var _holds = false
    var holds: Bool { get { lock.withLock { _holds } } set { lock.withLock { _holds = newValue } } }
    private func nextChat() -> JSONValue? { lock.withLock { _sessionChats.count > 1 ? _sessionChats.removeFirst() : _sessionChats.first } }
    func sessionChat(peer id: String, session: String, since: String?, older: Bool, wait: Int) async throws -> JSONValue {
        log("chat \(id) \(session) \(since ?? "")")
        if failsTranscript { throw BackendError.operation("connect to 192.0.2.1") }
        // As that Mac holds a poll until there is something newer.
        if wait > 0, since != nil, holds { try await Task.sleep(for: .seconds(30)) }
        // Nothing to give: an older Cascade there.
        guard let reply = nextChat() else { throw BackendError.operation("Not found") }
        return reply
    }
    func sessionStep(peer id: String, session: String, step: String) async throws -> JSONValue {
        log("step \(id) \(session) \(step)")
        return ["status": "completed", "data": [:]]
    }
    /// What a session's agent asks, held for as long as it is what the reader has.
    private var _asked: [(id: String, request: AgentPermissionPrompt.Details)] = []
    private var _answers: [RemoteReply] = []
    private var _draft = ""
    var answers: [RemoteReply] { lock.withLock { _answers } }
    var draft: String { get { lock.withLock { _draft } } set { lock.withLock { _draft = newValue } } }
    func asks(_ asked: [(id: String, request: AgentPermissionPrompt.Details)]) { lock.withLock { _asked = asked } }
    func sessionAsks(peer id: String, session: String, since: String?, wait: Int) async throws -> RemoteAsked {
        log("asks \(id) \(session)")
        while true {
            try Task.checkCancellation()
            let asked = lock.withLock { _asked }, revision = asked.map(\.id).joined(separator: ",")
            if revision != since { return .init(revision: revision, asks: asked.map { .init(id: $0.id, request: $0.request) }) }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    func answer(peer id: String, _ answer: RemoteReply) async throws {
        lock.withLock { _answers.append(answer); _asked.removeAll { $0.id == answer.id } }
    }
    func sessionInput(peer id: String, _ request: InputRequest) async throws -> String {
        if let seen = request.seen {
            while draft == seen { try await Task.sleep(for: .milliseconds(5)) }
        }
        return lock.withLock {
            if let next = request.replacement, request.previous == _draft { _draft = next }
            return _draft
        }
    }
    func sendChat(peer id: String, _ chat: DictationService.ChatSend) async throws { log("send \(id) \(chat.target.task) \(chat.text)") }
    func completions(peer id: String, session: String, files: String?) async throws -> JSONValue {
        log("completions \(id) \(session) \(files ?? "-")")
        return files == nil ? ["commands": [["name": "review", "description": "Look", "hint": "", "source": "user"]]] : ["entries": [["path": "Sources/A.swift", "kind": "file"]]]
    }
    private(set) var commands: [RemoteCommand] = []
    private var _commandAnswer = RemoteCommandAccepted(done: true, key: nil)
    var commandAnswer: RemoteCommandAccepted {
        get { lock.withLock { _commandAnswer } }
        set { lock.withLock { _commandAnswer = newValue } }
    }
    /// Run as a command is accepted, before its answer is returned.
    var onCommand: @Sendable (RemoteCommand) -> Void = { _ in }
    private(set) var results: [(key: String, ok: Bool, error: String?)] = []
    func command(peer id: String, _ command: RemoteCommand) async throws -> RemoteCommandAccepted {
        lock.withLock { commands.append(command) }
        onCommand(command)
        return commandAnswer
    }
    func commandResult(key: String, ok: Bool, error: String?, data: JSONValue?) async throws {
        lock.withLock { results.append((key, ok, error)) }
    }
    private var _drafts: [String: SharedDraft] = [:]
    var drafts: [String: SharedDraft] { lock.withLock { _drafts } }
    func setSessionDraft(_ draft: SharedDraft?, task: String) async throws { lock.withLock { _drafts[task] = draft } }
    func setSessionStatus(_ report: RemoteSessionReport) async throws {
        lock.withLock { reported.append(report.sessions) }
    }
    @MainActor func simulator(peer id: String, session: String) -> RemoteLine { RemoteLine(opening: { .init(refused: 409) }) }
    func openTerminal(peer id: String) async throws -> String {
        log("terminal \(id)")
        return "/tmp/remote-\(id).sock"
    }
    func chat(peer id: String) -> any ChatServing {
        RemoteChat { [weak self] method in
            guard let self else { return .null }
            log("chat \(id) \(method)")
            return method == "chat.listThreads" ? .array(lock.withLock { _chats[id] ?? [] }) : .null
        }
    }
}

private struct RemoteChat: ChatServing {
    let answer: @Sendable (String) async throws -> JSONValue
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue { try await answer(method) }
}

private func session(_ id: String, title: String) -> WorkspaceSession {
    WorkspaceSession(id: id, projectId: "p", workspace: "/Users/other/repo", worktree: "/Users/other/repo-\(id)",
                     title: title, branch: "b", url: "", createdAt: nil)
}

private func shell(_ id: String, title: String, subagentOf parent: String? = nil, worktree: String? = nil) -> JSONValue {
    var object: [String: JSONValue] = ["id": .string(id), "projectId": "p", "title": .string(title),
                                       "createdAt": .string("2026-10-0\(id.count)T00:00:00.000Z")]
    if let parent { object["parentThreadId"] = .string(parent) }
    if let worktree { object["worktreePath"] = .string(worktree) }
    return .object(object)
}

private func event(_ json: String) throws -> ServerEvent {
    try JSONDecoder().decode(ServerEvent.self, from: Data(json.utf8))
}

// MARK: - Events

@Test func remoteEventsDecodeWithTheirRelayedEvent() throws {
    let relayed = try event(#"{"type":"remote","peer":"ab","relayed":{"type":"chat-removed","threadId":"t1"}}"#)
    #expect(relayed.peer == "ab" && relayed.relayed?["threadId"]?.string == "t1")
    let reach = try event(#"{"type":"remote-peer","peer":"ab","reach":"online"}"#)
    #expect(reach.reach == "online")
}

@Test func aPeerInAStateThisBuildDoesNotKnowReadsAsOffline() throws {
    let peer = try JSONDecoder().decode(RemotePeer.self, from: Data(#"{"id":"ab","name":"Mac mini","addresses":[],"reach":"asleep"}"#.utf8))
    #expect(peer.reach == .offline)
}

// MARK: - Bonjour

@Test func aSightingNeedsAnIdAHostAndAPort() {
    #expect(RemoteBonjour.sighting(["id": "ab", "name": "Mac mini", "host": "mini.local", "port": "52000"])
        == .init(id: "ab", name: "Mac mini", address: "mini.local:52000"))
    #expect(RemoteBonjour.sighting(["id": "ab", "host": "mini.local", "port": "52000"])?.name == "mini.local")
    #expect(RemoteBonjour.sighting(["host": "mini.local", "port": "52000"]) == nil)
    #expect(RemoteBonjour.sighting(["id": "ab", "host": "mini.local", "port": "0"]) == nil)
    #expect(RemoteBonjour.sighting(["id": "ab", "port": "52000"]) == nil)
}

@Test func aTXTRecordIsEachEntrysLengthThenItsText() {
    let record = RemoteBonjour.txtRecord([("id", "ab"), ("port", "1")])
    #expect(Array(record) == [5] + Array("id=ab".utf8) + [6] + Array("port=1".utf8))
}

// MARK: - Sidebar

@MainActor @Test func aPairedMacHasASectionOfItsOwnAfterThisMacs() throws {
    let peer = RemotePeer(id: "ab", name: "Mac mini", reach: .online)
    let chat = try shell("t1", title: "Fix it").decode(ChatThreadShell.self)
    let entries = SidebarEntry.make(projects: [], sessions: [], remote: [
        SidebarRemoteSection(peer: peer, sessions: [session("s1", title: "Build")], chats: [chat])
    ])
    let tail = entries.suffix(3)
    #expect(tail.map(\.id) == ["label:remote:ab", "remote-session:ab:s1", "remote-chats:ab"])
    #expect(tail.map(\.title) == ["Mac mini", "repo-s1", "Chats"], "a session by its label, as this Mac's are")
    // A session opens its terminal on the other Mac; a chat opens read-only.
    let chats = try #require(tail.last)
    #expect(tail.map(\.destination) == [nil, .remoteSession(peer: "ab", session: "s1"), nil])
    #expect(chats.children.map(\.title) == ["Fix it"] && chats.children.map(\.destination) == [.remoteChat(peer: "ab", thread: "t1")])
    // The folder is this Mac's in all but its button, as nothing is started in it from here.
    #expect(chats.symbol == "chat" && chats.role == .project && chats.folds && chats.hoverable && !chats.starts)
    // Nothing names a path of this Mac's, so nothing offers Finder.
    #expect(tail.flatMap(\.descendants).allSatisfy { $0.detail.isEmpty })

    // Only while it is there: a Mac in any other state lists nothing, its sessions and chats included.
    for reach in [RemotePeer.Reach.offline, .connecting, .revoked, .changed] {
        let away = SidebarEntry.make(projects: [], sessions: [], remote: [
            SidebarRemoteSection(peer: RemotePeer(id: "ab", name: "Mac mini", reach: reach), sessions: [session("s1", title: "Build")], chats: [chat])
        ])
        #expect(!away.contains { $0.id.contains(":ab") }, "\(reach)")
        #expect(away.map(\.id) == SidebarEntry.make(projects: [], sessions: []).map(\.id), "\(reach)")
    }
}

@MainActor @Test func aPairedMacsSessionsAreListedUnderItsProjects() {
    let peer = RemotePeer(id: "ab", name: "Mac mini", reach: .online)
    let orphan = WorkspaceSession(id: "s3", projectId: "gone", workspace: "/Users/other/old", worktree: "/Users/other/old-s3",
                                  title: "Old", branch: "b", url: "", createdAt: nil)
    let entries = SidebarEntry.make(projects: [], sessions: [], remote: [
        SidebarRemoteSection(peer: peer, sessions: [session("s1", title: "Build"), session("s2", title: "Test"), orphan],
                             projects: [RemoteProject(id: "p", name: "cascade-mac"), RemoteProject(id: "empty", name: "Nothing open")])
    ])
    let section = Array(entries.drop { $0.id != "label:remote:ab" })
    // A project with no session there is listed as this Mac's is; a session of no listed project follows the folders.
    #expect(section.map(\.id) == ["label:remote:ab", "remote-project:ab:p", "remote-project:ab:empty", "remote-session:ab:s3"])
    let folder = section[1]
    #expect(folder.title == "cascade-mac" && folder.role == .project && folder.destination == nil)
    #expect(folder.children.map(\.destination) == [.remoteSession(peer: "ab", session: "s1"), .remoteSession(peer: "ab", session: "s2")])
}

@MainActor @Test func aPairedMacsSessionsAreDrawnInTheStateItsAppReports() async throws {
    let peer = RemotePeer(id: "ab", name: "Mac mini", reach: .online)
    let remote = FakeRemote()
    remote.set(peers: [peer])
    remote.set(sessions: [session("s1", title: "Build"), session("s2", title: "Test")], chats: [], for: "ab")
    remote.set(states: ["s1": RemoteSessionStatus(live: true, busy: true)], for: "ab")
    let store = RemotePeersStore()
    store.connect(remote)
    await store.settle()
    func states() -> [String: SidebarSessionStatus] {
        let section = SidebarRemoteSection(peer: peer, sessions: store.sessions["ab"] ?? [], states: store.states["ab"])
        var drawn: [String: SidebarSessionStatus] = [:]
        for entry in SidebarEntry.remoteRows(section) {
            if case .session(let state) = entry.role, case .remoteSession(_, let id)? = entry.destination { drawn[id] = state }
        }
        return drawn
    }
    // Working there; not listed there, so stopped.
    #expect(states()["s1"]?.busy == true && states()["s1"]?.live == true)
    #expect(states()["s2"]?.live == false)

    // It says they changed: read again.
    remote.set(states: ["s1": RemoteSessionStatus(done: true), "s2": RemoteSessionStatus(live: true, needsInput: true)], for: "ab")
    store.receive(try event(#"{"type":"remote","peer":"ab","relayed":{"type":"session-status"}}"#))
    await store.settle()
    #expect(states()["s1"]?.live == false && states()["s2"]?.needsInput == true)

    #expect(states()["s1"]?.done == true)

    // An older Cascade there reports none: drawn live, as opening one is how to find out.
    let older = SidebarRemoteSection(peer: peer, sessions: [session("s1", title: "Build")])
    let row = try #require(SidebarEntry.remoteRows(older).first { $0.destination == .remoteSession(peer: "ab", session: "s1") })
    guard case .session(let state) = row.role else { Issue.record("not a session row"); return }
    #expect(state.live && !state.busy)
}

/// What was kept here of a paired Mac's chat is on screen before that Mac is heard, stays there while it is away, and is then as it is there.
@MainActor @Test func aPairedMacsChatShowsWhatWasKeptUntilThatMacAnswers() async throws {
    let remote = FakeRemote(), terminal = TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true)
    var away = false
    let chat = AppViewModel.remoteChat(peer: "ab", session: session("s1", title: "Build"), cli: "claude", service: remote, away: { away },
                                       terminal: terminal, showTerminal: {}, openLink: { _ in true })
    defer { chat.retire() }
    func reply(_ sequence: Int, partial: Bool, _ text: String) -> JSONValue {
        ["revision": .string("\(sequence)"), "partial": .bool(partial), "from": "m", "earlier": .bool(false),
         "agent": partial ? .null : ["atPrompt": .null, "asking": .bool(true), "profile": ["id": "claude", "queuesMidTurn": .bool(true)]],
         "snapshot": ["snapshotSequence": .number(Double(sequence)), "thread": ["id": "transcript-s1", "messages": [["id": "m", "role": "user", "text": .string(text)]], "activities": []]]]
    }
    remote.sessionChats = [reply(1, partial: true, "kept"), reply(2, partial: false, "now"), ["revision": "2"]]
    chat.appear()
    // What it reads by itself, as it does while shown, is not what is looked at.
    chat.disappear()
    let native = try #require(chat.native)
    // Nothing draws it here.
    native.onFail = {}
    await chat.refresh()
    for _ in 0..<200 where native.read < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(native.read == 2)
    #expect(native.snapshot.json.contains("now"))
    #expect(remote.calls.filter { $0.hasPrefix("chat ab s1") }.prefix(2) == ["chat ab s1 ", "chat ab s1 1"], "read on at once")
    #expect(!remote.calls.contains { $0.hasPrefix("thread") })
    // How the agent is came with it: nothing else is read for that, but once for what was said long before.
    await chat.refresh()
    for _ in 0..<200 where !remote.calls.contains("transcript ab s1") { try await Task.sleep(for: .milliseconds(10)) }
    await chat.refresh()
    #expect(remote.calls.filter { $0 == "transcript ab s1" }.count == 1)

    remote.failsTranscript = true
    away = true
    await chat.refresh()
    #expect(chat.error?.hasPrefix(String(localized: "Reconnecting")) == true && native.snapshot.json.contains("now"))
    remote.failsTranscript = false
    await chat.refresh()
    #expect(chat.error == nil)
}

/// The poll is held by the other Mac until there is something newer, and older messages are had meanwhile.
@MainActor @Test func olderMessagesOfAPairedMacsChatDoNotWaitForItsPoll() async throws {
    let remote = FakeRemote(), terminal = TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true)
    let chat = AppViewModel.remoteChat(peer: "ab", session: session("s1", title: "Build"), cli: "claude", service: remote,
                                       terminal: terminal, showTerminal: {}, openLink: { _ in true })
    defer { chat.retire() }
    func reply(_ sequence: Int, from: String, _ texts: [String]) -> JSONValue {
        let messages = texts.map { JSONValue.object(["id": .string($0), "role": "user", "text": .string($0)]) }
        return ["revision": .string("\(sequence)"), "partial": .bool(false), "from": .string(from), "earlier": .bool(true), "agent": ["asking": .bool(false)],
                "snapshot": ["snapshotSequence": .number(Double(sequence)), "thread": ["id": "transcript-s1", "messages": .array(messages), "activities": []]]]
    }
    remote.sessionChats = [reply(1, from: "new", ["new"]), reply(2, from: "old", ["old", "new"])]
    remote.holds = true
    chat.appear()
    let native = try #require(chat.native)
    native.onFail = {}
    func settle(_ done: () -> Bool) async throws { for _ in 0..<300 where !done() { try await Task.sleep(for: .milliseconds(10)) } }
    // Shown, and the next poll is on its way.
    try await settle { remote.calls.contains("chat ab s1 1") }
    #expect(remote.calls.contains("chat ab s1 1"))
    native.onNearTop()
    try await settle { native.snapshot.json.contains("old") }
    #expect(native.snapshot.json.contains("old"))
}

@MainActor @Test func aPairedMacsSessionShowsItsConversationAsAChatThatTypesIntoItsTerminal() async throws {
    let remote = FakeRemote()
    let terminal = TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true)
    let model = RemoteTerminalModel(peer: "ab", session: session("s1", title: "Build"), macName: "Mac mini", terminal: terminal)
    defer { model.retire(); UserDefaults.standard.removeObject(forKey: "remote.chatMode.ab.s1") }
    #expect(!model.canShowChat, "no agent, no chat")
    model.makeChat = {
        AppViewModel.remoteChat(peer: "ab", session: session("s1", title: "Build"), cli: "claude", service: remote,
                                terminal: terminal, showTerminal: { model.setChatShown(false) }, openLink: { _ in true })
    }
    model.setChatShown(true)
    let chat = try #require(model.chat)
    #expect(model.showsChat && terminal.coveredByChat && model.chosenChat)
    // Files here are not that Mac's.
    #expect(!chat.takesFiles)
    await chat.refresh()
    #expect(remote.calls.contains("transcript ab s1"), "read from that Mac, by the session")

    model.setChatShown(false)
    #expect(!model.showsChat && !terminal.coveredByChat && !model.chosenChat)

    let typing = try await chat.accept("keep this draft")
    let nextTerminal = TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true)
    let next = RemoteTerminalModel(peer: "ab", session: session("s1", title: "Build"), macName: "Mac mini", terminal: nextTerminal)
    defer { next.retire() }
    next.makeChat = {
        AppViewModel.remoteChat(peer: "ab", session: session("s1", title: "Build"), cli: "codex", service: remote,
                                terminal: nextTerminal, showTerminal: {}, openLink: { _ in true })
    }
    next.takeUnsent(from: chat)
    model.retire()
    await typing.value
    #expect(next.chat?.returned?.text == "keep this draft")
}

/// Its tabs are in the window's pane column, as a session's here are, and stay open over a new connection.
@MainActor @Test func aPairedMacsTabsAreInTheContextPane() throws {
    func made() -> RemoteTerminalModel {
        RemoteTerminalModel(peer: "ab", session: session("s1", title: "Build"), macName: "Mac mini",
                            terminal: TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true))
    }
    let model = made(), next = made()
    defer { next.retire() }
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }))
    coordinator.root = .remoteTerminal(model)
    #expect(coordinator.shownRemoteSession == nil && coordinator.root.windowToolbar.pane?.isEmpty != false, "none to ask")
    for each in [model, next] { each.browserRead = { _ in throw CancellationError() } }
    #expect(coordinator.shownRemoteSession === model && !coordinator.showsPaneColumn)
    #expect(coordinator.root.windowToolbar.pane?.map(\.id) == ["pane-controls"])
    model.setPaneShown(true)
    #expect(coordinator.showsPaneColumn)
    model.browser.select("page")
    next.takePane(from: model)
    model.retire()
    #expect(next.showsPane && next.browser.tab == "page")
    // Shown again, it stays on a tab that is there, or may be, and leaves one closed there meanwhile to that Mac.
    next.checkTab()
    #expect(next.browser.tab == "page", "a Mac that has not said")
    var there = RemoteSessionStatus(live: true)
    next.agentState = { there }
    there.tabs = [.init(id: "page", title: "Page")]
    next.checkTab()
    #expect(next.browser.tab == "page")
    there.tabs = [.init(id: "other", title: "Other")]
    next.checkTab()
    #expect(next.browser.tab == nil)
    model.setPaneShown(true)
    #expect(!model.showsPane, "over is over")
}

/// Its tabs are opened and closed from here where that Mac says they may be, and an older one's only looked at.
@MainActor @Test func aPairedMacsTabsAreOpenedAndClosedFromHere() async throws {
    let model = RemoteTerminalModel(peer: "ab", session: session("s1", title: "Build"), macName: "Mac mini",
                                    terminal: TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true))
    defer { model.retire() }
    model.browserRead = { _ in throw CancellationError() }
    var state = RemoteSessionStatus(live: true), asked = [String](), failed = [String](), refuses = false
    state.hasTabs = true
    state.tabs = [.init(id: "one", title: "One", kind: "page"), .init(id: "two", title: "Two", kind: "file")]
    model.agentState = { state }
    model.onTabError = { failed.append($0) }
    model.tabCommand = { op, args in
        asked.append("\(op) \(args["tab"]?.string ?? args["kind"]?.string ?? "") \(args["address"]?.string ?? args["to"]?.string ?? "")".trimmingCharacters(in: .whitespaces))
        if refuses { throw BackendError.operation("unsaved") }
        return op == "open-tab" ? ["id": "three", "title": "Terminal", "kind": "terminal"] : .null
    }
    func settled(_ count: Int) async throws { for _ in 0..<200 where asked.count < count || model.openingTab { try await Task.sleep(for: .milliseconds(5)) }; try await Task.sleep(for: .milliseconds(20)) }
    model.setPaneShown(true)
    model.browser.select("one")
    model.closeTab("one"); model.openTab("terminal")
    #expect(!model.canChangeTabs && asked.isEmpty && !model.showsAddress && model.tabs.count == 2, "an older Mac")

    state.opens = ["changes", "page", "terminal", "later"]
    #expect(model.newTabKinds == [.code, .terminal, .web], "in this Mac's order, and none it does not know")
    #expect(model.showsAddress)
    model.go("address", address: "example.com")
    model.openTab("terminal")
    try await settled(2)
    #expect(Set(asked) == ["go-tab one example.com", "open-tab terminal"])
    #expect(model.browser.tab == "three" && model.tabs.map(\.id) == ["one", "two", "three"] && !model.showsAddress, "there before that Mac lists it")
    model.checkTab()
    #expect(model.browser.tab == "three")
    state.tabs?.append(.init(id: "three", title: "Terminal", kind: "terminal"))
    model.settleTabs()

    // The last shell gives way to the empty page, at once, and stays gone until that Mac's list is without it.
    model.closeTab("three")
    #expect(model.asking == .terminal && model.browser.tab == nil && model.tabs.map(\.id) == ["one", "two"])
    try await settled(3)
    #expect(asked.last == "close-tab three" && model.tabs.map(\.id) == ["one", "two"])
    state.tabs?.removeLast()
    model.settleTabs()

    refuses = true
    model.select("two")
    model.closeTab("two")
    #expect(model.browser.tab == "one")
    try await settled(4)
    #expect(failed == ["unsaved"] && model.tabs.map(\.id) == ["one", "two"] && model.browser.tab == "two", "refused, it is back")
    refuses = false
    model.closeTab("two"); model.closeTab("one")
    #expect(model.asking == .web && model.browser.tab == nil, "nothing is asked for pictures of")
    try await settled(6)
    (state.tabs, state.hasTabs) = (nil, false)
    model.settleTabs()
    #expect(model.showsNoTab && model.tabs.isEmpty)
    model.setNewPage(true)
    #expect(model.showsAddress)
}

/// Its pane is worked by kinds, as a session's own is: an icon for each, and only the kind's tabs in the row.
@MainActor @Test func aPairedMacsPaneIsWorkedByKinds() async throws {
    let model = RemoteTerminalModel(peer: "ab", session: session("s1", title: "Build"), macName: "Mac mini",
                                    terminal: TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true))
    defer { model.retire() }
    model.browserRead = { _ in throw CancellationError() }
    var state = RemoteSessionStatus(live: true), asked = [String]()
    state.hasTabs = true
    state.tabs = [.init(id: "one", title: "One", kind: "page"), .init(id: "two", title: "Two", kind: "page"), .init(id: "a", title: "a.swift", kind: "file")]
    model.agentState = { state }
    model.tabCommand = { op, args in
        asked.append("\(op) \(args["kind"]?.string ?? "")")
        return ["id": "tool:terminal", "title": "Terminal", "kind": "terminal"]
    }
    model.setPaneShown(true)
    model.browser.select("two")
    #expect(model.kinds == [.code, .web] && model.kind == .web && RemoteTabRow.shows(model), "an older Mac's tabs are picked, no more")
    state.opens = ["changes", "page", "terminal"]
    #expect(model.kinds == [.code, .terminal, .web])
    let row = RemoteTabRow(model: model), window = NSWindow.aside(row, width: 420, height: TabRow.height)
    defer { window.close() }
    let track = try #require(row.first(TabTrack.self))
    #expect(track.places.map(\.id) == ["one", "two"])
    model.showKind(.code)
    #expect(model.browser.tab == "a" && RemoteTabRow.shows(model), "a file has its tab, to close it by")
    try await soon { track.places.map(\.id) == ["a"] }
    model.showKind(.web)
    #expect(model.browser.tab == "two", "the one shown last")

    // A shell there is asked for, not started by coming to its icon.
    model.showKind(.terminal)
    #expect(model.kind == .terminal && model.asking == .terminal && asked.isEmpty && !model.showsAddress && !RemoteTabRow.shows(model))
    model.showKind(.web)
    #expect(model.kind == .web && model.asking == nil && model.browser.tab == "two")
    model.showKind(.terminal)
    model.newTab(.terminal)
    try await soon { model.browser.tab == "tool:terminal" }
    #expect(asked == ["open-tab terminal"] && model.kind == .terminal && model.asking == nil)

    // A new page has a tab to type its address in, and leaves none behind when given up.
    model.showKind(.web)
    model.newTab(.web)
    try await soon { track.places.count == 3 && row.field.currentEditor() != nil }
    #expect(model.kind == .web)
    model.select("one")
    try await soon { track.places.map(\.id) == ["one", "two"] && row.field.isHidden }
    #expect(model.browser.tab == "one" && !model.newPage)

    // Closed, it gives way to another of its kind, and with none left to the kind's empty page.
    model.closeTab("one")
    #expect(model.browser.tab == "two" && model.kind == .web)
    model.closeTab("two")
    #expect(model.asking == .web && model.kind == .web && model.browser.tab == nil && !RemoteTabRow.shows(model), "not another kind's tab")
    // Its New Tab has an address to type, and closes back to the empty page.
    model.newTab(.web)
    #expect(model.newPage && model.asking == nil && RemoteTabRow.shows(model))
    try await soon { track.places.map(\.id) == ["new-page"] }
    model.leaveNewPage()
    #expect(model.asking == .web && model.kind == .web && !model.newPage)
    model.showKind(.terminal)
    #expect(model.browser.tab == "tool:terminal" && !model.newPage)

    // A terminal opened there while one is asked for here is the one shown.
    model.closeTab("tool:terminal")
    #expect(model.asking == .terminal && model.kind == .terminal && model.browser.tab == nil)
    state.tabs = [.init(id: "a", title: "a.swift", kind: "file")]
    try await soon { model.settleTabs(); return model.tabs.map(\.id) == ["a"] }
    model.showKind(.terminal)
    #expect(model.asking == .terminal)
    state.tabs?.append(.init(id: "tool:terminal:2", title: "Terminal", kind: "terminal"))
    model.settleTabs()
    #expect(model.asking == nil && model.browser.tab == "tool:terminal:2" && model.kind == .terminal)
    // A chat alone has its row to close it by, as here; Diff is one of Code's tabs, beside the files.
    state.tabs? += [.init(id: "tool:chat", title: "Chat", kind: "chat"), .init(id: "tool:changes", title: "Diff", kind: "changes")]
    model.settleTabs()
    model.showKind(.chat)
    #expect(model.browser.tab == "tool:chat" && RemoteTabRow.shows(model))
    model.select("tool:changes")
    #expect(model.kind == .code && RemoteTabRow.shows(model))
}

/// What is typed in the address row is for the tab it was begun on, and never goes with another.
@MainActor @Test func anAddressBeingTypedDoesNotGoToAnotherTab() async throws {
    let model = RemoteTerminalModel(peer: "ab", session: session("s1", title: "Build"), macName: "Mac mini",
                                    terminal: TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true))
    defer { model.retire() }
    var state = RemoteSessionStatus(live: true), asked = [String]()
    state.hasTabs = true
    state.tabs = [.init(id: "one", title: "One", kind: "page"), .init(id: "two", title: "Two", kind: "page")]
    state.opens = ["page"]
    model.agentState = { state }
    model.tabCommand = { op, args in asked.append("\(op) \(args["tab"]?.string ?? "") \(args["address"]?.string ?? "")"); return .null }
    model.browser.select("one")
    let row = RemoteTabRow(model: model), window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 40), styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = row
    defer { window.contentView = nil }
    func type(_ text: String) throws -> NSTextView {
        row.edit()
        let editor = try #require(row.field.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(row.field.stringValue == text)
        return editor
    }
    func enter(_ editor: NSTextView) { _ = row.control(row.field, textView: editor, doCommandBy: #selector(NSResponder.insertNewline)) }
    var editor = try type("for-one.test")
    model.browser.select("two")
    try await soon { row.field.currentEditor() == nil && row.field.stringValue.isEmpty }
    enter(editor)
    // Nor is one for a new page, given up for the tab that was there.
    model.setNewPage(true)
    try await soon { row.field.currentEditor() != nil }
    editor = try type("for-new.test")
    model.setNewPage(false)
    try await soon { row.field.currentEditor() == nil && row.field.stringValue.isEmpty }
    enter(editor)
    #expect(asked.isEmpty)
    enter(try type("for-two.test"))
    try await soon { !asked.isEmpty }
    #expect(asked == ["go-tab two for-two.test"])
}

@MainActor @Test func aPairedMacsSessionsAreInItsProjectsFolders() {
    let peer = RemotePeer(id: "ab", name: "Mac mini", reach: .online)
    let other = WorkspaceSession(id: "s3", projectId: "q", workspace: "/q", worktree: "/q-s3",
                                 title: "Docs", branch: "b", url: "", createdAt: nil)
    let section = SidebarRemoteSection(
        peer: peer, sessions: [session("s1", title: "Build"), session("s2", title: "Test"), other],
        projects: [RemoteProject(id: "p", name: "cascade-mac"), RemoteProject(id: "q", name: "docs"), RemoteProject(id: "r", name: "empty")])
    let rows = Array(SidebarEntry.make(projects: [], sessions: [], remote: [section]).drop { $0.id != "label:remote:ab" }.dropFirst())
    #expect(rows.map(\.id) == ["remote-project:ab:p", "remote-project:ab:q", "remote-project:ab:r"])
    #expect(rows.map { $0.children.map(\.id) } == [["remote-session:ab:s1", "remote-session:ab:s2"], ["remote-session:ab:s3"], []])
}

/// A paired Mac's section goes by the menu Tasks does, with its own projects picked.
@MainActor @Test func aPairedMacsSectionIsListedAsTasksIs() throws {
    let now = Date(timeIntervalSince1970: 1_768_000_000)
    var section = SidebarRemoteSection(
        peer: RemotePeer(id: "ab", name: "Mac mini", reach: .online), sessions: [session("s1", title: "Build"), session("s2", title: "Test")],
        projects: [RemoteProject(id: "p", name: "cascade-mac"), RemoteProject(id: "r", name: "empty")],
        states: ["s1": RemoteSessionStatus(live: true, cli: "claude", said: "Done", active: now.timeIntervalSince1970 - 5 * 86_400),
                 "s2": RemoteSessionStatus(live: true, needsInput: true, cli: "codex", said: "", active: now.timeIntervalSince1970 - 60)])
    func rows(_ change: (inout SidebarListOptions) -> Void) -> [SidebarEntry] {
        SidebarEntry.remoteRows(section, list: SidebarListOptions().with(change), now: now)
    }
    func ids(_ change: (inout SidebarListOptions) -> Void) -> [String] { rows(change).flatMap(\.descendants).map(\.id) }
    let p = "remote-project:ab:p", s1 = "remote-session:ab:s1", s2 = "remote-session:ab:s2"
    #expect(ids { $0.sort = .priority; $0.hidesEmptyProjects = true } == [p, s2, s1])
    #expect(ids { $0.cli = "claude" } == [p, s1])
    #expect(ids { $0.days = 1 } == [p, s2])
    #expect(ids { $0.only = ["r"] } == ["remote-project:ab:r"])
    // One just made there is listed until it has a session, whatever is left out.
    section.made = ["r"]
    #expect(ids { $0.hidesEmptyProjects = true; $0.days = 1 } == [p, s2, "remote-project:ab:r"])
    section.made = []
    let loose = rows { $0.groupsProjects = false }
    #expect(loose.map(\.id) == [s1, s2] && loose.first?.subtitle == "cascade-mac")
    #expect(rows { $0.twoLines = true }.flatMap(\.children).allSatisfy { $0.twoLines && $0.previewKey == $0.id })
    #expect(section.states?["s1"]?.preview?.text == "Done" && section.states?["s2"]?.preview?.asks == true)
    // An older Mac tells no more than the state: one line, and no number of days leaves its sessions out.
    section.states = ["s1": RemoteSessionStatus(live: true), "s2": RemoteSessionStatus(live: true)]
    #expect(ids { $0.days = 1; $0.twoLines = true } == [p, s1, s2])
    #expect(rows { $0.twoLines = true }.flatMap(\.children).allSatisfy { !$0.twoLines })

    // Its heading says so, and offers New Project and the menu.
    var order = SidebarOrder()
    order.remoteOnly = ["ab": ["p"]]
    let heading = try #require(SidebarEntry.make(projects: [], sessions: [], order: order, remote: [section]).first { $0.remotePeer == "ab" })
    #expect(heading.offersAdd && heading.filtering)
}

/// New Project on a paired Mac: where it goes, its folders and the project are that Mac's.
@MainActor @Test func aProjectIsMadeOnAPairedMac() async throws {
    final class Asked: @unchecked Sendable { var commands: [RemoteCommand] = [] }
    let asked = Asked()
    let service = RemoteProjectService(macName: "Mac mini") { command in
        asked.commands.append(command)
        switch command.op {
        case "folders":
            let path = command.args["path"]?.string ?? "/Users/other/Developer"
            return try .from(RemoteFolders(path: path, parent: "/Users/other", home: "/Users/other", folders: ["site"]))
        case "create-project":
            return ["id": "new", "name": command.args["name"] ?? .null, "repo": "", "workspace": command.args["workspace"] ?? .null]
        default: throw BackendError.operation(RemoteProjectService.refused)
        }
    }
    let model = NativeCreationFlowFactory(chooseFolder: { nil }).remoteProjectEditor(service: service)
    var saved: Project?
    model.onAction = { if case .saved(let project) = $0 { saved = project } }
    await model.prepareRemote()
    #expect(model.location == "/Users/other/Developer")
    model.location = "~/Code"
    model.createsFolder = true
    model.draft.name = "My Site"
    #expect(model.newFolder == "/Users/other/Code/My-Site", "that Mac's home, not this one's")

    // Choose… opens that Mac's folders.
    let picking = Task { await model.pickLocation() }
    try await waitUntil { model.remote?.browser != nil }
    let browser = try #require(model.remote?.browser)
    await browser.start()
    browser.selected = "site"
    #expect(browser.chosen == "/Users/other/Code/site")
    model.remote?.finish(browser.chosen)
    await picking.value
    #expect(model.location == "/Users/other/Code/site" && model.remote?.browser == nil)

    await model.save()
    let sent = try #require(asked.commands.last)
    #expect(sent.op == "create-project" && sent.args["createFolder"] == true && sent.args["workspace"] == "/Users/other/Code/site/My-Site")
    #expect(sent.args["worktreeSetup"] == nil, "no script that Mac would run")
    #expect(!model.ideChoices.contains { $0.id == "custom" } && sent.args["ideCmd"] == nil)
    #expect(saved?.id == "new")

    // An older Cascade there cannot be asked.
    await #expect { try await service.detect("/w") } throws: { $0.localizedDescription == "Update Cascade on Mac mini to create projects there." }
}

/// A paired Mac's project's settings are read, changed and deleted there; only what may be changed from here is sent.
@MainActor @Test func aPairedMacsProjectIsChangedThere() async throws {
    final class Asked: @unchecked Sendable { var commands: [RemoteCommand] = [] }
    let asked = Asked()
    let service = RemoteProjectService(macName: "Mac mini") { command in
        asked.commands.append(command)
        switch command.op {
        case "project": return ["id": "p", "name": "Site", "repo": "acme/site", "workspace": "/Users/other/site", "worktreeSetup": "make"]
        case "update-project": return ["id": "p", "name": command.args["name"] ?? .null, "repo": "acme/site", "workspace": "/Users/other/site"]
        case "delete-project": return .null
        case "create-project", "clone-project": return ["id": "q", "name": "Site", "repo": "acme/site", "workspace": "/Users/other/site"]
        default: throw BackendError.operation(RemoteProjectService.refused)
        }
    }
    let project = try await service.load("p")
    let model = NativeCreationFlowFactory(chooseFolder: { nil }).remoteProjectSettings(project: project, service: service)
    var done: [ProjectEditorViewModel.Action] = []
    model.onAction = { done.append($0) }
    model.draft.name = "Website"
    await model.save()
    let sent = try #require(asked.commands.last)
    #expect(sent.op == "update-project" && sent.project == "p" && sent.args["name"] == "Website")
    #expect(sent.args["workspace"] == nil && sent.args["worktreeSetup"] == nil, "its folder and scripts are that Mac's")
    #expect(done.count == 1)

    let request = try #require(model.makeDeletionRequest())
    await model.delete(request)
    #expect(asked.commands.last?.op == "delete-project" && asked.commands.last?.project == "p")
    // A clone is an op an older Cascade refuses; a project made without one never carries the field.
    var draft = ProjectDraft()
    draft.name = "Site"; draft.workspace = "/Users/other/site"; draft.cloneRepo = "acme/site"
    _ = try await service.save(draft, id: nil)
    #expect(asked.commands.last?.op == "clone-project" && asked.commands.last?.args["cloneRepo"] == "acme/site")
    draft.cloneRepo = ""
    _ = try await service.save(draft, id: nil)
    #expect(asked.commands.last?.op == "create-project" && asked.commands.last?.args["cloneRepo"] == nil)
    #expect(RemoteProjectService.wait(for: RemoteCommand(op: "clone-project", args: ["cloneRepo": "acme/site"])) == .seconds(1800))
}

/// What a paired Mac is told of a folder here: the folders in it, by name.
@Test func aFolderListsTheFoldersInIt() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-folders-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    for name in ["b10", "b2", ".hidden", "Some.app"] {
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    try Data().write(to: folder.appendingPathComponent("file.txt"))
    let read = try await RemoteFolders.read(folder.path)
    #expect(read.folders == ["b2", "b10"] && read.parent == (read.path as NSString).deletingLastPathComponent)
    #expect(try await RemoteFolders.read("/").parent == nil)
    // A link to a folder opens as one, by its own path.
    let link = folder.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appendingPathComponent("b2"))
    try FileManager.default.createDirectory(at: folder.appendingPathComponent("b2/inside"), withIntermediateDirectories: true)
    #expect(try await RemoteFolders.read(folder.path).folders == ["b2", "b10", "link"])
    let linked = try await RemoteFolders.read(link.path)
    #expect(linked.folders == ["inside"] && linked.path.hasSuffix("/link"))
}

/// A project made on a paired Mac is listed at once, and a read begun before it was made does not take it away.
@MainActor @Test func aProjectJustMadeOnAPairedMacStaysListed() async throws {
    let remote = FakeRemote(), old = RemoteProject(id: "p", name: "Old"), new = RemoteProject(id: "new", name: "New")
    remote.set(peers: [RemotePeer(id: "ab", name: "Mac mini", reach: .online)])
    remote.set(projects: [old], for: "ab")
    let store = RemotePeersStore()
    store.connect(remote)
    await store.settle()
    var seen: [[String]] = []
    store.onRead = { seen.append(store.projects["ab"]?.map(\.id) ?? []) }
    store.receive(ServerEvent(type: "remote", projectId: nil, id: nil, peer: "ab", relayed: ["type": "tasks"]))
    store.made(new, on: "ab")
    #expect(store.projects["ab"] == [old, new] && store.made["ab"] == ["new"])
    // The read under way ends without it; the one after it, begun since, is the Mac's word.
    await store.settle()
    #expect(seen == [["p", "new"], ["p"]])
    // An edit there is told, and read.
    remote.set(projects: [old, new], for: "ab")
    store.receive(ServerEvent(type: "remote", projectId: nil, id: nil, peer: "ab", relayed: ["type": "sync"]))
    await store.settle()
    #expect(store.projects["ab"] == [old, new])
}

@MainActor @Test func aCommandToAPairedMacWaitsForItsAppsAnswerByItsKey() async throws {
    let remote = FakeRemote()
    remote.set(peers: [RemotePeer(id: "ab", name: "Mac mini", reach: .online)])
    let store = RemotePeersStore()
    store.connect(remote)
    await store.settle()

    // Done there at once: a rename.
    #expect(try await store.perform(peer: "ab", RemoteCommand(op: "rename", task: "s1", args: ["name": "Build"])) == .null)
    #expect(remote.commands.last == RemoteCommand(op: "rename", task: "s1", args: ["name": "Build"]))

    // Handed to its app: answered by the key, later.
    remote.commandAnswer = RemoteCommandAccepted(done: nil, key: "k1")
    async let started = store.perform(peer: "ab", RemoteCommand(op: "start", task: "s1"))
    try await Task.sleep(for: .milliseconds(50))
    store.receive(try event(#"{"type":"remote","peer":"ab","relayed":{"type":"session-command-done","key":"k1","ok":true,"data":{"live":true}}}"#))
    #expect(try await started == ["live": true])

    // Its answer heard before the command's own reply came back.
    remote.commandAnswer = RemoteCommandAccepted(done: nil, key: "k2")
    remote.onCommand = { [store] _ in
        Task { @MainActor in
            store.receive(try event(#"{"type":"remote","peer":"ab","relayed":{"type":"session-command-done","key":"k2","ok":false,"error":"Not now"}}"#))
        }
    }
    await #expect(throws: BackendError.self) { try await store.perform(peer: "ab", RemoteCommand(op: "remove", task: "s1"), wait: .seconds(2)) }

    // No answer: it gives up.
    remote.onCommand = { _ in }
    remote.commandAnswer = RemoteCommandAccepted(done: nil, key: "k3")
    await #expect(throws: BackendError.self) { try await store.perform(peer: "ab", RemoteCommand(op: "fork", task: "s1"), wait: .milliseconds(100)) }
}

@MainActor @Test func removingAPairedMacsSessionShowsThatMacsPlanAndRemovesWhatItShowed() async throws {
    final class Asked: @unchecked Sendable { var commands: [RemoteCommand] = [] }
    let asked = Asked()
    let removal = RemoteSessionRemoval(perform: { command in
        asked.commands.append(command)
        return command.op == "removal" ? ["sessions": ["s1", "s2"], "removesWorktree": true, "holders": ["Xcode (PID 7)"]] : .null
    })
    let sessions = [session("s1", title: "Build"), session("s2", title: "Test"), session("s3", title: "Docs")]
    let model = SessionRemovalViewModel(service: removal, record: sessions[0], projects: [], sessions: sessions,
                                        didRemove: { _ in }, finished: {})
    await model.load()
    let plan = try #require(model.plan)
    #expect(plan.removesWorktree && plan.sessions.map(\.id) == ["s1", "s2"] && plan.holders == ["Xcode (PID 7)"])
    #expect(model.promptMessage.contains("2 tasks use this folder"))
    await model.remove()
    #expect(model.completed)
    #expect(asked.commands == [RemoteCommand(op: "removal", task: "s1"),
                               RemoteCommand(op: "remove", task: "s1", args: ["sessions": ["s1", "s2"]])])

    // This Mac's list is behind that Mac's: what that Mac planned is what it is asked to remove.
    asked.commands = []
    let behind = SessionRemovalViewModel(service: removal, record: sessions[0], projects: [], sessions: [sessions[0]],
                                         didRemove: { _ in }, finished: {})
    await behind.load()
    await behind.remove()
    #expect(behind.completed)
    #expect(asked.commands.last == RemoteCommand(op: "remove", task: "s1", args: ["sessions": ["s1", "s2"]]))
}

// MARK: - The paired Macs' lists

@MainActor @Test func theStoreReadsEachMacThatAnswersAndFollowsItsEvents() async throws {
    let remote = FakeRemote()
    remote.set(peers: [RemotePeer(id: "ab", name: "Mac mini", reach: .online), RemotePeer(id: "cd", name: "Studio")])
    remote.set(sessions: [session("s1", title: "Build")],
               chats: [shell("t1", title: "One"), shell("t22", title: "Sub", subagentOf: "t1"), shell("t333", title: "Pane", worktree: "/w")],
               for: "ab")
    let store = RemotePeersStore()
    store.connect(remote)
    await store.settle()

    #expect(store.peers.map(\.id) == ["ab", "cd"])
    #expect(store.sessions["ab"]?.map(\.id) == ["s1"])
    // A subagent's thread and a pane's chat are not listed, as for this Mac's chats.
    #expect(store.visibleChats("ab").map(\.id) == ["t1"])
    // A Mac not answering is not read.
    #expect(!remote.calls.contains("sessions cd"))

    // It comes online: read.
    remote.set(sessions: [session("s2", title: "Test")], chats: [], for: "cd")
    store.receive(try event(#"{"type":"remote-peer","peer":"cd","reach":"online"}"#))
    await store.settle()
    #expect(store.peer("cd")?.reach == .online && store.sessions["cd"]?.map(\.id) == ["s2"])

    // What a Mac relays: a chat's shell is kept as it came, a removal removes it.
    store.receive(try event(#"{"type":"remote","peer":"ab","relayed":{"type":"chat-shell","shell":{"id":"t4","projectId":"p","title":"Four","createdAt":"2026-10-09T00:00:00.000Z"}}}"#))
    #expect(store.visibleChats("ab").map(\.id) == ["t4", "t1"])
    store.receive(try event(#"{"type":"remote","peer":"ab","relayed":{"type":"chat-removed","threadId":"t1"}}"#))
    #expect(store.visibleChats("ab").map(\.id) == ["t4"])

    // Its sessions changed: read again.
    let before = remote.calls.filter { $0 == "sessions ab" }.count
    store.receive(try event(#"{"type":"remote","peer":"ab","relayed":{"type":"tasks"}}"#))
    await store.settle()
    #expect(remote.calls.filter { $0 == "sessions ab" }.count == before + 1)

    // A Mac forgotten goes with its lists.
    remote.set(peers: [RemotePeer(id: "ab", name: "Mac mini", reach: .online)])
    store.receive(try event(#"{"type":"remote-peers"}"#))
    await store.settle()
    #expect(store.peers.map(\.id) == ["ab"] && store.sessions["cd"] == nil)

    // A Mac heard of before the list that names it: the list is read again.
    remote.set(peers: [RemotePeer(id: "ab", name: "Mac mini", reach: .online), RemotePeer(id: "gh", name: "New", reach: .online)])
    store.receive(try event(#"{"type":"remote-peer","peer":"gh","reach":"online"}"#))
    await store.settle()
    #expect(store.peer("gh")?.reach == .online)

    // Events of another kind are not the store's.
    #expect(!store.receive(try event(#"{"type":"tasks"}"#)))
    store.connect(nil)
    #expect(store.peers.isEmpty && store.sessions.isEmpty)
}

// MARK: - Settings → Remote

@MainActor @Test func settingsLooksForMacsNotAnsweringOnlyWhileItShows() async throws {
    let remote = FakeRemote()
    remote.set(peers: [RemotePeer(id: "ab", name: "Mac mini"), RemotePeer(id: "cd", name: "Studio", reach: .online)])
    let model = RemoteSettingsViewModel(makeBrowser: { nil }, name: { "This Mac" })
    model.connect(remote)
    #expect(remote.calls.isEmpty, "nothing is read before the section shows")

    model.setActive(true)
    try await waitUntil { remote.calls.contains("connect ab -") }
    // Only the Mac not answering, once.
    #expect(!remote.calls.contains { $0.hasPrefix("connect cd") })

    // Bonjour sees it at an address: tried there. It sees this Mac and an unpaired one too.
    model.seen([.init(id: "ab", name: "Mac mini", address: "mini.local:1"), .init(id: "self", name: "Me", address: "me.local:2"),
                .init(id: "ef", name: "Laptop", address: "laptop.local:3")])
    try await waitUntil { remote.calls.contains("connect ab mini.local:1") }
    #expect(model.nearby.map(\.id) == ["ef"])
    model.seen([.init(id: "ab", name: "Mac mini", address: "mini.local:1")])
    try await Task.sleep(for: .milliseconds(50))
    #expect(remote.calls.filter { $0 == "connect ab mini.local:1" }.count == 1, "the same sighting is not tried again")

    // Hidden: Bonjour stops, and a sighting does nothing.
    model.setActive(false)
    let calls = remote.calls.count
    model.seen([.init(id: "ab", name: "Mac mini", address: "other.local:1")])
    try await Task.sleep(for: .milliseconds(50))
    #expect(remote.calls.count == calls && model.nearby.isEmpty)
}

@MainActor @Test func settingsPairsWithACodeAndShowsWhyItFailed() async throws {
    let remote = FakeRemote()
    let model = RemoteSettingsViewModel(makeBrowser: { nil }, name: { "This Mac" })
    model.connect(remote)
    #expect(await model.pair(address: "mini.local:1", code: "12345") == false, "a code is six digits")
    #expect(await model.pair(address: "mini.local:1", code: "123 456") == false)
    #expect(model.pairError == "wrong code")

    remote.pairs(as: RemotePeer(id: "ab", name: "Mac mini", reach: .connecting))
    #expect(await model.pair(address: "mini.local:1", code: "123456"))
    #expect(model.peers.map(\.id) == ["ab"] && model.pairError == nil)

    // Pairing again with a Mac that answers: the pair's answer says nothing of that, so it stands.
    remote.set(peers: [RemotePeer(id: "ab", name: "Mac mini", reach: .online)])
    model.setActive(true)
    try await waitUntil { model.peers.first?.reach == .online }
    remote.pairs(as: RemotePeer(id: "ab", name: "Mac mini"))
    #expect(await model.pair(address: "mini.local:1", code: "123456"))
    #expect(model.peers.first?.reach == .online)
    model.setActive(false)

    await model.openPairing()
    #expect(model.pairingCode == "123456" && model.pairingCloses != nil && model.pairingLink == "cascade-pair://mac?token=scan")
    await model.closePairing()
    #expect(model.pairingCode == nil && model.pairingLink == nil && remote.calls.contains("close"))

    // A code that runs out goes by itself, whether or not the section shows it.
    remote.pairingLasts(0)
    await model.openPairing()
    try await waitUntil { model.pairingCode == nil }
}

@MainActor @Test func theMacIsKeptAwakeOnlyWhileOthersMayConnectAndThePersonAsked() async throws {
    let defaults = TestDefaults.store("RemoteKeepAwake")
    let awake = RemoteKeepAwake(defaults: defaults)
    let on = RemoteStatus(enabled: true, port: 1, fingerprint: "self")
    let off = RemoteStatus(enabled: false, port: nil, fingerprint: "self")
    awake.follow(on)
    #expect(!awake.isHeld && !macIsHeldAwake(), "off until asked for")

    let remote = FakeRemote()
    let model = RemoteSettingsViewModel(makeBrowser: { nil }, name: { "This Mac" }, defaults: defaults)
    model.onStatus = { awake.follow($0) }
    model.connect(remote)
    await model.setEnabled(true)
    #expect(model.enabled && !awake.isHeld)
    model.setKeepsAwake(true)
    #expect(awake.isHeld && macIsHeldAwake(), "macOS itself says the app holds it")
    #expect(RemoteSettingsViewModel(makeBrowser: { nil }, defaults: defaults).keepsAwake, "kept for the next launch")

    #expect(!awake.holdsScreen && !macIsHeldAwake(kIOPMAssertPreventUserIdleDisplaySleep), "the screen turns off until asked for too")
    model.setKeepsScreenOn(true)
    #expect(awake.holdsScreen && macIsHeldAwake(kIOPMAssertPreventUserIdleDisplaySleep))
    #expect(RemoteSettingsViewModel(makeBrowser: { nil }, defaults: defaults).keepsScreenOn)

    awake.follow(off)
    #expect(!awake.holdsScreen && !macIsHeldAwake(kIOPMAssertPreventUserIdleDisplaySleep))
    #expect(!awake.isHeld && !macIsHeldAwake(), "nobody can connect: it may sleep")
    awake.follow(on)
    #expect(awake.isHeld)
    awake.follow(nil)
    #expect(!awake.isHeld, "the backend is gone")
    awake.follow(on)
    model.setKeepsAwake(false)
    #expect(!awake.isHeld && !macIsHeldAwake() && !awake.holdsScreen, "the screen goes with it")
    model.retire()
}

/// Whether macOS lists this process as holding off sleep for paired devices.
@MainActor private func macIsHeldAwake(_ type: String = kIOPMAssertPreventUserIdleSystemSleep) -> Bool {
    var held: Unmanaged<CFDictionary>?
    guard IOPMCopyAssertionsByProcess(&held) == kIOReturnSuccess,
          let all = held?.takeRetainedValue() as? [NSNumber: [[String: Any]]] else { return false }
    return (all[NSNumber(value: getpid())] ?? []).contains {
        $0[kIOPMAssertionNameKey] as? String == RemoteKeepAwake.reason && $0[kIOPMAssertionTypeKey] as? String == type
    }
}

@MainActor private func waitUntil(_ condition: @escaping () -> Bool) async throws {
    for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

// MARK: - The chat screen

@MainActor private final class RemoteChatRuntime: ChatCoordinating {
    var made: [String] = []
    var performed: [ChatViewModel.Action] = []
    func makeChatModel(threadID: String) -> ChatViewModel? { nil }
    func performChatAction(_ action: ChatViewModel.Action, threadID: String) {}
    func makeRemoteChatModel(peer: String, threadID: String) -> ChatViewModel? {
        made.append("\(peer)/\(threadID)")
        let context = ChatPageContext(threadId: threadID, projectId: "p", cwd: "", projectName: "Mac mini", readOnly: true)
        return ChatViewModel(threadID: threadID, shell: nil, projectName: "Mac mini",
                             live: LiveChat(context: context, backend: ChatServiceBackend(service: { nil })))
    }
    func performRemoteChatAction(_ action: ChatViewModel.Action, peer: String) { performed.append(action) }
}

@MainActor @Test func aRemoteChatIsAScreenOfItsOwnAndGoesWithItsMac() throws {
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }))
    let runtime = RemoteChatRuntime()
    coordinator.chatRuntime = runtime

    coordinator.navigate(to: .remoteChat(peer: "ab", thread: "t1"))
    guard case .chatCoordinator(let screen) = coordinator.root else { Issue.record("no chat screen: \(coordinator.root)"); return }
    #expect(screen.destination == .remoteChat(peer: "ab", thread: "t1") && runtime.made == ["ab/t1"])
    #expect(screen.canPresent())

    // The same thread id on this Mac is another chat.
    coordinator.refreshRoot()
    #expect(coordinator.chatCoordinator === screen)

    // What it asks for goes to the remote handler, not this Mac's.
    let link = URL(string: "https://example.com")!
    screen.model.live.onEvent(.openLink(link))
    #expect(runtime.performed == [.openLink(link)])

    // Its Mac forgotten: the screen goes, and the window with it.
    coordinator.remoteChatRemoved(peer: "ab", thread: nil)
    #expect(screen.retired && coordinator.selection == .overview)
}

// MARK: - The chat of a session on another Mac

@MainActor private func soon(sourceLocation: SourceLocation = #_sourceLocation, _ what: () -> Bool) async throws {
    // Long, as the whole suite keeps the main thread busy for seconds at a time. What is stuck stays stuck.
    let until = ContinuousClock.now + .seconds(60)
    while !what(), .now < until { try await Task.sleep(for: .milliseconds(5)) }
    #expect(what(), sourceLocation: sourceLocation)
}

@MainActor @Test func whatAnAgentOnAnotherMacAsksIsAnsweredHere() async throws {
    let remote = FakeRemote(), asks = RemoteAsks(peer: "ab", session: "s1", service: remote)
    var shown: AgentPermissionPrompt?
    let lasting = AgentPrompt(kind: "approval", choices: [.init(id: "allow", role: "allow"), .init(id: "deny", role: "deny"),
                                                          .init(id: "allow-always", role: "allow", sessionOnly: true)])
    remote.asks([("p1", .init(tool: "Bash", detail: "git push", reason: "")), ("p2", .init(tool: "Bash", detail: "ls", reason: "", prompt: lasting)),
                 ("p3", .init(tool: "Bash", detail: "pwd", reason: ""))])
    // That Mac has an older Cascade.
    asks.askApart()
    asks.watch(PermissionWatcher(show: { shown = $0 }, movedToTerminal: {}))
    defer { asks.stop() }
    try await soon { shown?.id == "p1" }
    try await asks.answer("p1", "pass")
    #expect(remote.answers == [.init(task: "s1", id: "p1", reply: .init(choice: "pass"))], "left to the terminal there")
    remote.asks([("p1", .init(tool: "Bash", detail: "git push", reason: "")), ("p2", .init(tool: "Bash", detail: "ls", reason: "", prompt: lasting)),
                 ("p3", .init(tool: "Bash", detail: "pwd", reason: ""))])
    try await soon { shown?.id == "p1" }
    try await asks.answer("p1", "allow")
    try await soon { shown?.id == "p2" }
    try await asks.answer("p2", "allow-lasting")
    try await soon { shown?.id == "p3" }
    await #expect(throws: (any Error).self) { try await asks.answer("p3", "allow-lasting") }
    try await asks.reply("p3", .init(choice: "deny"))
    try await soon { shown == nil }
    #expect(Array(remote.answers.dropFirst()) == [.init(task: "s1", id: "p1", reply: .init(choice: "allow")), .init(task: "s1", id: "p2", reply: .init(choice: "allow-always")),
                               .init(task: "s1", id: "p3", reply: .init(choice: "deny"))])
}

/// They come with the conversation, and go from here once answered on any screen.
@MainActor @Test func whatAPairedMacsAgentAsksComesWithItsConversation() async throws {
    let remote = FakeRemote(), asks = RemoteAsks(peer: "ab", session: "s1", service: remote)
    var shown: AgentPermissionPrompt?
    let ask: JSONValue = [["id": "p1", "request": ["tool": "Bash", "detail": "git push", "reason": ""]]]
    asks.told(ask, revision: 5)
    asks.watch(PermissionWatcher(show: { shown = $0 }, movedToTerminal: {}))
    #expect(shown?.detail == "git push")
    asks.told(nil, revision: 5)
    #expect(shown?.id == "p1", "as they were")
    asks.told([], revision: 6)
    #expect(shown == nil)
    asks.told(ask, revision: 5)
    #expect(shown == nil, "read before the last")
    #expect(!remote.calls.contains { $0.hasPrefix("asks") })
}

@MainActor @Test func aDraftIsTheSameHereAndOnTheOtherMac() async throws {
    let remote = FakeRemote(), input = SessionInput()
    remote.draft = "written there"
    let draft = RemoteDraft(input: input, key: "synced", store: TestDefaults.store("remote-draft"), target: { .init(task: "s1", run: "r1", mode: .chat) }, exchange: { try await remote.sessionInput(peer: "ab", $0) })
    // That Mac has an older Cascade, which tells its draft to who asks for it.
    _ = draft.hear(nil)
    let following = Task { await draft.follow { "" } }
    defer { following.cancel() }
    try await soon { input.text == "written there" }
    input.text = "written there, and here"
    try await soon { remote.draft == "written there, and here" }
    remote.draft = "Now written there, and here"
    try await soon { input.text == "Now written there, and here" }
    // Sent here: it goes there too, and what is sent there goes here.
    input.text = ""
    try await soon { remote.draft.isEmpty }
    input.text = "next"
    try await soon { remote.draft == "next" }
    remote.draft = ""
    try await soon { input.text.isEmpty }
}

/// It comes with the conversation, and the last to write has it.
@MainActor @Test func aPairedMacsDraftComesWithItsConversation() async throws {
    let input = SessionInput(), there = SessionInput(), service = DictationService()
    there.text = "written there"
    service.resolve = { _ in there }
    let draft = RemoteDraft(input: input, key: "synced", store: TestDefaults.store("remote-draft-told"), target: { .init(task: "s1", run: "r1", mode: .chat) },
                            exchange: { try await service.read($0, client: "ab") })
    func told() -> JSONValue { ["text": .string(there.text), "n": .number(there.change)] }
    #expect(draft.hear(told()) && !draft.hear(told()))
    let following = Task { await draft.follow { "" } }
    defer { following.cancel() }
    try await soon { input.text == "written there" }
    // Another wrote there, which has not come here.
    there.text = "written by another"
    input.text = "written here"
    try await soon { there.text == "written here" }
    there.text = ""
    #expect(draft.hear(told()))
    try await soon { input.text.isEmpty }
}

/// The box here is empty as the message goes. Told ahead of it, that Mac would take the message for one sent already.
@MainActor @Test func aMessageToAPairedMacTakesTheDraftThereWithIt() async throws {
    let input = SessionInput(), there = SessionInput(), service = DictationService()
    service.resolve = { _ in there }
    var typed: [String] = []
    service.sendChat = { _, text, _, was in
        try await there.sendChat(text, was: was) { _ in
            try await Task.sleep(for: .milliseconds(100))
            typed.append(text)
        }
    }
    let draft = RemoteDraft(input: input, key: "synced", store: TestDefaults.store("remote-draft-sent"), target: { .init(task: "s1", run: "r1", mode: .chat) },
                            exchange: {
                                try await Task.sleep(for: .milliseconds(20))
                                return try await service.read($0, client: "ab")
                            })
    _ = draft.hear(["text": "", "n": .number(there.change)])
    let following = Task { await draft.follow { "" } }
    defer { following.cancel() }
    // At once, and after the box was seen to be empty.
    for (text, wait) in [("run the tests", 0), ("and push", 5), ("then rest", 60)] {
        input.text = text
        try await soon { there.text == text }
        input.text = ""
        try await Task.sleep(for: .milliseconds(wait))
        let sending = Task { try await draft.send(text) { try await service.send(.init(target: $0, text: text, files: nil, id: UUID(), was: $1), client: "ab") } }
        try await Task.sleep(for: .milliseconds(50))
        // Written while it goes: that is the next one, and stays.
        input.text = "next"
        try await sending.value
        #expect(typed.last == text)
        try await soon { there.text == "next" }
        #expect(input.text == "next")
    }
    #expect(typed == ["run the tests", "and push", "then rest"])
}

@Test func aChatOnAnotherMacTakesAnAnswerAndNothingElseThatWay() async throws {
    let remote = FakeRemote(), chat = RemoteChatAnswers(chat: remote.chat(peer: "ab"), peer: "ab", service: remote)
    _ = try await chat.rpc("orchestration.dispatchCommand", params: ["command": ["type": "thread.approval.respond", "threadId": "t1", "requestId": "r1",
                                                                                 "lifecycleGeneration": "g2", "decision": "accept"]])
    _ = try await chat.rpc("orchestration.dispatchCommand", params: ["command": ["type": "thread.turn.start", "threadId": "t1"]])
    #expect(remote.answers == [.init(id: "r1", thread: "t1", generation: "g2", decision: "accept")])
    #expect(remote.calls == ["chat ab orchestration.dispatchCommand"], "the other Mac refuses that one itself")
}

/// The box's draft outlives the app, and what was done with it on the other Mac meanwhile is known when the two meet again.
@MainActor @Test(arguments: [("next step", "next step"), ("", ""), ("run tests", "run tests")])
func aDraftSentOnTheOtherMacDoesNotComeBack(there: String, both: String) async throws {
    let store = TestDefaults.store("remote-draft-kept-\(there.prefix(1))"), remote = FakeRemote()
    func open(_ run: String, _ page: String) -> (SessionInput, Task<Void, Never>) {
        let input = SessionInput()
        let draft = RemoteDraft(input: input, key: "synced", store: store, target: { .init(task: "s1", run: run, mode: .chat) },
                                exchange: { try await remote.sessionInput(peer: "ab", $0) })
        _ = draft.hear(nil)
        return (input, Task { await draft.follow { page } })
    }
    let (_, first) = open("r1", "run tests")
    try await soon { remote.draft == "run tests" && store.stringArray(forKey: "synced") == ["run tests"] }
    first.cancel()
    remote.draft = there
    let (input, second) = open("r1", "run tests")
    defer { second.cancel() }
    // The box begins empty: what both have is kept once the two have met.
    try await soon { input.text == both && store.stringArray(forKey: "synced") == (both.isEmpty ? nil : [both]) }
    #expect(remote.draft == there)
    // And it is still shared.
    input.text = both + "!"
    try await soon { remote.draft == both + "!" }
}

/// Remote Access is a tab of this Mac's alone: offered where that Mac says its screen may be watched, it asks for no tab of the
/// session's, and going to one of those leaves it.
@MainActor @Test func aPairedMacsScreenIsATabHereAlone() async throws {
    let model = RemoteTerminalModel(peer: "ab", session: session("s1", title: "Build"), macName: "Mac mini",
                                    terminal: TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true))
    defer { model.retire() }
    model.browserRead = { _ in throw CancellationError() }
    var state = RemoteSessionStatus(live: true)
    state.hasTabs = true
    state.tabs = [.init(id: "one", title: "One", kind: "page")]
    model.agentState = { state }
    model.setPaneShown(true)
    model.browser.select("one")
    #expect(!model.offersDesktop, "an older Mac does not say")
    model.showDesktop()
    #expect(!model.showsDesktop)
    state.desktop = true
    model.showDesktop()
    #expect(model.showsDesktop && model.kind == nil && model.desktop.tab == DesktopShare.tab && model.browser.tab == "one")
    model.desktop.forgetTab()
    #expect(model.desktop.tab == DesktopShare.tab, "it never asks for another")
    model.showKind(.web)
    #expect(!model.showsDesktop && model.kind == .web && model.browser.tab == "one")
}

/// The screen stands in the viewer's room as large as it fits, and a click on it is at the same place of the screen; one on
/// the bars is nowhere.
@MainActor @Test func aPlaceOnAPairedMacsScreenIsWhereItIsShown() {
    let room = CGSize(width: 400, height: 400), display = CGRect(x: 1512, y: 0, width: 1600, height: 900)
    let shown = DesktopShare.fitted(CGSize(width: 3200, height: 1800), in: room)
    #expect(shown == CGRect(x: 0, y: 87.5, width: 400, height: 225))
    #expect(DesktopShare.place(x: 0.5, y: 0.5, room: room, shown: shown, display: display) == CGPoint(x: 2312, y: 450))
    #expect(DesktopShare.place(x: 0, y: 87.5 / 400, room: room, shown: shown, display: display) == CGPoint(x: 1512, y: 0))
    #expect(DesktopShare.place(x: 0.5, y: 0.1, room: room, shown: shown, display: display) == nil)
}
