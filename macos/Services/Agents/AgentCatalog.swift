import Foundation

/// A model and effort pairing, by the ids the CLI's catalog lists.
struct AgentSelection: Codable, Equatable, Sendable {
    var model: String
    var effort: String?
}

/// What an agent CLI offers to switch to, as the backend's probe for it reports.
struct AgentCatalog: Decodable, Equatable, Sendable {
    struct Effort: Decodable, Equatable, Identifiable, Sendable {
        let id: String
        let name: String
    }
    struct Model: Decodable, Equatable, Identifiable, Sendable {
        /// What the CLI reports it is running.
        let id: String
        /// What the CLI accepts when asked to switch.
        let alias: String
        let name: String
        let efforts: [Effort]
        let defaultEffort: String?
    }
    var models: [Model] = []

    func model(_ id: String?) -> Model? { models.first { $0.id == id || $0.alias == id } }
}

/// What the agent is running right now. Every field is the CLI's own account, or absent.
struct AgentStatus: Decodable, Equatable, Sendable {
    let model: String?
    let effort: String?
    let tokens: Int
    let window: Int?
    let percent: Double?

    var fraction: Double? { percent.map { min(1, max(0, $0 / 100)) } }
}

/// How much of a plan's allowance is used, and when it starts again.
struct AgentAllowance: Decodable, Equatable, Sendable {
    let usedPct: Double
    let resetsAt: String?
    let label: String?
}

/// What a paired device shows of a session's agent beside its message box (`GET /api/session-agent`).
struct SessionAgentReadout: Decodable, Equatable, Sendable {
    struct Limits: Decodable, Equatable, Sendable {
        let session: AgentAllowance?
        let weekly: AgentAllowance?
        let scoped: [AgentAllowance]?
    }
    let status: AgentStatus?
    /// In a turn, or waiting for an answer: a command typed now would not be taken as one.
    let busy: Bool
    let limits: Limits?
    /// What it can switch to, when asked for.
    let models: [AgentCatalog.Model]?
    /// Its turn can be stopped from here; an older Mac says nothing of it.
    var stops: Bool?
}
