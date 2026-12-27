import Foundation
import Testing

private func hook(_ type: String, terminal: String = "pty", cli: String = "claude", session: String? = "conversation") -> ServerEvent {
    ServerEvent(type: type, projectId: nil, id: nil, runId: terminal, cli: cli, sessionId: session)
}

@MainActor private func connectedTurns() -> AgentTurnTracker {
    let tracker = AgentTurnTracker()
    tracker.bind(terminalID: "pty"); tracker.setStreamAvailable(true)
    return tracker
}

@MainActor @Test func agentTurnsCaptureFastStartStopAndIgnoreUnrelatedHooks() async throws {
    let tracker = connectedTurns()
    #expect(!tracker.receive(hook("agent-turn-start", terminal: "other")))
    #expect(!tracker.busy)
    tracker.receive(hook("agent-turn-start"))
    #expect(tracker.busy)
    tracker.receive(hook("agent-turn-done"))
    tracker.receive(hook("agent-turn-done")) // Duplicate Stop is harmless.
    #expect(!tracker.busy)
}

@MainActor @Test func agentTurnsLearnCodexConversationAndRejectSessionReplacement() async throws {
    let tracker = connectedTurns()
    tracker.receive(hook("agent-turn-start", cli: "codex", session: "minted-by-codex"))
    #expect(tracker.busy && tracker.sessionID == "minted-by-codex")
    #expect(!tracker.receive(hook("agent-turn-done", cli: "codex", session: "different")))
    #expect(tracker.busy) // Unrelated Stop must not clear the original turn.
    tracker.receive(hook("agent-turn-done", cli: "codex", session: "minted-by-codex"))
    #expect(!tracker.busy)
}

@MainActor @Test func agentTurnsConnectionLossClearsBetweenTurns() async throws {
    let tracker = connectedTurns()
    tracker.receive(hook("agent-turn-start")); tracker.receive(hook("agent-turn-done"))
    #expect(tracker.betweenTurns)
    tracker.setStreamAvailable(false)
    #expect(!tracker.betweenTurns && !tracker.streamAvailable)
    #expect(!tracker.receive(hook("agent-turn-start")))
    tracker.setStreamAvailable(true)
    tracker.receive(hook("agent-turn-start")); tracker.receive(hook("agent-turn-done"))
    #expect(tracker.betweenTurns)
}

@MainActor @Test func agentTurnsRejectOverlappingTurnsAndWrongIdleStop() async throws {
    let tracker = connectedTurns()
    tracker.receive(hook("agent-turn-start"))
    #expect(!tracker.receive(hook("agent-turn-done", cli: "codex")))
    #expect(tracker.busy)
    tracker.receive(hook("agent-turn-done"))
    #expect(!tracker.receive(hook("agent-turn-done", session: "old-conversation")))
    #expect(tracker.sessionID == "conversation")
}

@MainActor @Test func agentTurnsFollowAnAnnouncedConversationAndKeepACompactingTurnBusy() throws {
    let tracker = connectedTurns()
    #expect(tracker.receive(hook("agent-turn-start")))
    tracker.adopt(sessionID: "compacted", midTurn: true)
    #expect(tracker.busy && tracker.sessionID == "compacted")
    #expect(tracker.receive(hook("agent-turn-done", session: "compacted")) && !tracker.busy)
    #expect(tracker.receive(hook("agent-turn-start", session: "compacted"))) // Its Stop is lost.
    tracker.adopt(sessionID: "cleared", midTurn: false)
    #expect(!tracker.busy && tracker.sessionID == "cleared")
}

@MainActor @Test func agentTurnsCallAnAgentIdleOnlyOnceItsHooksSayItIsAtItsPrompt() throws {
    let tracker = connectedTurns()
    #expect(!tracker.idle) // Silence proves nothing: its hooks may not be installed.
    tracker.adopt(sessionID: "conversation", midTurn: false) // SessionStart: up at its prompt.
    #expect(tracker.idle)
    tracker.receive(hook("agent-turn-start"))
    #expect(!tracker.idle)
    tracker.adopt(sessionID: "conversation", midTurn: true) // A compaction carries the turn on.
    #expect(tracker.busy && !tracker.idle)
    tracker.receive(hook("agent-turn-done"))
    #expect(tracker.idle)
    tracker.setStreamAvailable(false); tracker.setStreamAvailable(true)
    #expect(!tracker.idle) // A turn may have started unheard.
    tracker.receive(hook("agent-turn-done"))
    #expect(tracker.idle)
    tracker.bind(terminalID: "other")
    #expect(!tracker.idle) // Another shell, not heard from yet.
}

private func permission(_ type: String, _ id: String, outcome: String? = nil, terminal: String = "pty") -> ServerEvent {
    ServerEvent(type: type, projectId: nil, id: id, runId: terminal, outcome: outcome)
}

@MainActor @Test func agentTurnsKnowWhenTheAgentMayBeAskingInTheTerminal() throws {
    let tracker = connectedTurns()
    tracker.receive(hook("agent-turn-start"))
    #expect(!tracker.mayBeAsking)
    #expect(!tracker.receivePermission(permission("agent-permission", "other", terminal: "elsewhere")))
    #expect(tracker.receivePermission(permission("agent-permission", "a")))
    #expect(tracker.mayBeAsking) // Its prompt is drawn as the hook starts.
    tracker.receivePermission(permission("agent-permission-done", "a", outcome: "answered"))
    #expect(!tracker.mayBeAsking)
    tracker.receivePermission(permission("agent-permission", "b"))
    tracker.receivePermission(permission("agent-permission-done", "b", outcome: "terminal"))
    #expect(tracker.mayBeAsking) // Answered there, if at all, unheard.
    tracker.receive(hook("agent-turn-done"))
    #expect(!tracker.mayBeAsking)
    tracker.setStreamAvailable(false)
    #expect(tracker.mayBeAsking) // A request may go by unheard.
    tracker.setStreamAvailable(true)
    #expect(tracker.mayBeAsking) // And may still be up.
    tracker.receive(hook("agent-turn-start"))
    #expect(!tracker.mayBeAsking)
    tracker.promptsUnheard() // A replayed hook, after the app was not running.
    #expect(tracker.mayBeAsking)
    tracker.adopt(sessionID: "conversation", midTurn: false)
    #expect(!tracker.mayBeAsking)
}

/// A finished turn is news until the session is looked at or the next turn begins; a question the
/// agent asked is waiting on a person until it is answered.
@MainActor @Test func agentTurnsReportAFinishedTurnAndAQuestionWaitingOnAPerson() {
    let tracker = connectedTurns()
    tracker.receive(hook("agent-turn-start"))
    #expect(!tracker.finishedUnseen && !tracker.needsInput)
    tracker.receivePermission(permission("agent-permission", "a"))
    #expect(tracker.needsInput)
    tracker.receivePermission(permission("agent-permission-done", "a", outcome: "answered"))
    #expect(!tracker.needsInput)
    tracker.receivePermission(permission("agent-permission", "b"))
    tracker.receivePermission(permission("agent-permission-done", "b", outcome: "terminal"))
    #expect(tracker.needsInput, "handed to the terminal's own prompt while nobody looks, it waits there")
    tracker.acknowledge()
    #expect(!tracker.needsInput && tracker.mayBeAsking, "once looked at, the terminal's prompt is the person's to see")
    tracker.receivePermission(permission("agent-permission", "c"))
    tracker.receivePermission(permission("agent-permission-done", "c", outcome: "terminal"))
    #expect(tracker.needsInput)
    tracker.receive(hook("agent-turn-done"))
    #expect(tracker.finishedUnseen && !tracker.needsInput)
    tracker.acknowledge()
    #expect(!tracker.finishedUnseen)
    tracker.receive(hook("agent-turn-start")); tracker.receive(hook("agent-turn-done"))
    tracker.receive(hook("agent-turn-start"))
    #expect(!tracker.finishedUnseen, "a new turn is not done")
    tracker.promptsUnheard()
    #expect(!tracker.needsInput, "a prompt that may have come unheard is not known to wait")
}

/// A message sent to an agent mid-turn does not make it one that has just started.
@MainActor @Test func aMessageMidTurnKeepsSinceWhenItWorks() {
    let tracker = connectedTurns(), then = Date(timeIntervalSinceNow: -60), later = Date(timeIntervalSinceNow: -5)
    tracker.receive(hook("agent-turn-start"), at: then)
    tracker.receive(hook("agent-turn-start"), at: later)
    #expect(tracker.workingSince == then && tracker.turnStarted == later)
    tracker.receive(hook("agent-turn-done"))
    #expect(tracker.workingSince == nil)
    tracker.receive(hook("agent-turn-start"), at: later)
    #expect(tracker.workingSince == later)
}

/// A hook told again after a relaunch counts from when it was heard, not from the relaunch.
@MainActor @Test func agentTurnsToldAgainKeepTheirTime() {
    let tracker = connectedTurns(), then = Date(timeIntervalSinceNow: -259_200)
    tracker.receive(hook("agent-turn-start"), at: then)
    #expect(tracker.heardAt == then && tracker.turnStarted == then)
    var stop = hook("agent-turn-done")
    stop.completionId = "completion"
    tracker.receive(stop, at: then)
    #expect(tracker.heardAt == then && tracker.turnStarted == nil)
    tracker.acknowledge()
    #expect(tracker.completionID == "completion" && tracker.completionStartedAt == then)
    tracker.receive(hook("agent-turn-start"))
    #expect(tracker.completionID == nil && tracker.completionStartedAt == nil)
}

@MainActor @Test func mobileChatAcceptsClaudeFollowUpsButStopsForApproval() throws {
    let turns = connectedTurns()
    let driver = ClaudeDriver()
    let screen = "✻ Working… (3s · esc to interrupt)"
    #expect(try !RemoteAgentPrompt.ready(driver: driver, turns: turns, screen: screen))
    turns.receive(hook("agent-turn-start", cli: driver.cli))
    #expect(try RemoteAgentPrompt.ready(driver: driver, turns: turns, screen: screen))
    for draft in ["❯ local draft", "────────────\n❯ \n  second line\n────────────"] {
        #expect(try !RemoteAgentPrompt.ready(driver: driver, turns: turns, screen: draft))
    }
    turns.receivePermission(permission("agent-permission", "approval"))
    #expect(throws: BackendError.self) {
        try RemoteAgentPrompt.ready(driver: driver, turns: turns, screen: screen)
    }
    turns.receive(hook("agent-turn-done", cli: driver.cli))
    #expect(try RemoteAgentPrompt.ready(driver: driver, turns: turns, screen: "❯ "))
}

@MainActor @Test func mobileChatChecksTheActualPromptBeforeTheFirstTurnAndAfterReconnect() throws {
    let turns = connectedTurns()
    let input = "› Ask Codex to do anything\n  GPT-6.3 Astra low · work"
    func ready(_ text: String?) throws -> Bool {
        try RemoteAgentPrompt.ready(driver: CodexDriver(), turns: turns, screen: text)
    }
    #expect(!turns.idle)
    #expect(try ready(input))
    #expect(try !ready("Starting…"))
    #expect(try !ready("› existing draft"))
    #expect(try RemoteAgentPrompt.ready(driver: ClaudeDriver(), turns: turns, screen: "────────────\n❯ \n────────────"))
    turns.setStreamAvailable(false)
    #expect(throws: BackendError.self) { try ready(input) }
    turns.setStreamAvailable(true)
    #expect(turns.mayBeAsking)
    #expect(try ready(input))
    #expect(try !ready("Continue?"))
    #expect(try !RemoteAgentPrompt.ready(driver: CodexDriver(), turns: turns, screen: "Continue?", pasted: "hello"))
    #expect(try RemoteAgentPrompt.ready(driver: CodexDriver(), turns: turns, screen: "› hello", pasted: "hello"))
    turns.receive(hook("agent-turn-start", cli: "codex"))
    #expect(try ready("• Working (2s • esc to interrupt)\n" + input))
    #expect(try ready("Working…"))
    for screen in ["Continue?", "› different", "› hello\nContinue?"] {
        #expect(try !RemoteAgentPrompt.ready(driver: CodexDriver(), turns: turns, screen: screen, pasted: "hello"))
    }
    #expect(try RemoteAgentPrompt.ready(driver: ClaudeDriver(), turns: turns,
        screen: "────────────\n❯ hello\n────────────", pasted: "hello"))
    #expect(throws: BackendError.self) { try ready("  \n ") }
    #expect(try ready("› previous message\n• Working (2s • esc to interrupt)"))
    #expect(try !ready("› existing draft"))
    for text in [nil, "pasted"] as [String?] {
        #expect(throws: BackendError.self) {
            try RemoteAgentPrompt.ready(driver: CodexDriver(), turns: turns, screen: "Working…",
                                        transcriptAsking: true, pasted: text)
        }
    }
    #expect(try !ready("› \n  existing local text"))
    #expect(try !ready("› \n\n  existing local text\n  GPT-6.3 Astra · work"))
    let numbered = "› 1. fix it\n  2. test it"
    #expect(throws: BackendError.self) { try ready(numbered) }
    #expect(try RemoteAgentPrompt.ready(driver: CodexDriver(), turns: turns, screen: numbered,
                                        pasted: "1. fix it\n2. test it"))
    #expect(throws: BackendError.self) {
        try RemoteAgentPrompt.ready(driver: CodexDriver(), turns: turns, screen: numbered, pasted: "1. fix it\n2. stop")
    }
    #expect(try ready("• Working (12s • esc to interrupt)\n› \n  GPT-6.3 Astra · work"))
    #expect(throws: BackendError.self) { try ready("› 1. Save\n  2. Cancel\n  enter select · esc back") }
    #expect(throws: BackendError.self) { try ready("❯ 1. Yes\n  2. No") }
    turns.receivePermission(permission("agent-permission", "approval"))
    #expect(throws: BackendError.self) { try ready(input) }
    turns.receive(hook("agent-turn-done", cli: "codex"))
    #expect(try !ready("› existing draft"))
    #expect(try RemoteAgentPrompt.ready(driver: CodexDriver(), turns: turns, screen: "› pasted draft", pasted: "pasted draft"))
    #expect(throws: BackendError.self) { try ready("› 1. Save\n  2. Cancel\n  enter select · esc back") }
    #expect(throws: BackendError.self) { try ready("❯ 1. Yes\n  2. No") }
    #expect(throws: BackendError.self) { try ready(nil) }
}

/// A screen that cannot be read may hide a question, so it is never taken for one without.
@MainActor @Test func aScreenThatCannotBeReadIsNoScreen() {
    for unread in [nil, "", " \n\n  "] as [String?] { #expect(RemoteAgentPrompt.rows(unread) == nil) }
    #expect(RemoteAgentPrompt.rows("\n❯ a draft") == ["", "❯ a draft"])
}

/// A phone's message is typed as one from the Mac's own chat is: a question or a list stops it, and nothing else does.
@MainActor @Test func aPhonesMessageStopsForAQuestionAlone() {
    let turns = connectedTurns(), footer = ["", "  GPT-6.3 Astra high · ~/work", "  ← for agents · ? for shortcuts"]
    var seen = false
    func asks(_ rows: [String], by driver: any AgentDriver = CodexDriver(), transcript: Bool = false, atPrompt: Bool = false, typed: String? = nil) -> Bool {
        RemoteAgentPrompt.asks(driver: driver, turns: turns, rows: rows, transcriptAsking: transcript, atPrompt: atPrompt, promptSeen: &seen, typed: typed)
    }
    let menu = ["› 1. Save", "  2. Cancel", "  enter select · esc back"], rule = String(repeating: "─", count: 60)
    // What was left at the prompt, a screen being redrawn, or none read.
    for rows in [["› Is this all done yet?"] + footer, ["Working…"], []] { #expect(!asks(rows)) }
    #expect(!asks([rule, "❯ a draft", rule], by: ClaudeDriver()))
    #expect(asks(menu) && asks(["❯ 1. Yes", "  2. No"], by: ClaudeDriver()))
    seen = false
    #expect(asks(["Continue?"], transcript: true) && !asks(["Continue?"], transcript: true, atPrompt: true))
    #expect(!asks(["› 1. fix it", "  2. test it"] + footer, typed: "1. fix it\n2. test it"))
    #expect(asks(menu, typed: "hello"))
    // One may have been missed: the agent's own prompt on the screen says there is none, for the rest of the message too.
    turns.promptsUnheard()
    #expect(asks(["› a draft"] + footer))
    #expect(!asks(["› Ask Codex to do anything"] + footer) && seen)
    #expect(!asks(["› hello"] + footer, typed: "hello"))
    // One just asked may not be drawn yet.
    seen = false
    turns.receivePermission(permission("agent-permission", "approval"))
    #expect(asks(["› Ask Codex to do anything"] + footer) && !seen)
}
