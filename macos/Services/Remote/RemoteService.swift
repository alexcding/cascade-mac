import Foundation

/// This Mac's listener for other Macs, as `GET /api/remote` reports it.
struct RemoteStatus: Decodable, Equatable, Sendable {
    var enabled: Bool
    var port: Int?
    /// The certificate's SHA-256: what a paired Mac pins, and the `id` this Mac advertises.
    var fingerprint: String?
}

/// A Mac paired with this one, which may read its sessions (host side).
struct RemoteClient: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    var label: String
    var createdAt: String
    var lastSeenAt: String?
    /// What its place in iCloud is named for: the invitation it was let in by, else its own id.
    var place: String?
    /// It is told when an agent finishes or asks, as it or Settings → Notifications last said. Absent from an older backend.
    var notified: Bool?
}

/// A Mac this one paired with, whose sessions it shows (client side).
struct RemotePeer: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    var name: String
    var addresses: [String]
    var reach: Reach = .offline

    enum Reach: String, Decodable, Sendable {
        case connecting, online, offline, revoked, changed
    }

    private enum CodingKeys: String, CodingKey { case id, name, addresses, reach }

    init(id: String, name: String, addresses: [String] = [], reach: Reach = .offline) {
        self.id = id; self.name = name; self.addresses = addresses; self.reach = reach
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        addresses = try container.decodeIfPresent([String].self, forKey: .addresses) ?? []
        // A state this build does not know reads as offline.
        reach = (try? container.decodeIfPresent(Reach.self, forKey: .reach)) ?? .offline
    }
}

/// An invitation not used yet, and the name of the device asking to be let in with it, if one is.
struct RemoteInvitationState: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let expires: Int
    var asking: String?
    /// Which device that is, sent back with the answer: another may have taken its place meanwhile.
    var asker: String?
}

/// An invitation just made, for the app to share.
struct RemoteInvitationMade: Decodable, Equatable, Sendable {
    let id: String
    let token: String
    let expires: Int
}

/// The pairing window this Mac has open for another to pair in.
struct RemotePairingWindow: Decodable, Equatable, Sendable {
    var open: Bool
    var attemptsLeft: Int
    var seconds: Int
}

struct RemotePairingCode: Decodable, Equatable, Sendable {
    let code: String
    let seconds: Int
    /// What the QR code beside it says.
    var link: String?
}

/// The remote routes of this Mac's own backend. A fake implements it in tests.
protocol RemoteServing: Sendable {
    func status() async throws -> RemoteStatus
    func setEnabled(_ enabled: Bool) async throws -> RemoteStatus
    /// Opens a way in for the paired device that made `offer`, and answers where.
    func tunnel(_ offer: RemoteOffer) async throws -> RemoteAnswer
    /// Connect from anywhere: off, every device connected from another network is let go.
    func allowTunnels(_ allowed: Bool) async throws
    /// Invitations for people with another Apple Account (`RemoteMeeting.invite`), whose device this Mac asks
    /// about before letting it in.
    func invitations() async throws -> [RemoteInvitationState]
    func makeInvitation() async throws -> RemoteInvitationMade
    func answer(invitation id: String, asker: String, allow: Bool) async throws
    func cancel(invitation id: String) async throws
    func clients() async throws -> [RemoteClient]
    func revoke(client id: String) async throws
    /// Whether a paired device is told when an agent finishes or asks: the same that its own switch sets.
    func notify(client id: String, wanted: Bool) async throws
    func openPairing(name: String?) async throws -> RemotePairingCode
    func pairingWindow() async throws -> RemotePairingWindow
    func closePairing() async throws
    func peers() async throws -> [RemotePeer]
    /// Pairs with the Mac at `address` showing `code`; it lists this Mac as `label`.
    func pair(address: String, code: String, label: String?) async throws -> RemotePeer
    func forget(peer id: String) async throws
    /// Tries a paired Mac again, at `address` first when Bonjour sees it there.
    func connect(peer id: String, address: String?) async throws
    func sessions(peer id: String) async throws -> [WorkspaceSession]
    /// The paired Mac's projects, name and icon only: its sessions are listed under them.
    func projects(peer id: String) async throws -> [RemoteProject]
    /// Each of the paired Mac's sessions' agent states, as its app draws them; an older Cascade
    /// there does not serve them, and the read fails.
    func sessionStatus(peer id: String) async throws -> [String: RemoteSessionStatus]
    func browserFrame(peer id: String, _ request: RemoteBrowserRequest) async throws -> RemoteBrowserFrame
    /// A paired Mac's session's conversation, named by the session; with `thread`, as the chat
    /// page's read-only thread (`{revision, snapshot}`).
    func sessionTranscript(peer id: String, session: String, since: String?, wait: Int?) async throws -> AgentTranscript
    func sessionTranscriptThread(peer id: String, session: String, threadID: String, since: String?, part: ChatPart) async throws -> JSONValue
    /// The same as this Mac's screen has it, kept with that Mac's and in a file here (`GET /api/session-chat`): `sessionTranscriptThread` is
    /// for a Mac whose Cascade is older, which answers `BackendError.operation("Not found")`.
    func sessionChat(peer id: String, session: String, since: String?, older: Bool, wait: Int) async throws -> JSONValue
    /// What is in one of its steps, for which the thread has a short row, `{status, data}`.
    func sessionStep(peer id: String, session: String, step: String) async throws -> JSONValue
    /// What a session's agent there asks, held up to `wait` seconds until it is not `since`.
    func sessionAsks(peer id: String, session: String, since: String?, wait: Int) async throws -> RemoteAsked
    /// The person's answer to it, or to what a chat there asks.
    func answer(peer id: String, _ answer: RemoteReply) async throws
    /// The draft in the session's message box there, read or edited, and what it is then.
    func sessionInput(peer id: String, _ request: InputRequest) async throws -> String
    /// A message for the session's agent there, which that Mac types, once for its `id`.
    func sendChat(peer id: String, _ chat: DictationService.ChatSend) async throws
    /// `{commands}` for the session's agent there, or with `files` the files there that match, `{entries}`.
    func completions(peer id: String, session: String, files: String?) async throws -> JSONValue
    /// Asks a paired Mac to do something with a session or project there (`RemoteCommand`): done
    /// at once (a rename), or handed to its app, whose answer comes as `session-command-done`.
    func command(peer id: String, _ command: RemoteCommand) async throws -> RemoteCommandAccepted
    /// Hands a session of this Mac's over to a project of the paired Mac's (`remote/handover.rs`): `{task, branch, warning?}`,
    /// the session made there, which its app has yet to start.
    func handOver(peer id: String, task: String, project: String) async throws -> JSONValue
    /// This app's answer to a paired Mac's command, by its key.
    func commandResult(key: String, ok: Bool, error: String?, data: JSONValue?) async throws
    /// Tells the backend this Mac's sessions' agent states, for paired Macs' sidebars.
    func setSessionStatus(_ report: RemoteSessionReport) async throws
    /// What is in a session's message box here, for every screen that shows it; nil once it has none.
    func setSessionDraft(_ draft: SharedDraft?, task: String) async throws
    /// Opens a connection to the paired Mac's session terminals and answers the local socket the
    /// app's terminal client connects to, once, as to its own daemon (`TerminalSession.remote`).
    func openTerminal(peer id: String) async throws -> String
    /// The simulator a session there has open, as it moves, and touched from here.
    @MainActor func simulator(peer id: String, session: String) -> RemoteLine
    /// Tells the backend where this app's terminal daemon listens, for paired Macs' terminals.
    func setTerminalDaemon(socket: String) async throws
    /// The paired Mac's chat engine, through this Mac's backend; the other Mac answers only reads.
    func chat(peer id: String) -> any ChatServing
}

extension RemoteServing {
    func handOver(peer id: String, task: String, project: String) async throws -> JSONValue {
        throw BackendError.operation(String(localized: "Sessions cannot be handed over here."))
    }
}

struct APIRemoteService: RemoteServing {
    let api: APIClient

    private struct OK: Decodable, Sendable {}
    private struct Empty: Encodable, Sendable {}

    func status() async throws -> RemoteStatus { try await api.get(Routes.REMOTE) }
    func setEnabled(_ enabled: Bool) async throws -> RemoteStatus {
        try await api.request(enabled ? Routes.REMOTE_ENABLE : Routes.REMOTE_DISABLE, method: "POST", body: Empty())
    }
    func allowTunnels(_ allowed: Bool) async throws {
        let _: OK = try await api.request(Routes.REMOTE_TUNNELS, method: "POST", body: ["allowed": allowed])
    }
    func tunnel(_ offer: RemoteOffer) async throws -> RemoteAnswer {
        try await api.request(Routes.REMOTE_TUNNEL, method: "POST", body: offer, timeout: 20)
    }
    func invitations() async throws -> [RemoteInvitationState] { try await api.get(Routes.REMOTE_INVITATIONS) }
    func makeInvitation() async throws -> RemoteInvitationMade {
        try await api.request(Routes.REMOTE_INVITATIONS, method: "POST", body: Empty())
    }
    func answer(invitation id: String, asker: String, allow: Bool) async throws {
        struct Body: Encodable { let allow: Bool, asker: String }
        let _: OK = try await api.request(Routes.remoteInvitation(id), method: "POST", body: Body(allow: allow, asker: asker))
    }
    func cancel(invitation id: String) async throws {
        let _: OK = try await api.request(Routes.remoteInvitation(id), method: "DELETE", body: Empty())
    }
    func clients() async throws -> [RemoteClient] { try await api.get(Routes.REMOTE_CLIENTS) }
    func revoke(client id: String) async throws {
        let _: OK = try await api.request(Routes.remoteClient(id), method: "DELETE", body: Empty())
    }
    func notify(client id: String, wanted: Bool) async throws {
        let _: OK = try await api.request(Routes.remoteClientNotifications(id), method: "POST", body: ["wanted": wanted])
    }
    func openPairing(name: String?) async throws -> RemotePairingCode {
        try await api.request(Routes.REMOTE_PAIRING, method: "POST", body: name.map { ["name": $0] } ?? [:])
    }
    func pairingWindow() async throws -> RemotePairingWindow { try await api.get(Routes.REMOTE_PAIRING) }
    func closePairing() async throws {
        let _: OK = try await api.request(Routes.REMOTE_PAIRING, method: "DELETE", body: Empty())
    }
    func peers() async throws -> [RemotePeer] { try await api.get(Routes.REMOTE_PEERS) }
    func pair(address: String, code: String, label: String?) async throws -> RemotePeer {
        var body = ["address": address, "code": code]
        if let label { body["label"] = label }
        // Pairing waits on the other Mac: up to half a minute for the exchange.
        return try await api.request(Routes.REMOTE_PEERS_PAIR, method: "POST", body: body, timeout: 45)
    }
    func forget(peer id: String) async throws {
        let _: OK = try await api.request(Routes.remotePeer(id), method: "DELETE", body: Empty())
    }
    func connect(peer id: String, address: String?) async throws {
        let _: OK = try await api.request(Routes.remotePeerConnect(id), method: "POST", body: address.map { ["address": $0] } ?? [:])
    }
    func sessions(peer id: String) async throws -> [WorkspaceSession] {
        try await api.get(Routes.remotePeerTasks(id), timeout: 20)
    }
    func projects(peer id: String) async throws -> [RemoteProject] {
        try await api.get(Routes.remotePeerProjects(id), timeout: 20)
    }
    func sessionStatus(peer id: String) async throws -> [String: RemoteSessionStatus] {
        try await api.get(Routes.remotePeerSessionStatus(id), timeout: 20)
    }
    func browserFrame(peer id: String, _ request: RemoteBrowserRequest) async throws -> RemoteBrowserFrame {
        do {
            return try await api.request(Routes.remotePeerSessionBrowser(id), method: "POST", body: request, timeout: 25)
        } catch BackendError.operation("Not found") {
            throw BackendError.operation(String(localized: "Update Cascade on the Mac to stream a browser tab."))
        }
    }
    func sessionTranscript(peer id: String, session: String, since: String?, wait: Int?) async throws -> AgentTranscript {
        var query = ["task": session]
        if let since {
            query["since"] = since
            // The other Mac answers as soon as there is something newer.
            if let wait { query["wait"] = String(wait) }
        }
        return try await api.get(APIClient.query(Routes.remotePeerSessionTranscript(id), query), timeout: 20)
    }
    func sessionTranscriptThread(peer id: String, session: String, threadID: String, since: String?, part: ChatPart) async throws -> JSONValue {
        var query = ["task": session, "format": "thread", "threadId": threadID, "brief": "true"].merging(part.query) { $1 }
        if let since { query["since"] = since }
        return try await api.get(APIClient.query(Routes.remotePeerSessionTranscript(id), query), timeout: 20)
    }
    func sessionChat(peer id: String, session: String, since: String?, older: Bool, wait: Int) async throws -> JSONValue {
        var query = ["task": session, "older": older ? "true" : "false", "wait": String(wait)]
        query["since"] = since
        return try await api.get(APIClient.query(Routes.remotePeerSessionChat(id), query), timeout: 20)
    }
    func sessionStep(peer id: String, session: String, step: String) async throws -> JSONValue {
        try await api.get(APIClient.query(Routes.remotePeerSessionStep(id), ["task": session, "step": step]), timeout: 20)
    }
    func sessionAsks(peer id: String, session: String, since: String?, wait: Int) async throws -> RemoteAsked {
        var query = ["task": session]
        if let since { query["since"] = since; query["wait"] = String(wait) }
        return try await api.get(APIClient.query(Routes.remotePeerSessionAsks(id), query), timeout: 20)
    }
    func answer(peer id: String, _ answer: RemoteReply) async throws {
        let _: Bool = try await api.request(Routes.remotePeerSessionAnswer(id), method: "POST", body: answer, timeout: 20)
    }
    func sessionInput(peer id: String, _ request: InputRequest) async throws -> String {
        struct Draft: Decodable, Sendable { let text: String }
        let draft: Draft = try await api.request(Routes.remotePeerSessionInput(id), method: "POST", body: request, timeout: 20)
        return draft.text
    }
    func sendChat(peer id: String, _ chat: DictationService.ChatSend) async throws {
        // Asked again for half a minute by the backend while that Mac does not answer.
        let _: Bool = try await api.request(Routes.remotePeerSessionSend(id), method: "POST", body: chat, timeout: 60)
    }
    func completions(peer id: String, session: String, files: String?) async throws -> JSONValue {
        var query = ["task": session]
        if let files { query["files"] = files }
        return try await api.get(APIClient.query(Routes.remotePeerSessionCompletions(id), query), timeout: 20)
    }
    func command(peer id: String, _ command: RemoteCommand) async throws -> RemoteCommandAccepted {
        try await api.request(Routes.remotePeerSessionCommand(id), method: "POST", body: command, timeout: 20)
    }
    func handOver(peer id: String, task: String, project: String) async throws -> JSONValue {
        struct Body: Encodable, Sendable { let task: String; let project: String }
        // As long as the work takes to bundle and send, and that Mac to take it in.
        return try await api.request(Routes.remotePeerHandover(id), method: "POST", body: Body(task: task, project: project), timeout: 30 * 60)
    }
    func commandResult(key: String, ok: Bool, error: String?, data: JSONValue?) async throws {
        struct Body: Encodable, Sendable { let key: String; let ok: Bool; let error: String?; let data: JSONValue? }
        let _: OK = try await api.request(Routes.REMOTE_COMMAND_RESULT, method: "POST", body: Body(key: key, ok: ok, error: error, data: data))
    }
    func setSessionDraft(_ draft: SharedDraft?, task: String) async throws {
        struct Written: Encodable, Sendable {
            let task: String, draft: SharedDraft?
            enum CodingKeys: CodingKey { case task, draft }
            func encode(to encoder: any Encoder) throws {
                var fields = encoder.container(keyedBy: CodingKeys.self)
                try fields.encode(task, forKey: .task)
                try fields.encode(draft, forKey: .draft)
            }
        }
        let _: OK = try await api.request(Routes.REMOTE_SESSION_DRAFT, method: "POST", body: Written(task: task, draft: draft))
    }
    func setSessionStatus(_ report: RemoteSessionReport) async throws {
        let _: OK = try await api.request(Routes.REMOTE_SESSION_STATUS, method: "POST", body: report)
    }
    func openTerminal(peer id: String) async throws -> String {
        struct Opened: Decodable, Sendable { let socket: String }
        let opened: Opened = try await api.request(Routes.remotePeerTerminal(id), method: "POST", body: Empty(), timeout: 30)
        return opened.socket
    }
    @MainActor func simulator(peer id: String, session: String) -> RemoteLine {
        RemoteLine(opening: { [api] in
            try await api.request(Routes.remotePeerLive(id), method: "POST", body: ["task": session], timeout: 30)
        })
    }
    func setTerminalDaemon(socket: String) async throws {
        let _: OK = try await api.request(Routes.REMOTE_TERMINAL_DAEMON, method: "POST", body: ["socket": socket])
    }
    func chat(peer id: String) -> any ChatServing { APIChatService(api: api, path: Routes.remotePeerChatRPC(id)) }
}

/// What a paired Mac is asked to do with a session (`task`) or in a project there: `rename`
/// (args `name`), `start`, `removal` (what removing would lose), `remove`, `fork`, `create`.
struct RemoteCommand: Encodable, Sendable, Equatable {
    var op: String
    var task: String?
    var project: String?
    var args: [String: JSONValue] = [:]
}

/// New Task on a paired Mac's project: a session there on a new branch, its agent started there
/// with the first message, if one is given.
struct RemoteNewTask: Equatable, Sendable {
    var branch: String
    var agent: SessionAgent
    var prompt: String
}

/// A paired Mac's answer to a command: done, or handed to its app under `key`.
struct RemoteCommandAccepted: Decodable, Sendable {
    var done: Bool?
    var key: String?
}

/// Only local row IDs cross the wire, in the order the desktop already resolved.
struct RemoteSessionReport: Encodable, Equatable, Sendable {
    struct Group: Encodable, Equatable, Sendable {
        let folder: String?
        let items: [String]
    }
    let sessions: [String: RemoteSessionStatus]
    let sidebar: [Group]
}

/// A session's agent state as its Mac's app draws it: its terminal running, its agent working,
/// or waiting for an answer.
struct RemoteSessionStatus: Codable, Equatable, Sendable {
    var live = false
    var busy = false
    var needsInput = false
    /// An unseen completed turn on the host. Older hosts omit it.
    var done: Bool?
    var completionID: String?
    var completionStartedAt: Double?
    /// It may be showing a prompt in its terminal, which typed keys would answer
    /// (`AgentTurnTracker.mayBeAsking`): unlike `needsInput`, still so once it was seen there.
    /// Absent from an older Mac.
    var asking: Bool?
    /// Known to be at its prompt, as its hooks said.
    var idle = false
    var cli: String?
    /// The agent's conversation, and the terminal it runs in: the host reads the session's
    /// transcript by them (`listener::session_transcript`).
    var conversation: String?
    var runID: String?
    /// Foreground group recorded when Cascade launched this agent. Absent on older hosts.
    var agentPGID: Int32?
    /// The app can check the live terminal screen before a mobile chat write.
    var promptCheck: Bool?
    /// What it asks, or last said, empty when that is nothing yet; and when it was last active, or since when
    /// it works, in whole seconds. Both absent from an older Mac.
    var said: String?
    var active: Double?
    /// While it works, since when without a stop. Absent from an older Mac.
    var since: Double?
    /// Whether its panel has a tab a paired device may open (`BrowserViewport.shared`). Absent from an older Mac.
    var hasTabs: Bool?
    /// Those tabs, in the panel's order; empty when they have no name yet.
    var tabs: [RemoteBrowserFrame.Tab]?
    /// What a paired Mac may open there as a tab (`AppViewModel.tabKinds`): `page`, or a tool's name. Absent from an
    /// older Mac, whose tabs are only looked at.
    var opens: [String]?
    /// Its Mac's whole screen may be watched and worked from here (Remote Access, `DesktopShare`). Absent from an older Mac.
    var desktop: Bool?
    var workingSince: Date? { since.map { Date(timeIntervalSince1970: $0) } }
    var lastActive: Date? { active.map { Date(timeIntervalSince1970: $0) } }

    enum CodingKeys: String, CodingKey { case live, busy, needsInput, done, completionID = "completionId", completionStartedAt, asking, idle, cli, conversation, runID = "runId", agentPGID = "agentPgid", promptCheck, said, active, since, hasTabs, tabs, opens, desktop }
}

/// A paired Mac's project, as it shows one to this Mac: no path, repository or Jira.
struct RemoteProject: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    var icon: String?
    /// Its GitHub repository, `owner/repo`; nil from an older Cascade. A session handed over goes to a project with its own.
    var repo: String?
}

/// A paired Mac a session may be handed over to, with its projects of the session's repository.
struct HandoverTarget: Equatable, Sendable {
    let peer: String
    let macName: String
    let projects: [RemoteProject]
}

/// Where a remote session's terminal is reached (`TerminalSession.remote`): the Mac's name, for
/// what the terminal says, and a fresh relayed socket for each connect.
struct RemoteTerminalSource: Sendable {
    let name: String
    let socket: @Sendable () async throws -> String
}
