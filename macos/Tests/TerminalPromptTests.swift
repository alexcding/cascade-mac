import Foundation
import Testing

/// What the terminal's card hands the app, recorded.
@MainActor private final class PromptFixture {
    var watched: [String] = []
    var unwatched: [(String, UUID)] = []
    var replies: [(String, AgentPromptReply)] = []
    var passed: [String] = []
    var watcher: PermissionWatcher?

    func model() -> TerminalPromptModel {
        TerminalPromptModel(service: .init(
            watch: { run, watcher in self.watched.append(run); self.watcher = watcher },
            unwatch: { run, watcher in self.unwatched.append((run, watcher)) },
            answer: { id, reply in self.replies.append((id, reply)) },
            pass: { id in self.passed.append(id) }))
    }
}

private func asked(_ id: String, prompt: AgentPrompt = .approval, truncated: Bool = false) -> AgentPermissionPrompt {
    AgentPermissionPrompt(id: id, details: .init(tool: "Bash", kind: "run", detail: "rm -rf build", reason: "",
                                                 truncated: truncated, prompt: prompt))
}

@MainActor @Test func theCardWatchesItsTerminalAndLetsGoUnderItsOwnName() {
    let fixture = PromptFixture(), card = fixture.model()
    card.watch(runID: "run-a")
    let first = fixture.watcher?.id
    fixture.watcher?.show(asked("p1"))
    #expect(card.prompt?.id == "p1")
    // A restart gives the terminal a new id; the old watch is let go by the watcher it was.
    card.watch(runID: "run-b")
    #expect(fixture.watched == ["run-a", "run-b"] && card.prompt == nil)
    #expect(fixture.unwatched.map(\.0) == ["run-a"] && fixture.unwatched.first?.1 == first)
    card.watch(runID: nil)
    #expect(fixture.unwatched.map(\.0) == ["run-a", "run-b"])
}

@MainActor @Test func anApprovalIsAnsweredWithItsChoiceAndNote() async {
    let fixture = PromptFixture(), card = fixture.model()
    card.watch(runID: "run")
    fixture.watcher?.show(asked("p1"))
    #expect(card.choices.map(\.id) == ["allow", "deny"] && card.takesNote)
    card.note = "  use the clean target  "
    await card.choose(card.choices[1])
    #expect(fixture.replies.first?.0 == "p1")
    #expect(fixture.replies.first?.1 == AgentPromptReply(choice: "deny", text: "use the clean target"))
    await card.choose(card.choices[0])
    #expect(fixture.replies.last?.1 == AgentPromptReply(choice: "allow"), "a yes carries no note")
    await card.handToTerminal()
    #expect(fixture.passed == ["p1"])
}

@MainActor @Test func aRequestNotShownWholeOffersNoYes() async {
    let fixture = PromptFixture(), card = fixture.model()
    card.watch(runID: "run")
    fixture.watcher?.show(asked("p1", truncated: true))
    #expect(card.choices.map(\.id) == ["deny"])
    await card.choose(.init(id: "allow", role: "allow"))
    #expect(fixture.replies.isEmpty)
}

@MainActor @Test func questionsAreAnsweredOnlyWhenEachHasAnAnswer() async {
    let fixture = PromptFixture(), card = fixture.model()
    let store = AgentPrompt.Question(id: "Store", header: "Store", question: "Which store?",
                                     options: [.init(label: "SQLite", description: ""), .init(label: "Postgres", description: "")],
                                     multiSelect: false)
    let parts = AgentPrompt.Question(id: "q-1", header: "Parts", question: "Which parts?",
                                     options: [.init(label: "A", description: ""), .init(label: "B", description: "")],
                                     multiSelect: true)
    let prompt = AgentPrompt(kind: "question", choices: [.init(id: "answer", role: "allow"), .init(id: "deny", role: "deny", takesText: true)],
                             questions: [store, parts])
    card.watch(runID: "run")
    fixture.watcher?.show(asked("q", prompt: prompt))
    let answer = card.choices[0]
    #expect(!card.canChoose(answer))
    card.toggle(store.options[0], in: store)
    card.toggle(store.options[1], in: store)
    #expect(card.isPicked(store.options[1], in: store) && !card.isPicked(store.options[0], in: store), "one of a single choice")
    card.toggle(parts.options[1], in: parts)
    card.toggle(parts.options[0], in: parts)
    card.write("C", for: parts)
    #expect(card.canChoose(answer))
    await card.choose(answer)
    #expect(fixture.replies.first?.1.answers == ["Store": ["Postgres"], "q-1": ["A", "B", "C"]])
    // What is written for a single choice replaces its pick.
    fixture.watcher?.show(asked("q2", prompt: prompt))
    #expect(card.picks.isEmpty, "a new prompt starts empty")
    card.toggle(store.options[0], in: store)
    card.write("DuckDB", for: store)
    #expect(!card.isPicked(store.options[0], in: store))
}

@MainActor @Test func aRetiredCardRefusesEverything() async {
    let fixture = PromptFixture(), card = fixture.model()
    card.watch(runID: "run")
    fixture.watcher?.show(asked("p1"))
    card.retire()
    #expect(fixture.unwatched.map(\.0) == ["run"] && card.prompt == nil)
    fixture.watcher?.show(asked("p2"))
    card.watch(runID: "other")
    await card.choose(.init(id: "allow", role: "allow"))
    await card.handToTerminal()
    #expect(card.prompt == nil && fixture.watched == ["run"] && fixture.replies.isEmpty && fixture.passed.isEmpty)
}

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
