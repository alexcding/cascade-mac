import Foundation

struct PairedMac: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let address: String
    let token: String
    /// Where its owner's invitation has this device meet it in iCloud; nil for a Mac of one's own.
    var place: RemotePlace?
}

extension PairedMac {
    var met: RemotePlace { place ?? .own(id) }
}

struct SidebarGroup: Codable, Equatable, Sendable {
    let folder: String?
    let items: [String]
}

struct SessionReport: Decodable, Sendable {
    let states: [String: SessionState]
    var sidebar: [SidebarGroup]?
}

struct SessionSnapshot: Decodable, Equatable, Sendable {
    struct Project: Codable, Equatable, Sendable {
        let id: String
        let name: String
    }

    let projects: [Project]
    let tasks: [Session]
    let states: [String: SessionState]
    var sidebar: [SidebarGroup]?
}

struct Session: Codable, Identifiable, Hashable, Sendable {
    let id: String
    let projectId: String
    let name: String
    let title: String
    let branch: String
    let worktree: String
    let cli: String
    var chatID: String?

    var handoffTargets: [SessionAgent] {
        guard chatID == nil, let current = SessionAgent(rawValue: cli), current != .shell else { return [] }
        return SessionAgent.allCases.filter { $0 != .shell && $0 != current }
    }

    var label: String {
        [name, (worktree as NSString).lastPathComponent, title, id]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? id
    }
}

struct SessionState: Decodable, Equatable, Sendable {
    let live: Bool
    let busy: Bool
    let needsInput: Bool
    let runId: String?
    let said: String?
    let active: Double?
    var cli: String?
    var done: Bool?
    var completionId: String?
    var completionStartedAt: Double?
    /// Whether the Mac has a tab open for it. Nil from an older Mac, which does not say.
    var hasTabs: Bool?
    /// Those tabs in the Mac's order; none when it does not name them.
    var tabs: [RemoteBrowserFrame.Tab]?

    var status: String {
        if !live { return "Stopped" }
        if needsInput { return "Needs input" }
        return busy ? "Working" : "Running"
    }

    var terminal: String? {
        guard live, let runId, !runId.isEmpty else { return nil }
        return runId
    }
}

struct Transcript: Codable, Sendable {
    let revision: String
    /// Absent on an unchanged revision. An empty string clears the displayed thread.
    let snapshot: String?
    var latestTurn: ChatSummary.Turn?
    /// The turn it starts at, and whether the Mac has more before it. An older Mac sends all of it and says neither.
    var from: String?
    var earlier: Bool?
    /// What its agent waits on an answer to, the oldest first, as of the same revision. Nil from an older Mac.
    var asks: [AgentAsk]?
    /// The same of a chat, as its thread tells of it (`ChatRequest`).
    var requests: JSONValue?
    /// What is written in its message box, told with each answer. Nil from an older Mac.
    var draft: SharedDraft?

    var waiting: [AgentAsk] {
        if let asks { return asks }
        guard let requests else { return [] }
        return ChatRequest.waiting(in: requests["activities"]?.array ?? [], settled: requests["pendingInteractions"]?.array).map(AgentAsk.init)
    }
}

/// What a task's agent asks, as its Mac's own card has it.
struct AgentAsk: Codable, Equatable, Sendable, Identifiable {
    /// The answer names it, so that one given late answers nothing asked since.
    let id: String
    let request: AgentPermissionPrompt.Details
    /// A chat's, which takes its answers in its own terms.
    var chat: ChatRequest?

    private enum CodingKeys: String, CodingKey { case id, request }

    init(id: String, request: AgentPermissionPrompt.Details) { self.id = id; self.request = request }
    init(_ chat: ChatRequest) {
        let prompt = chat.prompt
        id = chat.id
        request = .init(tool: prompt.tool, kind: prompt.kind, detail: prompt.detail, reason: prompt.reason, old: prompt.old, new: prompt.new,
                        truncated: prompt.truncated, prompt: prompt.prompt)
        self.chat = chat
    }

    /// This asking of it: one whose answer did not get through is asked again.
    var asking: String { "\(id):\(chat?.generation ?? ""):\(chat?.refusals.count ?? 0)" }
    /// Why the answer before did not get through.
    var refusal: String? { chat?.refusals.last.flatMap { $0.isEmpty ? nil : $0 } }

    var kind: String { request.prompt?.kind ?? "approval" }
    var questions: [AgentPrompt.Question] { kind == "question" ? request.prompt?.questions ?? [] : [] }
    /// Shown whole, it may be allowed.
    var whole: Bool { request.truncated == false }
    /// The allow that lasts for this session alone. One that keeps a rule for later is given on the Mac.
    var lasting: AgentPrompt.Choice? {
        guard kind == "approval" else { return nil }
        return request.prompt?.choices.first { $0.allows && $0.sessionOnly == true }
    }
    /// What is asked for: a plan's text, a change's two sides, else the command or the file.
    var shown: String {
        if let plan = request.prompt?.plan { return plan }
        let sides = [request.old.map { Self.marked($0, "-") }, request.new.map { Self.marked($0, "+") }].compactMap(\.self)
        return ([request.detail] + sides).filter { !$0.isEmpty }.joined(separator: "\n")
    }
    private static func marked(_ text: String, _ mark: String) -> String {
        text.isEmpty ? "" : text.split(separator: "\n", omittingEmptySubsequences: false).map { "\(mark) \($0)" }.joined(separator: "\n")
    }
}

struct AgentAnswer: Encodable, Equatable, Sendable {
    var task: String?
    let id: String
    var reply: AgentPromptReply?
    /// A chat's, with a decision for an approval or answers for its questions.
    var thread: String?
    var generation: String?
    var decision: String?
    var answers: [String: JSONValue]?

    init(to ask: AgentAsk, in session: Session, _ reply: AgentPromptReply) {
        id = ask.id
        guard let thread = session.chatID, let chat = ask.chat else {
            task = session.id
            self.reply = reply
            return
        }
        self.thread = thread
        generation = chat.generation
        if ask.kind == "question" {
            // None declines them.
            answers = reply.choice == "answer" ? chat.answers(reply.answers ?? [:]) : [:]
        } else {
            decision = switch reply.choice { case "allow": "accept"; case "allow-always": "acceptForSession"; default: "decline" }
        }
    }
}

extension Date {
    /// A time as a Mac writes it, with fractions of a second or none.
    init?(mac text: String) {
        guard let date = (try? Date(text, strategy: .iso8601.time(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601)) else { return nil }
        self = date
    }
}

struct ChatSummary: Decodable, Sendable {
    let id: String
    let projectId: String
    let title: String
    let workingDirectory: String?
    let parentThreadId: String?
    let worktreePath: String?
    let updatedAt: String?

    struct Turn: Codable, Sendable {
        let state: String?
        var turnId: String?
        var assistantMessageId: String?
        var completedAt: String?
    }
    struct Runtime: Decodable, Sendable { let status: String? }
    struct ModelSelection: Decodable, Sendable { let provider: String? }
    var modelSelection: ModelSelection?
    var latestTurn: Turn?
    var session: Runtime?
    var hasPendingApprovals: Bool?
    var hasPendingUserInput: Bool?

    var state: SessionState {
        let busy = latestTurn?.state == "running" || session?.status == "running" || session?.status == "starting"
        return SessionState(live: true, busy: busy, needsInput: hasPendingApprovals == true || hasPendingUserInput == true,
                            runId: nil, said: nil, active: updatedAt.flatMap(Date.init(mac:))?.timeIntervalSince1970,
                            cli: SessionAgent(provider: modelSelection?.provider)?.rawValue)
    }

    func listedSession(usingMacSidebar: Bool) -> Session? {
        // Only the Mac knows whether a worktree still belongs to a session.
        guard (parentThreadId ?? "").isEmpty, usingMacSidebar || (worktreePath ?? "").isEmpty else { return nil }
        return Session(id: "chat:\(id)", projectId: projectId, name: title.isEmpty ? "Untitled chat" : title,
                       title: title, branch: "", worktree: workingDirectory ?? "", cli: "", chatID: id)
    }
}

struct SessionCommand: Encodable, Sendable {
    enum Operation: String, Encodable {
        case rename, removal, remove, fork, handoff, create, folders, detect
        case interrupt, createProject = "create-project", switchModel = "switch-model"
    }
    struct Arguments: Encodable, Sendable {
        var name: String?
        var branch: String?
        var cli: String?
        var from: String?
        var prompt: String?
        var sessions: [String]?
        var path: String?
        var workspace: String?
        var repo: String?
        var ide: String?
        var initGit: Bool?
        var createFolder: Bool?
        var runId: String?
        var model: String?
        var effort: String?
    }

    let op: Operation
    var task: String?
    var project: String?
    var args = Arguments()
}

struct CommandReply: Decodable, Sendable {
    var task: String?
    var warning: String?
    var sessions: [String]?
    var removesWorktree: Bool?
    var holders: [String]?
    var paneChats: Int?
    var path: String?
    var parent: String?
    var home: String?
    var folders: [String]?
    var repo: String?
    var ide: String?
    var git: Bool?
}

/// The same choices as the Mac's SessionAgent. The host owns launch behavior.
enum SessionAgent: String, CaseIterable {
    case claude, codex, shell = ""
    var label: String { self == .shell ? "Shell only" : rawValue.capitalized }

    init?(provider: String?) {
        switch provider {
        case "claudeAgent": self = .claude
        case "codex": self = .codex
        default: return nil
        }
    }
}

/// What each agent's plan has used on a Mac (`GET /api/usage`), by its CLI: nil where the agent says nothing of it.
struct MacUsage: Decodable, Equatable, Sendable {
    struct Agent: Decodable, Equatable, Sendable {
        let limits: SessionAgentReadout.Limits?
    }
    let agents: [String: Agent]
    /// The Mac is reading its agents again: ask once more in a moment. Nil from a Mac that does not say.
    let refreshing: Bool?
}
