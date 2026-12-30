import Foundation

/// What a chat's message box needs to know of its thread, read from the snapshot the backend gives
/// (`orchestration.getThreadDetailSnapshot`). What the conversation shows of it is the chat view's to read (`ChatRowsBridge`).
struct ChatThread: Equatable, Sendable {
    struct Usage: Equatable, Sendable {
        var used: Double
        var window: Double?
        var percent: Double?
    }
    typealias Request = ChatRequest
    struct Said: Equatable, Sendable { let id, text: String }

    let id: String
    var projectID = ""
    var title = ""
    var selection: ChatThreadShell.ModelSelection?
    var runtimeMode = "approval-required"
    var interactionMode = "default"
    /// A turn is under way, or its agent is being started.
    var running = false
    var connecting = false
    /// The mode the turn under way runs in, which a change since does not touch.
    var activeRuntimeMode: String?
    /// What it waits on, the oldest first.
    var requests: [Request] = []
    var usage: Usage?
    /// What the person said, the oldest first.
    var said: [Said] = []
    /// How many turns there were at the end of each that changed files, by the turn's id.
    var checkpoints: [String: Int] = [:]
    /// The interrupted turn an empty box offers to resume.
    var resumable: String?
    var error: String?

    init?(snapshot: JSONValue) {
        guard let thread = snapshot["thread"], let id = thread["id"]?.string else { return nil }
        self.id = id
        projectID = thread["projectId"]?.string ?? ""
        title = thread["title"]?.string ?? ""
        selection = try? thread["modelSelection"]?.decode()
        runtimeMode = thread["runtimeMode"]?.string ?? runtimeMode
        interactionMode = thread["interactionMode"]?.string ?? interactionMode
        let session = thread["session"], turn = thread["latestTurn"], status = session?["status"]?.string
        connecting = status == "starting" || status == "connecting"
        running = status == "running" || connecting
        error = session?["lastError"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        if session?["activeTurnId"]?.string != nil { activeRuntimeMode = session?["runtimeMode"]?.string }
        let messages = thread["messages"]?.array ?? [], activities = thread["activities"]?.array ?? []
        // What is before the part that was read is told by its words alone.
        said = ((snapshot["earlierSaid"]?.array ?? []) + messages.filter { $0["role"]?.string == "user" }).compactMap { message in
            guard let id = message["id"]?.string, let text = message["text"]?.string else { return nil }
            return Said(id: id, text: text)
        }
        for each in thread["checkpoints"]?.array ?? [] {
            if let turn = each["turnId"]?.string, let count = each["checkpointTurnCount"]?.number { checkpoints[turn] = Int(count) }
        }
        requests = ChatRequest.waiting(in: activities, settled: thread["pendingInteractions"]?.array)
        usage = Self.usage(in: activities)
        if !running, requests.isEmpty, !messages.isEmpty, turn?["state"]?.string == "interrupted" { resumable = turn?["turnId"]?.string }
    }

    /// The newest count; none since the window was set anew or the conversation was compacted.
    private static func usage(in activities: [JSONValue]) -> Usage? {
        for activity in activities.reversed() {
            let payload = activity["payload"]
            switch activity["kind"]?.string {
            case "context-window.configured": return nil
            case "context-compaction" where payload?["state"]?.string == "compacted" || payload?["status"]?.string == "completed": return nil
            case "context-window.updated":
                let used = payload?["usedTokens"]?.number ?? 0, window = payload?["maxTokens"]?.number.flatMap { $0 > 0 ? $0 : nil }
                let percent = payload?["usedPercent"]?.number
                if used <= 0, percent == nil, window == nil { continue }
                return Usage(used: used, window: window, percent: percent ?? window.map { min(100, used / $0 * 100) })
            default: continue
            }
        }
        return nil
    }
}
