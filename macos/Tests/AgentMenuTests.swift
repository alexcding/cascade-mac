import Foundation
import Testing

/// Codex's screens as Codex 0.180.0 drew them after `/review`.
private enum Screens {
    static let conversation = ["• You ran printf \"one", "  └ one", "    two", "", "  Worked for <1s • 9:18 PM", "", "", ""]
    static let presets = conversation + [
        "  Select a review preset", "", "", "› 1. Review against a base branch  (PR Style)", "  2. Review uncommitted changes",
        "  3. Review a commit", "  4. Custom review instructions", "", "  enter select · esc back"]
    static let branches = conversation + [
        "  Select a base branch", "  Current branch: work", "", "  Type to search branches", "", "› main", "  feature/a", "  work", "",
        "  enter select · esc back"]
    static let scrolled = conversation + [
        "  Select a base branch", "  Current branch: work", "", "  Type to search branches", "↑", "  feature/a", "  topic/number-1",
        "› topic/number-2", "↓", "  enter select · esc back"]
    static let nothing = conversation + [
        "  Select a base branch", "  Current branch: work", "", "  zzzz", "", "no matches", "", "  enter select · esc back"]
    static let commits = ["  Select a commit to review", "", "  Type to search commits", "", "› Three change", "  Two change", "", "  enter select · esc back"]
    static let instructions = ["  Custom review instructions", "", "› Type instructions and press Enter", "", "  enter submit · esc back"]
    static let models = [
        "  Select Model and Effort", "", "", "› 1. GPT-6.3 Astra (current)  Our most capable and intuitive model.",
        "  2. GPT-6.2 Astra            Previous generation model for complex", "                              coding.", "↓",
        "  enter select · esc back"]
    static let effort = ["  Select Reasoning Level for GPT-6.3 Astra", "", "› 1. Low (default)  Fast", "  2. Medium  Balanced", "",
                         "  enter default · s session · esc back"]
    static let prompt = conversation + ["› Ask Codex to do anything", "", "  GPT-6.3 Astra low · ~/work", "  ← for agents · ? for shortcuts"]
}

@Test func codexsReviewListsAreRead() throws {
    let presets = try #require(CodexMenu.read(Screens.presets))
    #expect(presets.kind == .choices && presets.title == "Select a review preset" && presets.placeholder == nil && presets.marked == 0)
    #expect(presets.choices == [.init(label: "Review against a base branch", detail: "(PR Style)"), .init(label: "Review uncommitted changes"),
                                .init(label: "Review a commit"), .init(label: "Custom review instructions")])
    let branches = try #require(CodexMenu.read(Screens.branches))
    #expect(branches.title == "Select a base branch" && branches.detail == "Current branch: work")
    #expect(branches.placeholder == "Type to search branches" && branches.written.isEmpty && !branches.before && !branches.after)
    #expect(branches.choices.map(\.label) == ["main", "feature/a", "work"] && branches.marked == 0)
    let scrolled = try #require(CodexMenu.read(Screens.scrolled))
    #expect(scrolled.title == "Select a base branch" && scrolled.before && scrolled.after)
    #expect(scrolled.choices.map(\.label) == ["feature/a", "topic/number-1", "topic/number-2"] && scrolled.marked == 2)
    let nothing = try #require(CodexMenu.read(Screens.nothing))
    #expect(nothing.kind == .choices && nothing.choices.isEmpty && nothing.marked == nil && nothing.written == "zzzz")
    let commits = try #require(CodexMenu.read(Screens.commits))
    #expect(commits.title == "Select a commit to review" && commits.detail == nil && commits.choices.map(\.label) == ["Three change", "Two change"])
    let text = try #require(CodexMenu.read(Screens.instructions))
    #expect(text.kind == .text && text.title == "Custom review instructions" && text.written.isEmpty)
}

@Test func codexsOtherScreensAreTold() throws {
    let models = try #require(CodexMenu.read(Screens.models))
    #expect(models.choices.count == 2 && models.after && models.choices[1].detail == "Previous generation model for complex coding.")
    // Return there does more than pick: it is the terminal's to show.
    #expect(CodexMenu.read(Screens.effort)?.kind == .other)
    #expect(CodexMenu.read(Screens.prompt) == nil && CodexMenu.read([]) == nil)
    // A list Codex wrote in its answer is no menu.
    #expect(CodexMenu.read(["1. enter select · esc back", "2. two"] + Screens.prompt) == nil)
}

@Test func codexsOwnEmptyPromptIsTold() {
    #expect(CodexMenu.promptLine(Screens.prompt) == .idle)
    #expect(CodexMenu.promptLine(["›⠁Ask Codex to do anything⡀        ⠈", "  GPT-6.3 Astra low · work"]) == .idle)
    #expect(CodexMenu.promptLine(["• Working (2s • esc to interrupt)", "", "› Ask Codex to do anything", "  GPT-6.3 Astra low · work"]) == .working)
    #expect(CodexMenu.promptLine(["› hello", "  GPT-6.3 Astra low · work"]) == nil)
    #expect(CodexMenu.promptLine(Screens.presets) == nil && CodexMenu.promptLine(Screens.instructions) == nil)
}

/// A terminal with Codex's review lists, that answers its keys as Codex does.
@MainActor private final class FakeCodex {
    enum Screen { case prompt, presets, branches, text }
    var screen = Screen.presets
    var marked = 0
    var query = "", written = ""
    var keys: [String] = []
    /// What was picked or sent at last.
    var chosen: String?
    let window = 4
    var branches = ["main", "a/very/long/branch-that-wraps", "feature/a", "topic/1", "topic/2", "topic/3"]

    private var presets: [String] { ["Review against a base branch", "Review uncommitted changes", "Review a commit", "Custom review instructions"] }
    private var listed: [String] { screen == .presets ? presets : branches.filter { query.isEmpty || $0.contains(query) } }

    var rows: [String] {
        switch screen {
        case .prompt: return Screens.prompt
        case .text:
            return ["  Custom review instructions", "", "› " + (written.isEmpty ? "Type instructions and press Enter" : written), "", "  enter submit · esc back"]
        case .presets:
            return ["  Select a review preset", ""] + presets.enumerated().map { "\($0 == marked ? "›" : " ") \($0 + 1). \($1)" } + ["", "  enter select · esc back"]
        case .branches:
            let first = max(0, marked - window + 1), shown = listed.enumerated().dropFirst(first).prefix(window)
            let list = shown.flatMap { index, name -> [String] in
                let row = "\(index == marked ? "›" : " ") \(name)"
                return name.hasSuffix("wraps") ? [row, "  rest-of-the-name"] : [row]
            }
            return ["  Select a base branch", "  Current branch: work", "", "  " + (query.isEmpty ? "Type to search branches" : query), first > 0 ? "↑" : ""]
                + (listed.isEmpty ? ["no matches"] : list) + [first + window < listed.count ? "↓" : "", "  enter select · esc back"]
        }
    }

    func write(_ text: String) {
        keys.append(text)
        switch text {
        case "\u{1b}[B": marked = (marked + 1) % max(1, listed.count)
        case "\u{1b}[A": marked = (marked + listed.count - 1) % max(1, listed.count)
        case "\u{1b}": (screen, marked, query) = (screen == .presets ? .prompt : .presets, 0, "")
        case "\r":
            if screen == .text { chosen = written; screen = .prompt; return }
            let pick = listed[marked]
            switch (screen, marked) {
            case (.presets, 0): (screen, marked) = (.branches, 0)
            case (.presets, 3): screen = .text
            default: chosen = pick; screen = .prompt
            }
        default:
            if screen == .text { written += text.replacingOccurrences(of: "\u{1b}[200~", with: "").replacingOccurrences(of: "\u{1b}[201~", with: "") } else {
                for character in text { if character == "\u{7f}" { query = String(query.dropLast()) } else { query.append(character) } }
                marked = 0
            }
        }
    }

    func model() -> AgentMenuModel {
        AgentMenuModel(read: CodexMenu.read, rows: { self.rows }, write: { self.write($0) })
    }
}

@MainActor private func until(_ condition: () -> Bool) async throws {
    for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    try #require(condition())
}

@MainActor @Test func aReviewIsPickedFromTheChatByTheTerminalsKeys() async throws {
    let codex = FakeCodex(), menus = codex.model()
    await menus.look()
    #expect(menus.menu?.title == "Select a review preset")
    menus.pick(0)
    try await until { menus.menu?.title == "Select a base branch" && !menus.acting }
    // The search is the terminal's own, and takes back what is taken out.
    menus.search("topix")
    menus.search("topic/2")
    try await until { menus.menu?.choices.map(\.label) == ["topic/2"] }
    #expect(codex.query == "topic/2")
    menus.search("")
    try await until { codex.query.isEmpty && menus.menu?.choices.count ?? 0 > 1 }
    // Arrows, then Return right behind them: what they came to is picked.
    menus.move(1)
    menus.move(1)
    menus.pick()
    try await until { menus.menu == nil && !menus.acting }
    #expect(codex.chosen == "feature/a" && menus.error == nil)
}

@MainActor @Test func aLongListIsScrolledAndTheRestOfALongNameIsItsOwnChoice() async throws {
    let codex = FakeCodex(), menus = codex.model()
    codex.screen = .branches
    await menus.look()
    #expect(menus.menu?.choices.map(\.label) == ["main", "a/very/long/branch-that-wraps", "rest-of-the-name", "feature/a", "topic/1"] && menus.menu?.after == true)
    menus.more(1)
    try await until { menus.menu?.choices.last?.label == "topic/3" }
    #expect(codex.marked == 5 && menus.menu?.after == false && menus.menu?.before == true)
    menus.more(-1)
    try await until { menus.menu?.choices.first?.label == "main" }
    let row = try #require(menus.menu?.choices.firstIndex { $0.label == "rest-of-the-name" })
    menus.pick(row)
    try await until { menus.menu == nil && !menus.acting }
    #expect(codex.chosen == "a/very/long/branch-that-wraps")
}

@MainActor @Test func reviewInstructionsAreSentAndEscapeGoesBack() async throws {
    let codex = FakeCodex(), menus = codex.model()
    await menus.look()
    menus.pick(3)
    try await until { menus.menu?.kind == .text && !menus.acting }
    menus.back()
    try await until { menus.menu?.title == "Select a review preset" && !menus.acting }
    menus.pick(3)
    try await until { menus.menu?.kind == .text && !menus.acting }
    menus.submit("Look at the tests")
    try await until { menus.menu == nil && !menus.acting }
    #expect(codex.chosen == "Look at the tests")
}

@MainActor @Test func aListThatChangedInTheTerminalIsNotPickedFrom() async throws {
    let codex = FakeCodex(), menus = codex.model()
    codex.screen = .branches
    await menus.look()
    codex.branches.insert("another", at: 0)
    menus.pick(0)
    try await until { menus.error != nil && !menus.acting }
    #expect(codex.chosen == nil && !codex.keys.contains("\r") && menus.menu?.choices.first?.label == "another")
}

/// Voice control acting on its own may not choose from an agent's list: it could be one of permissions.
@MainActor @Test func anUnattendedActionPicksNothingFromAList() async throws {
    struct Refused: Error {}
    let codex = FakeCodex(), menus = AgentMenuModel(read: CodexMenu.read, rows: { codex.rows }, write: { codex.write($0) }, permit: { throw Refused() })
    await menus.look()
    menus.pick(1)
    menus.move(1)
    try await Task.sleep(for: .milliseconds(150))
    #expect(codex.keys.isEmpty && menus.error != nil && !menus.acting)
}

@MainActor @Test func delayedTerminalDraftChecksTheProcessAndMenuAgainBeforeReturn() async throws {
    let agent = TerminalSession.ForegroundProcess(atShell: false, process: "codex", pgid: 99)
    let target = TerminalSession.DraftDestination(run: "run", surface: UUID(), process: agent, agent: CodexDriver().cli)
    try target.validate(agent, launched: agent, asking: false, rows: Screens.prompt)
    await Task.yield()
    let shell = TerminalSession.ForegroundProcess(atShell: true, process: "", pgid: 1)
    let replacement = TerminalSession.ForegroundProcess(atShell: false, process: "codex", pgid: 101)
    for current in [shell, replacement] {
        #expect(throws: DictationFailure.self) {
            try target.validate(current, launched: agent, asking: false, rows: Screens.prompt)
        }
    }
    for rows in [Screens.presets, Screens.instructions] {
        #expect(throws: DictationFailure.self) {
            try target.validate(agent, launched: agent, asking: false, rows: rows)
        }
    }
    #expect(throws: DictationFailure.self) {
        try target.validate(agent, launched: agent, asking: true, rows: Screens.prompt)
    }
}
