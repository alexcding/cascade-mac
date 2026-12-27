import Foundation

/// What a chat's message box needs to know of its thread, read from the snapshot the backend gives
/// (`orchestration.getThreadDetailSnapshot`). What the conversation shows of it is the chat view's to read (`ChatRows`).
struct ChatThread: Equatable, Sendable {
    struct Usage: Equatable, Sendable {
        var used: Double
        var window: Double?
        var percent: Double?
    }
    /// Something the agent waits on: a tool to allow, or its questions.
    struct Request: Equatable, Sendable {
        let id: String
        /// Names this asking of it, where the provider gives one: it goes back with the answer.
        let generation: String?
        let prompt: AgentPermissionPrompt
        /// Why each answer given to it so far did not get through; it can be answered again.
        var refusals: [String] = []
        /// Its questions as they were asked.
        var asked: [JSONValue] = []

        /// The answers as the agent takes them: a choice by the value it was given under, and the person's own words under their
        /// own name where the question has one for them.
        func answers(_ said: [String: [String]]) -> [String: JSONValue] {
            var out: [String: JSONValue] = [:]
            for question in asked {
                guard let id = question["id"]?.string, let picks = said[id], !picks.isEmpty else { continue }
                let options = question["options"]?.array ?? []
                let offered = { (pick: String) in options.first { $0["label"]?.string == pick } }
                let own = picks.filter { offered($0) == nil }
                var values = picks.filter { offered($0) != nil }.map { offered($0)?["value"]?.string ?? $0 }
                if let name = question["customAnswerId"]?.string, !name.isEmpty { if let words = own.first { out[name] = .string(words) } } else { values += own }
                if question["multiSelect"]?.bool == true { out[id] = .array(values.map(JSONValue.string)) } else if let value = values.first { out[id] = .string(value) }
            }
            return out
        }
    }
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
        requests = Self.requests(in: activities, settled: thread["pendingInteractions"]?.array)
        usage = Self.usage(in: activities)
        if !running, requests.isEmpty, !messages.isEmpty, turn?["state"]?.string == "interrupted" { resumable = turn?["turnId"]?.string }
    }

    /// Asked and not answered. Where the backend keeps how each stands (`pendingInteractions`), that word is the last: one whose
    /// answer is on its way, or that was given up, waits on nobody.
    private static func requests(in activities: [JSONValue], settled: [JSONValue]?) -> [Request] {
        var open: [Request] = []
        for activity in activities {
            guard let kind = activity["kind"]?.string, let payload = activity["payload"], let id = payload["requestId"]?.string else { continue }
            let generation = payload["lifecycleGeneration"]?.string
            switch kind {
            case "approval.requested":
                open.removeAll { $0.id == id }
                open.append(Request(id: id, generation: generation, prompt: approval(id: id, payload)))
            case "user-input.requested":
                open.removeAll { $0.id == id }
                let questions = questions(payload)
                if !questions.isEmpty {
                    open.append(Request(id: id, generation: generation, prompt: AgentPermissionPrompt(
                        id: id, details: .init(tool: "", detail: "", reason: "", prompt: AgentPrompt(kind: "question", choices: [], questions: questions))),
                        asked: payload["questions"]?.array ?? []))
                }
            case "approval.resolved", "user-input.resolved":
                open.removeAll { $0.id == id && (generation == nil || $0.generation == nil || $0.generation == generation) }
            case "provider.approval.respond.failed", "provider.user-input.respond.failed":
                let asked = { (request: Request) in request.id == id && (generation == nil || request.generation == nil || request.generation == generation) }
                if payload["settlementStatus"]?.string == "retryable" {
                    if let index = open.firstIndex(where: asked) { open[index].refusals.append(payload["detail"]?.string ?? "") }
                } else {
                    // Its agent has gone: nobody is there to take an answer.
                    open.removeAll(where: asked)
                }
            default: break
            }
        }
        guard let settled else { return open }
        return open.filter { request in
            let rows = settled.filter { $0["requestId"]?.string == request.id }
            let row = rows.last { $0["lifecycleGeneration"]?.string == request.generation } ?? rows.last
            return row.map { ["pending", "retryable"].contains($0["status"]?.string ?? "pending") } ?? true
        }
    }

    private static func approval(id: String, _ payload: JSONValue) -> AgentPermissionPrompt {
        let tool = switch payload["requestKind"]?.string {
        case "command": String(localized: "a command")
        case "file-read": String(localized: "a file read")
        case "file-change": String(localized: "a file change")
        case "permissions": String(localized: "more permissions")
        default: payload["toolName"]?.string ?? String(localized: "a tool")
        }
        var choices = [AgentPrompt.Choice(id: "allow", role: "allow"), AgentPrompt.Choice(id: "deny", role: "deny")]
        if payload["sessionApprovalAvailable"]?.bool != false { choices.append(.init(id: "allow-always", role: "allow", sessionOnly: true)) }
        let asked = asked(payload)
        return AgentPermissionPrompt(id: id, details: .init(tool: tool, detail: asked.detail, reason: "", old: asked.old, new: asked.new,
                                                            truncated: payload["truncated"]?.bool,
                                                            prompt: AgentPrompt(kind: "approval", choices: choices)))
    }

    /// All that is asked for, since it is what the person allows: a tool's input by its names, a change by its two sides, and
    /// the permissions or the parameters that come beside the words.
    private static func asked(_ payload: JSONValue) -> (detail: String, old: String?, new: String?) {
        let words = payload["detail"]?.string ?? ""
        var lines: [String] = [], old: String?, new: String?
        // Claude's: the tool's name, then its input.
        if let brace = words.range(of: ": {"), !words[..<brace.lowerBound].contains(where: \.isWhitespace),
           case .object(var input)? = try? JSONDecoder().decode(JSONValue.self, from: Data(words[words.index(before: brace.upperBound)...].utf8)) {
            if let path = input["file_path"]?.string {
                if let was = input["old_string"]?.string, let now = input["new_string"]?.string {
                    (old, new) = (was, now)
                    input["old_string"] = nil; input["new_string"] = nil
                } else if let content = input["content"]?.string {
                    new = content
                    input["content"] = nil
                }
                lines.append(path)
                input["file_path"] = nil
            }
            lines += input.sorted { $0.key < $1.key }.map { named($0.key, $0.value) }
        } else {
            if !words.isEmpty { lines.append(words) }
            lines += (payload["toolParamsDisplay"]?.array ?? []).map { named($0["display_name"]?.string ?? $0["name"]?.string ?? "", $0["value"] ?? .null) }
        }
        if let profile = payload["permissionProfile"], case .object = profile { lines.append(readable(profile)) }
        return (lines.joined(separator: "\n"), old, new)
    }
    private static func named(_ name: String, _ value: JSONValue) -> String {
        let text = value.string ?? readable(value)
        return text.contains("\n") ? "\(name):\n\(text)" : "\(name): \(text)"
    }
    private static func readable(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private static func questions(_ payload: JSONValue) -> [AgentPrompt.Question] {
        (payload["questions"]?.array ?? []).compactMap { each in
            guard let id = each["id"]?.string, let question = each["question"]?.string else { return nil }
            let options = (each["options"]?.array ?? []).compactMap { option in
                option["label"]?.string.map { AgentPrompt.Option(label: $0, description: option["description"]?.string ?? "") }
            }
            return .init(id: id, header: each["header"]?.string ?? "", question: question, options: options, multiSelect: each["multiSelect"]?.bool ?? false)
        }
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
