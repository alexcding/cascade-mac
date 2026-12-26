import Foundation

public struct ServerEvent: Decodable, Sendable, Equatable {
    public let type: String
    public let projectId: String?
    public let id: String?
    public var event: ActivityEvent? = nil
    public var runId: String? = nil
    public var cli: String? = nil
    public var sessionId: String? = nil
    public var completionId: String? = nil
    public var source: String? = nil
    /// Snapshot domain; absent on inventory changes and events from older backends.
    public var scope: String? = nil
    /// `ide-warmup` only: the worktree being prepared and how far it got.
    public var worktree: String? = nil
    public var status: String? = nil
    public var label: String? = nil
    public var message: String? = nil
    /// `terminal-open-url` only: the web address a terminal's BROWSER asked to open.
    public var url: String? = nil
    /// `terminal-relaunch` only: the copy of the app a Run rebuilt and asks to leave.
    public var pid: Int? = nil
    /// `agent-permission` only: what the agent asks to run, for the chat view to allow or deny.
    public var request: AgentPermissionPrompt.Details? = nil
    /// `agent-permission-done` only: `answered`, `terminal` (the CLI shows its own prompt), or
    /// `cancelled` (nothing waits on it any more).
    public var outcome: String? = nil
    /// `agent-tool` only: a tool call's `start`, `done` or `failed`, or a subagent's
    /// `subagent-start` or `subagent-done`; the call's id, its tool, the tool's kind in the kinds
    /// every CLI shares, and the subagent starting, stopping or making the call. A call's `label` is what it runs or touches, a subagent call's what it was asked.
    /// `about` is the agent's own words for the call.
    public var about: String? = nil
    public var phase: String? = nil
    public var toolUseId: String? = nil
    public var tool: String? = nil
    public var kind: String? = nil
    public var agentId: String? = nil
    /// `automation-launch` only: the session a scheduled automation's run made or chose, the
    /// prompt its agent starts with, whether that is a new conversation, and the automation's name.
    public var taskId: String? = nil
    public var prompt: String? = nil
    public var fresh: Bool? = nil
    public var automation: String? = nil
    /// Where the app says how the launch went (`POST /api/automations/{automationId}/launch`), and
    /// old run sessions it may remove.
    public var automationId: String? = nil
    public var key: String? = nil
    public var prune: [String]? = nil
    /// `chat-thread` and `chat-removed`: the chat it is about. `chat-thread` carries the thread's
    /// new `OrchestrationEvent`s, in order, for the page showing it; `chat-shell` carries the chat's
    /// `OrchestrationThreadShell` after a change of title or state.
    var threadId: String? = nil
    var events: [JSONValue]? = nil
    var shell: JSONValue? = nil
    /// `remote` and `remote-peer`: the paired Mac it is about (its certificate's fingerprint).
    /// `remote` carries the event that Mac told, as it told it; `remote-peer` whether it answers
    /// (`connecting`, `online`, `offline`, `revoked`, `changed`).
    var peer: String? = nil
    var relayed: JSONValue? = nil
    var reach: String? = nil
    /// `remote-command`: what a paired Mac asks this app to do (`op`), with the session (`task`) or
    /// the project it is about and the op's own fields; answered by `key`.
    var op: String? = nil
    var task: String? = nil
    var project: String? = nil
    var args: JSONValue? = nil
    /// `remote-news`: whether the agent of `task` waits for an answer or finished, and the clients' places in
    /// iCloud to tell it at (`RemoteMeeting.tell`).
    var asks: Bool? = nil
    var places: [String]? = nil
    /// `remote-listening`: whether a phone looks at this Mac.
    var listening: Bool? = nil
    /// `device` and `device-open-pane`: the working folder whose Simulator pane it is about (a
    /// session's worktree). `device` carries the pane's new `OwnerDeviceState` under `state`, read
    /// as it comes; `device-open-pane` the device an agent drove and why (`agent-install`,
    /// `agent-launch`, `agent-tool`). The Simulator page reads the state as Synara's
    /// `ThreadDeviceState` (`DevicePageModel.receive(state:)`).
    var owner: String? = nil
    var state: JSONValue? = nil
    var udid: String? = nil
    var reason: String? = nil

}

/// A tool approval an agent is waiting on, offered by its `PermissionRequest` hook.
public struct AgentPermissionPrompt: Encodable, Equatable, Sendable {
    public struct Details: Codable, Equatable, Sendable {
        public let tool: String
        /// What the tool does, as its CLI's adapter says (`TranscriptBlock.kind`); the card asks by it.
        public var kind: String? = nil
        public let detail: String
        public let reason: String
        /// A file change's two sides, when the tool is one.
        public var old: String? = nil
        public var new: String? = nil
        /// Too long to show whole: the card sends it to the terminal rather than let it be allowed.
        public var truncated: Bool? = nil
        /// What is asked and the answers offered, as the CLI's adapter reads its hook; a yes or no
        /// when a backend says nothing of it.
        public var prompt: AgentPrompt? = nil
        /// The CLI's terminal shows its own prompt while the hook waits (Claude's does), so the
        /// request may wait with nothing in the app showing it.
        public var terminalAsks: Bool? = nil
    }
    public let id: String
    public let tool: String
    public let kind: String?
    public let detail: String
    public let reason: String
    public let old: String?
    public let new: String?
    public let truncated: Bool
    public let prompt: AgentPrompt
    public let terminalAsks: Bool

    init(id: String, details: Details) {
        self.id = id; tool = details.tool; kind = details.kind; detail = details.detail; reason = details.reason
        old = details.old; new = details.new; truncated = details.truncated ?? false
        prompt = details.prompt ?? .approval
        terminalAsks = details.terminalAsks ?? false
    }
}

/// What a terminal's agent asks, in the one shape every CLI's adapter reads its hook into
/// (`agents::prompt::Prompt`): a card draws it without knowing which CLI asked.
public struct AgentPrompt: Codable, Equatable, Sendable {
    /// One answer offered, named by an id every CLI shares: `allow`, `allow-always`, `allow-edits`,
    /// `answer` or `deny`.
    public struct Choice: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        /// `allow` lets the agent go on; `deny` does not.
        public let role: String
        /// What choosing it also does, in the CLI's words: the rules `allow-always` keeps.
        public var detail: String? = nil
        /// It takes a note for the agent.
        public var takesText: Bool? = nil
        /// What it keeps past this call is kept for this session alone.
        public var sessionOnly: Bool? = nil
        public var allows: Bool { role == "allow" }
    }
    public struct Question: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let header: String
        public let question: String
        public let options: [Option]
        public let multiSelect: Bool
    }
    public struct Option: Codable, Equatable, Sendable, Hashable {
        public let label: String
        public let description: String
    }
    /// `approval`, `question` or `plan`.
    public let kind: String
    public let choices: [Choice]
    public var questions: [Question]? = nil
    /// A plan's text, in Markdown.
    public var plan: String? = nil

    public static let approval = AgentPrompt(kind: "approval", choices: [
        Choice(id: "allow", role: "allow"), Choice(id: "deny", role: "deny", takesText: true),
    ])
}

/// The person's answer to an `AgentPrompt`: the choice, a note for the agent, and for a question
/// each question's picks (or what they wrote instead) by its id.
public struct AgentPromptReply: Encodable, Equatable, Sendable {
    public var choice: String
    public var text: String? = nil
    public var answers: [String: [String]]? = nil
}

// Byte framing preserves empty lines, CRLF and UTF-8 split between network reads.
// A bounded parser avoids accumulating an unbounded malformed event or line.
struct SSEParser {
    private var line = Data()
    private var dataLines: [String] = []
    private var eventBytes = 0
    private var afterCR = false
    private let limit = 1_048_576

    mutating func feed(_ byte: UInt8) throws -> Data? {
        if afterCR {
            afterCR = false
            if byte == 10 { return nil }
        }
        if byte == 13 || byte == 10 {
            afterCR = byte == 13
            return try finishLine()
        }
        guard line.count + eventBytes < limit else { throw BackendError.oversizedEvent }
        line.append(byte)
        return nil
    }

    private mutating func finishLine() throws -> Data? {
        defer { line.removeAll(keepingCapacity: true) }
        if line.isEmpty {
            defer { dataLines.removeAll(keepingCapacity: true); eventBytes = 0 }
            return dataLines.isEmpty ? nil : Data(dataLines.joined(separator: "\n").utf8)
        }
        let text = String(decoding: line, as: UTF8.self)
        if text == "data" || text.hasPrefix("data:") {
            var value = text == "data" ? "" : String(text.dropFirst(5))
            if value.first == " " { value.removeFirst() }
            eventBytes += line.count + 1
            guard eventBytes < limit else { throw BackendError.oversizedEvent }
            dataLines.append(value)
        }
        return nil
    }
}

public actor SSEClient {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 86_400
        session = URLSession(configuration: config)
    }

    // Caller owns reconnect policy. Awaiting the handler applies backpressure and
    // cancellation ends the underlying URLSession operation with the caller's task.
    public func consume(
        from baseURL: URL,
        onConnect: @escaping @Sendable () async -> Void,
        onEvent: @escaping @Sendable (ServerEvent) async -> Void
    ) async throws {
        let api = try APIClient(baseURL: baseURL)
        var request = URLRequest(url: try await api.url(Routes.STREAM))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await session.bytes(for: request)
        try APIClient.validate(response)
        guard response.mimeType == "text/event-stream" else { throw BackendError.incompatible }
        await onConnect()
        var parser = SSEParser()
        for try await byte in bytes {
            try Task.checkCancellation()
            if let data = try parser.feed(byte) {
                let event = try JSONDecoder().decode(ServerEvent.self, from: data)
                await onEvent(event)
            }
        }
    }
}
