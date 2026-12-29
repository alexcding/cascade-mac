import Foundation

/// A list or a prompt an agent's CLI has up in its terminal in place of its own prompt, as `/review`
/// opens one after another in Codex, read from the terminal's rows (`AgentDriver.menuReader`). Unlike an
/// approval or a question, no hook tells of it, so the terminal's text is all there is to go by.
struct AgentMenu: Equatable, Sendable {
    struct Choice: Equatable, Sendable {
        let label: String
        var detail: String? = nil
    }
    enum Kind: Equatable, Sendable {
        /// Return picks the choice the marker is on.
        case choices
        /// Return sends what was written.
        case text
        /// A screen with keys of its own, which only the terminal can show.
        case other
    }
    var kind: Kind
    var title = ""
    var detail: String? = nil
    var choices: [Choice] = []
    /// The choice its marker is on; none when nothing matches.
    var marked: Int? = nil
    /// What its search or its prompt says while it is empty; nil for a list that is not searched.
    var placeholder: String? = nil
    /// What was written there.
    var written = ""
    /// There are choices over or under the ones shown.
    var before = false, after = false

    /// The same list whichever choice is marked, so a key pressed for one is never pressed in another.
    func isSame(as other: AgentMenu) -> Bool {
        kind == other.kind && title == other.title && detail == other.detail
    }
}

/// A CLI's own empty prompt as its terminal shows it, and whether it works meanwhile.
enum AgentPromptLine: Sendable { case idle, working }

/// Codex's lists: a title, what it says of it, its search when it has one, the choices with `›` at one,
/// and at the very foot of the screen the keys it takes, which is how one is told from its conversation.
enum CodexMenu {
    static func read(_ rows: [String]) -> AgentMenu? {
        guard let foot = rows.lastIndex(where: { !text($0).isEmpty }) else { return nil }
        let keys = text(rows[foot])
        guard ["esc back", "esc close", "esc cancel"].contains(where: keys.hasSuffix) else { return nil }
        let body = Array(rows[..<foot])
        let menu = switch keys {
        case "enter select · esc back": choices(body)
        case "enter submit · esc back": prompt(body)
        default: nil as AgentMenu?
        }
        return menu ?? AgentMenu(kind: .other)
    }

    static func hasDraft(_ rows: [String]) -> Bool {
        guard let index = rows.lastIndex(where: { $0.hasPrefix("›") }) else { return false }
        // Previous messages also have a marker, above the live status line.
        if rows[(index + 1)...].contains(where: { $0.hasPrefix("• Working") && $0.contains("esc to interrupt") }) {
            return false
        }
        if promptLine(rows) != nil { return false }
        return composerText(rows).map { !$0.isEmpty } ?? false
    }

    static func composerText(_ rows: [String]) -> String? {
        guard let index = rows.lastIndex(where: { $0.hasPrefix("›") }) else { return nil }
        // A draft may start with one or more line breaks. Only exclude the
        // CLI's own footer when it is the last nonempty row.
        var continuation = rows[(index + 1)...].map(text).filter { !$0.isEmpty }
        if continuation.last?.hasPrefix("← for agents") == true { continuation.removeLast() }
        if let last = continuation.last,
           last == "? for shortcuts" || (last.lowercased().hasPrefix("gpt-") && last.contains(" · "))
            || compactFooter(last, after: index, in: rows) {
            continuation.removeLast()
        }
        // Codex 0.180 has a rule over its box and one under it.
        if continuation.last.map(isRule) == true { continuation.removeLast() }
        return ([text(String(rows[index].dropFirst()))] + continuation).joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// "Would you like to run the following command?", its reason, and the command after `$`. An edit is not in what it asks, so it stays the
    /// terminal's. The command is drawn as the question is, and may hold the same words: so the question must be there once, and
    /// something of the conversation over it, which alone starts at the terminal's edge, to say that its top is in sight.
    static func asked(_ rows: [String]) -> ScreenPrompt? {
        guard let (over, marked) = ScreenPrompt.asked(in: rows, yes: "Yes, proceed (y)") else { return nil }
        let questions = over.indices.filter { text(over[$0]).hasPrefix("Would you like to ") }
        guard questions.count == 1, let question = questions.first, text(over[question]) == "Would you like to run the following command?",
              over[..<question].contains(where: { !text($0).isEmpty && !$0.hasPrefix(" ") }) else { return nil }
        let body = over[(question + 1)...]
        guard let command = body.firstIndex(where: { text($0).hasPrefix("$ ") }) else { return nil }
        let reason = body[..<command].map(text).filter { !$0.hasPrefix("Environment: ") }
            .map { $0.hasPrefix("Reason: ") ? String($0.dropFirst(8)) : $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        return ScreenPrompt(tool: "Bash", detail: [String(text(body[command]).dropFirst(2))] + body[(command + 1)...], reason: [reason], marked: marked)
    }

    /// From its marker to the empty row, or the rule, over its footer.
    static func field(_ screen: TerminalScreen, written: String) -> String? {
        let rows = screen.lines
        guard rows.indices.contains(screen.cursorY), let at = rows[...screen.cursorY].lastIndex(where: { $0.hasPrefix("›") }),
              read(rows) == nil, let foot = rows.lastIndex(where: { !text($0).isEmpty }), !text(rows[foot]).hasSuffix("esc to cancel"),
              let end = rows[..<foot].lastIndex(where: { text($0).isEmpty || isRule(text($0)) }), end > screen.cursorY else { return nil }
        return PromptField.text(rows[at..<end], cursor: (screen.cursorX, screen.cursorY), room: screen.cols - 5, written: written)
    }

    /// In a narrow pane only the model and effort may fit. Require the empty row
    /// separating the footer from the input so a model name in a draft stays text.
    private static func compactFooter(_ last: String, after prompt: Int, in rows: [String]) -> Bool {
        guard let end = rows.lastIndex(where: { text($0) == last }), end > prompt + 1,
              text(rows[end - 1]).isEmpty || isRule(text(rows[end - 1])) else { return false }
        return last.wholeMatch(of: /GPT-[0-9.]+(?: [A-Za-z0-9-]+)? (?:low|medium|high|xhigh)/) != nil
    }

    /// Its own empty prompt is up, where what is typed is a message, whether a turn is under way or not. Before
    /// its first one a new conversation tells of this no other way; what Codex asks looks nothing like it.
    static func promptLine(_ rows: [String]) -> AgentPromptLine? {
        let shown = rows.filter { !text($0).isEmpty }.suffix(12)
        guard let prompt = shown.last(where: { $0.hasPrefix("›") }),
              composerText(rows) == text(String(prompt.dropFirst())) else { return nil }
        // Codex draws faint moving dots about it, in Braille.
        let words = String(String.UnicodeScalarView(prompt.dropFirst().unicodeScalars.map { (0x2800...0x28ff).contains($0.value) ? " " : $0 }))
        guard text(words) == "Ask Codex to do anything" else { return nil }
        return shown.contains { $0.contains("esc to interrupt") } ? .working : .idle
    }

    private static func isRule(_ row: String) -> Bool { row.count >= 10 && row.allSatisfy { $0 == "─" } }
    private static func text(_ row: String) -> String { row.trimmingCharacters(in: .whitespaces) }
    /// What Codex writes in an empty field.
    private static func isPlaceholder(_ text: String) -> Bool { text.hasPrefix("Type ") }

    /// The rows written together that end at or over `end`, at most two empty ones away.
    private static func block(_ rows: [String], endingAt end: Int) -> Range<Int>? {
        var last = end
        while last >= 0, end - last <= 2, text(rows[last]).isEmpty { last -= 1 }
        guard last >= 0, !text(rows[last]).isEmpty else { return nil }
        var first = last
        while first > 0, !text(rows[first - 1]).isEmpty { first -= 1 }
        return first..<last + 1
    }

    private static func named(_ kind: AgentMenu.Kind, by rows: ArraySlice<String>) -> AgentMenu {
        let rest = rows.dropFirst().map(text).joined(separator: " ")
        return AgentMenu(kind: kind, title: rows.first.map(text) ?? "", detail: rest.isEmpty ? nil : rest)
    }

    private static func prompt(_ rows: [String]) -> AgentMenu? {
        guard let start = rows.lastIndex(where: { $0.hasPrefix("›") }), let title = block(rows, endingAt: start - 1) else { return nil }
        var menu = named(.text, by: rows[title])
        let written = rows[start...].map { String($0.dropFirst(2)) }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if isPlaceholder(written) { menu.placeholder = written } else { menu.written = written; menu.placeholder = "" }
        return menu
    }

    private static func choices(_ rows: [String]) -> AgentMenu? {
        guard let list = block(rows, endingAt: rows.count - 1) else { return nil }
        var choices: [(choice: AgentMenu.Choice, number: Int?)] = [], marked: Int?, before = false, after = false, numbered = false
        for row in rows[list] {
            let line = text(row)
            if line == "↑" { before = true; continue }
            if line == "↓" { after = true; continue }
            let mark = row.hasPrefix("›")
            // "2. Review uncommitted changes", what it says of itself two spaces on.
            let parts = String(row.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            let number = parts.prefix { $0.isNumber }
            if !number.isEmpty, parts.dropFirst(number.count).hasPrefix(". ") {
                numbered = true
                let said = parts.dropFirst(number.count + 2)
                let gap = said.range(of: "  ")
                choices.append((.init(label: String(said[..<(gap?.lowerBound ?? said.endIndex)]).trimmingCharacters(in: .whitespaces),
                                      detail: gap.map { said[$0.upperBound...].trimmingCharacters(in: .whitespaces) }), Int(number)))
            } else if numbered, !mark, !choices.isEmpty {
                // The rest of a choice too long for its row.
                let last = choices.count - 1
                choices[last].choice.detail = [choices[last].choice.detail, line].compactMap { $0 }.joined(separator: " ")
            } else {
                choices.append((.init(label: mark ? parts : line), nil))
            }
            if mark { marked = choices.count - 1 }
        }
        var over = list.lowerBound - 1
        // The arrow stands where the empty row over the list was, right under the search.
        if before, let arrow = rows[list].firstIndex(where: { text($0) == "↑" }) {
            over = arrow - 1
            // Rows over the arrow in the same block are the search, not choices.
            choices.removeFirst(min(arrow - list.lowerBound, choices.count))
            marked = marked.map { $0 - (arrow - list.lowerBound) }
        }
        guard let near = block(rows, endingAt: over) else { return nil }
        // A search is one row of its own between the title and the choices.
        if !numbered, near.count == 1, near.lowerBound > 0, let title = block(rows, endingAt: near.lowerBound - 1),
           near.lowerBound - title.upperBound <= 1 {
            var menu = named(.choices, by: rows[title])
            let search = text(rows[near.lowerBound])
            if isPlaceholder(search) { menu.placeholder = search } else { menu.placeholder = ""; menu.written = search }
            // Without a marker the row says that nothing matches.
            if let marked { menu.choices = choices.map(\.choice); menu.marked = marked }
            menu.before = before; menu.after = after
            return menu
        }
        guard let marked, choices.indices.contains(marked) else { return nil }
        var menu = named(.choices, by: rows[near])
        menu.choices = choices.map(\.choice); menu.marked = marked
        menu.before = before; menu.after = after
        return menu
    }
}
