import Foundation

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
