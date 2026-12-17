import Foundation
import Testing

/// A request no view shows goes back to its terminal only when the terminal would otherwise show
/// nothing: one whose CLI asks in its terminal beside the hook (Claude) waits for the next view.
@Test func onlyARequestTheTerminalDoesNotShowGoesBackToIt() {
    let claude = AgentPermissionPrompt(id: "c", details: .init(tool: "AskUserQuestion", detail: "", reason: "", terminalAsks: true))
    let codex = AgentPermissionPrompt(id: "x", details: .init(tool: "Bash", detail: "ls", reason: ""))
    let (kept, passed) = AppViewModel.unshown([claude, codex])
    #expect(kept.map(\.id) == ["c"] && passed.map(\.id) == ["x"])
}

/// The chat page asks the terminal agent's questions in its own panel, and its answers go to the
/// agent by each question's id; a question it left empty is left out, and its Cancel is none.
@Test func theTranscriptPageAnswersTheAgentsQuestions() async throws {
    nonisolated(unsafe) var sent: [(String, [String: [String]])] = []
    let backend = TranscriptPageBackend(read: { ["snapshotSequence": 1] }, respond: { _, _ in ["sequence": 1] },
                                        answer: { id, answers in sent.append((id, answers)); return ["sequence": 2] })
    let command: JSONValue = ["command": ["type": "thread.user-input.respond", "requestId": "ask-1",
                                          "answers": ["q-0": "Sound guard", "q-1": ["A", " B "], "q-2": .null, "q-3": "  "]]]
    #expect(try await backend.call("orchestration.dispatchCommand", params: command)["sequence"] == 2)
    #expect(sent.count == 1 && sent[0].0 == "ask-1" && sent[0].1 == ["q-0": ["Sound guard"], "q-1": ["A", "B"]])
    let cancel: JSONValue = ["command": ["type": "thread.user-input.respond", "requestId": "ask-1", "answers": [:]]]
    _ = try await backend.call("orchestration.dispatchCommand", params: cancel)
    #expect(sent.count == 2 && sent[1].1.isEmpty)
    let blank: JSONValue = ["command": ["type": "thread.user-input.respond", "requestId": "ask-1", "answers": ["q-0": "  "]]]
    do { _ = try await backend.call("orchestration.dispatchCommand", params: blank); Issue.record("Blank answers were sent") }
    catch let error as ChatRPCError { #expect(error.code == "invalid") }
    let garbled: JSONValue = ["command": ["type": "thread.user-input.respond", "requestId": "ask-1", "answers": "yes"]]
    do { _ = try await backend.call("orchestration.dispatchCommand", params: garbled); Issue.record("Garbled answers were sent") }
    catch let error as ChatRPCError { #expect(error.code == "invalid") }
}
