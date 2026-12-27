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
}

/// The part of a conversation to read: its last so many messages from the person with what came of them, or so many before `from`.
struct TranscriptPart: Equatable, Sendable {
    var last: Int
    var from: String?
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
        case rename, start, removal, remove, fork, handoff, create, folders, detect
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
