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

    /// What was pasted of a message so far: its words, and its files as they are typed.
    struct Pasted: Equatable { let text: String, files: [String] }

    /// Destructive handoffs require the CLI's positively identified empty, idle composer.
    static func canLeave(driver: any AgentDriver, screen: String) -> Bool {
        let rows = screen.components(separatedBy: "\n")
        return driver.promptLine(rows) == .idle && !driver.hasPromptDraft(rows)
            && driver.menuReader?(rows) == nil && !TerminalText.hasMenu(in: rows, excludingPaste: nil)
    }

    /// A new agent may show its input line before any turn hook fires.
    /// After paste that line may contain text. Always veto a menu or question,
    /// even when a previous hook said the terminal was idle.
    static func ready(driver: any AgentDriver, turns: AgentTurnTracker, screen: String?,
                      transcriptAsking: Bool = false, pasted: String? = nil, files: [String] = []) throws -> Bool {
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
            if !files.isEmpty { return holds(draft, files: files, text: pasted) }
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

    /// Whether the agent's box has each file and the words, and nothing else. A picture it took shows as `[Image #1]`, any
    /// other file as its path, which a row's end may break.
    private static func holds(_ draft: String, files: [String], text: String) -> Bool {
        func bare(_ text: String) -> String { text.filter { !$0.isWhitespace } }
        var left = bare(draft)
        for file in files {
            guard let place = left.range(of: bare(file)) ?? left.firstRange(of: /\[Image#\d+\]/) else { return false }
            left.removeSubrange(place)
        }
        return left == bare(text)
    }
}
