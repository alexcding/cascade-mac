import Foundation

@MainActor enum RemoteAgentPrompt {
    struct Status: Encodable {
        let runId: String
        let agentPgid: Int32
        let ready, screenWorking, draft: Bool
        let revision: String
        let busy, asking: Bool
        /// Between turns, by its hooks or its transcript: Claude's hooks do not tell of an interrupt.
        let atPrompt: Bool
    }

    /// Destructive handoffs require the CLI's positively identified empty, idle composer.
    static func canLeave(driver: any AgentDriver, screen: String) -> Bool {
        let rows = screen.components(separatedBy: "\n")
        return driver.promptLine(rows) == .idle && !driver.hasPromptDraft(rows)
            && driver.menuReader?(rows) == nil && !TerminalText.hasMenu(in: rows, excludingPaste: nil)
    }

    /// The terminal's rows; nil for a screen that could not be read or has nothing on it, which may hide a question.
    static func rows(_ screen: String?) -> [String]? {
        guard let screen, !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return screen.components(separatedBy: "\n")
    }

    /// Whether the terminal shows a question or a list now, told as the Mac's own chat tells it
    /// (`TranscriptChatModel.asksNow`). `promptSeen` is kept from one look of a message to the next: what is typed
    /// hides the prompt that showed any question over.
    static func asks(driver: any AgentDriver, turns: AgentTurnTracker, rows: [String], transcriptAsking: Bool,
                     atPrompt: Bool, promptSeen: inout Bool, typed: String?) -> Bool {
        let told = transcriptAsking || turns.mayBeAsking
        if driver.promptLine(rows) != nil {
            // One just asked may not be drawn yet.
            if told, let heard = turns.heardAt, Date().timeIntervalSince(heard) < 2 { return !atPrompt }
            promptSeen = true
            return false
        }
        if told, !atPrompt, !promptSeen { return true }
        if typed == nil, driver.menuReader?(rows) != nil { return true }
        return TerminalText.hasMenu(in: rows, excludingPaste: typed)
    }

    /// The transcript shows the agent back at its prompt after `began`, which no hook tells of an interrupt.
    static func returned(_ transcript: AgentTranscript?, since began: Date?) -> Bool {
        guard let ended = TranscriptTurn.parse(transcript?.atPrompt) else { return false }
        return began.map { ended > $0 } ?? true
    }

    /// A new agent may show its input line before any turn hook fires.
    /// After paste that line may contain text. Always veto a menu or question,
    /// even when a previous hook said the terminal was idle.
    static func ready(driver: any AgentDriver, turns: AgentTurnTracker, screen: String?,
                      transcriptAsking: Bool = false, pasted: String? = nil) throws -> Bool {
        guard turns.streamAvailable, let screen, !screen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BackendError.operation(String(localized: "The Mac can’t check the terminal right now. Try again when it reconnects."))
        }
        let rows = screen.components(separatedBy: "\n")
        guard !transcriptAsking, !turns.needsInput, driver.menuReader?(rows) == nil,
              !TerminalText.hasMenu(in: rows, excludingPaste: pasted) else {
            throw BackendError.operation(String(localized: "Check Terminal for a question or menu before sending."))
        }
        if let pasted {
            // A paste replaces the placeholder. A bare question or a different
            // draft must never inherit permission to press Return from a hook.
            guard let draft = driver.composerText(rows) else { return false }
            func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }
            return !words(pasted).isEmpty && words(draft) == words(pasted)
        }
        if driver.hasPromptDraft(rows) { return false }
        // During a known turn the CLI accepts follow-ups itself. Its input
        // placeholder can disappear while it redraws or shows queued input.
        if !turns.mayBeAsking, turns.busy || turns.idle { return true }
        // A reconnect marks prompts as possibly missed until the next turn.
        // That uncertainty can only be resolved by seeing the CLI input line.
        if turns.mayBeAsking, let heard = turns.heardAt, Date().timeIntervalSince(heard) < 2 {
            throw BackendError.operation(String(localized: "Check Terminal for a question before sending."))
        }
        return driver.promptLine(rows) != nil
    }
}
