import Foundation
import Testing
@testable import Cascade

private func hook(_ phase: String, _ id: String, kind: String? = nil, label: String? = nil, agent: String? = nil,
                  conversation: String? = nil) -> ServerEvent {
    ServerEvent(type: "agent-tool", projectId: nil, id: nil, runId: "pty9", cli: "claude", sessionId: conversation, label: label,
                phase: phase, toolUseId: id, tool: "Tool", kind: kind, agentId: agent)
}

@MainActor @Test func theFeedKeepsTheAgentsOwnCallsAsTheyStartAndEnd() {
    let feed = AgentToolFeed()
    let start = Date(timeIntervalSince1970: 100), end = Date(timeIntervalSince1970: 103)
    feed.receive(hook("start", "t1", kind: "run", label: "cargo test"), at: start)
    feed.receive(hook("start", "t1", kind: "run", label: "again"), at: end)
    feed.receive(hook("start", "s1", kind: "read", agent: "a1"), at: start)
    feed.receive(hook("subagent-start", "", agent: "a1"), at: start)
    #expect(feed.calls.map(\.id) == ["t1"] && feed.calls[0].label == "cargo test", "once each, a subagent's left out")
    feed.receive(hook("failed", "t1"), at: end)
    #expect(feed.calls[0].ended == end && feed.calls[0].failed)
    feed.receive(hook("done", "unknown"), at: end)
    #expect(feed.calls.count == 1, "an end with no start is nothing to show")
    feed.receive(hook("failed", "quick"), at: end)
    feed.receive(hook("start", "quick", kind: "read"), at: start)
    #expect(feed.calls.last?.ended == end && feed.calls.last?.failed == true, "an end that beat its start is taken up by it")
    feed.receive(hook("start", "t2", kind: "read", conversation: "c2"), at: end)
    #expect(feed.heard(in: "c2").map(\.id) == ["t1", "quick", "t2"] && feed.heard(in: "c1").map(\.id) == ["t1", "quick"],
            "a call names its conversation; one that named none is every conversation's")
    feed.reset()
    #expect(feed.calls.isEmpty)
}
