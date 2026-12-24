import Foundation
import Observation

/// A terminal's agent call by call, as its tool hooks report each one the moment it starts and
/// ends (`agent-tool` events): the Dashboard shows a session's latest. Only the agent's own calls: a
/// subagent's (`agentId` set) are its business. Each call keeps the conversation it was made in, so
/// after a `/clear` or `/resume` the last conversation's calls are not shown. Hooks from before these
/// existed, or a CLI that does not fire them, leave it empty.
@MainActor @Observable final class AgentToolFeed {
    struct Call: Equatable, Identifiable, Sendable {
        let id: String
        let kind: String?
        let label: String
        var tool: String? = nil
        /// The agent's own words for it.
        var about: String? = nil
        let started: Date
        /// The conversation it was made in, as the hook named it.
        var conversation: String? = nil
        var ended: Date? = nil
        var failed = false
    }

    /// The latest calls, oldest first.
    private(set) var calls: [Call] = []
    static let limit = 40
    /// Ends heard before their starts, by id: each hook is its own process, so a quick call's end
    /// can arrive first. Taken up when the start arrives.
    @ObservationIgnored private var early: [String: (at: Date, failed: Bool)] = [:]

    func receive(_ event: ServerEvent, at now: Date = Date()) {
        // A subagent starting or stopping, or a call of its own, is not the agent's.
        guard event.type == "agent-tool", let phase = event.phase, event.agentId == nil else { return }
        let conversation = event.sessionId.flatMap { $0.isEmpty ? nil : $0 }
        switch phase {
        case "start":
            let id = event.toolUseId ?? UUID().uuidString
            guard !calls.contains(where: { $0.id == id }) else { return }
            var call = Call(id: id, kind: event.kind, label: event.label ?? event.tool ?? "", tool: event.tool, about: event.about, started: now, conversation: conversation)
            if let end = early.removeValue(forKey: id) { call.ended = end.at; call.failed = end.failed }
            calls.append(call)
            if calls.count > Self.limit { calls.removeFirst(calls.count - Self.limit) }
        case "done", "failed":
            guard let id = event.toolUseId else { return }
            guard let index = calls.firstIndex(where: { $0.id == id }) else { remember(id, at: now, failed: phase == "failed"); return }
            calls[index].ended = now
            calls[index].failed = phase == "failed"
        default:
            break
        }
    }

    private func remember(_ id: String, at: Date, failed: Bool) {
        // A start that never comes leaves its end here: a few at most are kept.
        if early.count >= Self.limit { early.removeAll() }
        early[id] = (at, failed)
    }

    /// The calls of a conversation; all of them when it is not known.
    func heard(in conversation: String?) -> [Call] {
        calls.filter { conversation == nil || $0.conversation == nil || $0.conversation == conversation }
    }

    /// Another agent in the terminal: nothing of the last one's applies.
    func reset() {
        if !calls.isEmpty { calls = [] }
        early = [:]
    }
}
