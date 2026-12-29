import AppKit
import Testing
@testable import Cascade

/// A prompt that takes keys as the CLIs do, with nothing of a terminal round it.
@MainActor private final class PretendPrompt {
    var text = "" { didSet { if oldValue != text { cursor = text.count } } }
    private(set) var cursor = 0
    /// A question is up in its place.
    var asks = false
    private(set) var keys = [String]()
    /// This many writes from now, one is refused.
    var refuses = 0

    func press(_ key: String) { edit { $0.insert(contentsOf: key, at: $0.index($0.startIndex, offsetBy: cursor)); return cursor + key.count } }
    func left(_ count: Int) { cursor = max(0, cursor - count) }
    private func edit(_ change: (inout String) -> Int) { var next = text; let place = change(&next); text = next; cursor = place }

    func type(_ data: String) throws {
        if refuses > 0 { refuses -= 1; if refuses == 0 { throw PtyError.inputBusy } }
        guard !asks else { throw PtyError.inputBusy }
        keys.append(data)
        if data.hasPrefix("\u{1b}[200~") { press(String(data.dropFirst(6).dropLast(6))) }
        else if data.hasPrefix("\u{1b}[C") { cursor = min(text.count, cursor + data.count { $0 == "C" }) }
        else { for _ in data where cursor > 0 { edit { $0.remove(at: $0.index($0.startIndex, offsetBy: cursor - 1)); return cursor - 1 } } }
    }
    func mirror(_ input: SessionInput, turns: @escaping () -> Bool = { false }) -> PromptMirror {
        let mirror = PromptMirror(input: input, prompt: .init(
            read: { [self] _ in asks ? nil : text }, type: { [self] in try type($0) },
            keysToEnd: { String(repeating: "\u{1b}[C", count: $0.count) }))
        mirror.begin(turns: turns)
        return mirror
    }
}

@MainActor private func soon(sourceLocation: SourceLocation = #_sourceLocation, _ what: () -> Bool) async throws {
    let until = ContinuousClock.now + .seconds(60)
    while !what(), .now < until { try await Task.sleep(for: .milliseconds(5)) }
    #expect(what(), sourceLocation: sourceLocation)
}

@MainActor @Suite(.timeLimit(.minutes(2))) struct PromptMirrorTests {
    @Test func theDraftAndTheAgentsPromptAreTheSame() async throws {
        let input = SessionInput(), prompt = PretendPrompt(), mirror = prompt.mirror(input)
        input.text = "fix the test"
        try await soon { prompt.text == "fix the test" }
        // Only what changed is typed.
        input.text = "fix the tests, please"
        try await soon { prompt.text == "fix the tests, please" }
        #expect(prompt.keys.last?.contains("s, please") == true && !prompt.keys.contains { $0.contains("\u{7f}") })
        // Written in the terminal, in the middle of it.
        prompt.left(8)
        prompt.press(" now")
        mirror.typedThere()
        try await soon { input.text == "fix the tests now, please" }
        input.text = "another\n\nof three lines"
        try await soon { prompt.text == "another\n\nof three lines" }
        // Sent there: it goes everywhere.
        prompt.text = ""
        mirror.typedThere()
        try await soon { input.text.isEmpty }
    }

    @Test func theLaterOfTwoChangesIsKept() async throws {
        let input = SessionInput(), prompt = PretendPrompt(), mirror = prompt.mirror(input)
        input.text = "one"
        try await soon { prompt.text == "one" }
        prompt.press("!")
        mirror.typedThere()
        input.text = "two"
        try await soon { prompt.text == "two" }
        #expect(input.text == "two")
        input.text = "three"
        try await Task.sleep(for: .milliseconds(50))
        prompt.press(" there")
        mirror.typedThere()
        try await soon { input.text == "two there" }
        #expect(prompt.text == "two there")
    }

    @Test func aMessageIsTypedIntoAnEmptyPrompt() async throws {
        let input = SessionInput(), prompt = PretendPrompt(), mirror = prompt.mirror(input)
        input.text = "send me"
        try await soon { prompt.text == "send me" }
        await mirror.hold()
        #expect(prompt.text.isEmpty && input.text == "send me")
        // It did not go, and is there as it was typed: not written a second time.
        prompt.press("send me")
        let keys = prompt.keys.count
        mirror.release()
        try await Task.sleep(for: .milliseconds(700))
        #expect(prompt.text == "send me" && prompt.keys.count == keys)
        // It went.
        await mirror.hold()
        #expect(prompt.text.isEmpty)
        input.text = ""
        mirror.release()
        input.text = "the next"
        try await soon { prompt.text == "the next" }
    }

    /// Its keys refused part of the way, as by a person's in the terminal, or it sent just then.
    @Test func aDraftCutShortIsWrittenAnewAndNeverSentTwice() async throws {
        let input = SessionInput(), prompt = PretendPrompt(), mirror = prompt.mirror(input)
        let long = Array(repeating: "some words", count: 50).joined(separator: " ")
        prompt.refuses = 3
        input.text = long
        try await soon { prompt.text == long && prompt.refuses == 0 }
        input.text = ""
        try await soon { prompt.text.isEmpty }
        input.text = long
        try await soon { !prompt.text.isEmpty }
        await mirror.hold()
        #expect(prompt.text.isEmpty)
        mirror.release()
    }

    @Test func anAgentStartedAnewHasTheDraft() async throws {
        let input = SessionInput(), prompt = PretendPrompt(), mirror = prompt.mirror(input)
        input.text = "fix the test"
        try await soon { prompt.text == "fix the test" }
        prompt.asks = true
        prompt.text = ""
        mirror.renew()
        try await Task.sleep(for: .milliseconds(400))
        prompt.asks = false
        try await soon { prompt.text == "fix the test" }
        #expect(input.text == "fix the test")
        // Emptied with nobody at the keys, and the draft changed since: all of it is typed.
        prompt.text = ""
        input.text = "fix the tests"
        try await soon { prompt.text == "fix the tests" }
    }

    @Test func aQuestionInItsPlaceIsNotTypedAt() async throws {
        let input = SessionInput(), prompt = PretendPrompt(), turn = AgentTurnTracker()
        let mirror = prompt.mirror(input, turns: { turn.streamAvailable })
        prompt.asks = true
        input.text = "yes"
        await mirror.hold()
        mirror.release()
        try await Task.sleep(for: .milliseconds(700))
        #expect(prompt.keys.isEmpty)
        // Answered, and the turn over: the draft is there again.
        prompt.asks = false
        turn.setStreamAvailable(!turn.streamAvailable)
        try await soon { prompt.text == "yes" }
    }

    @Test func aDraftNotShownThereIsNotTakenForWhatIsTypedThere() async throws {
        let input = SessionInput(), prompt = PretendPrompt(), mirror = prompt.mirror(input)
        let long = String(repeating: "a line of a log\n", count: 40)
        input.text = long
        try await Task.sleep(for: .milliseconds(500))
        prompt.press("y")
        mirror.typedThere()
        try await Task.sleep(for: .seconds(1))
        #expect(input.text == long && prompt.text == "y")
        input.text = long + "more"
        try await Task.sleep(for: .milliseconds(700))
        #expect(prompt.text == "y")
        prompt.text = ""
        mirror.typedThere()
        input.text = "short"
        try await soon { prompt.text == "short" }
    }

    @Test func whatACommandLineWouldOpenIsNotShownThere() async throws {
        for draft in ["/model", "!ls", "see @src", "use $skill", "1. one\n2. two", String(repeating: "a", count: 1001), "a\u{1b}b"] {
            #expect(PromptMirror.shown(draft).isEmpty, "\(draft)")
        }
        #expect(PromptMirror.shown("see @src/a.swift now") == "see @src/a.swift now")
        // Written in the terminal, a command is the draft, and stays there.
        let input = SessionInput(), prompt = PretendPrompt(), mirror = prompt.mirror(input)
        prompt.text = "/model"
        mirror.typedThere()
        try await soon { input.text == "/model" }
        try await Task.sleep(for: .milliseconds(700))
        #expect(prompt.text == "/model")
        input.text = "/compact"
        try await soon { prompt.text.isEmpty }
        #expect(input.text == "/compact")
    }
}

/// As the CLIs draw them: Claude Code 2.1.358 and Codex 0.180, 80 columns wide.
struct PromptFieldTests {
    static let rule = String(repeating: "─", count: 80)
    static func claude(_ rows: [String], x: Int, y: Int? = nil) -> TerminalScreen {
        let over = ["❯ sent before", "", "⏺ ok", "", rule]
        return .init(lines: over + rows + [rule, "  ⏵⏵ auto mode on (shift+tab to cycle)"], cursorX: x, cursorY: over.count + (y ?? rows.count - 1), cols: 80)
    }
    static func codex(_ rows: [String], x: Int, y: Int? = nil) -> TerminalScreen {
        let over = ["› sent before", "", "• ok", ""]
        return .init(lines: over + rows + ["", "  GPT-6.3 Astra default · ~/work", "  ← for agents · ? for shortcuts"], cursorX: x, cursorY: over.count + (y ?? rows.count - 1), cols: 80)
    }

    @Test func theTextOfAPromptIsReadAsItWasWritten() {
        let lines = ["first line of it", "",
                     "  some words some words some words some words some words some words some words",
                     "  some words some words some words some words some words some words some",
                     "  words some words some words some words some words some words some words",
                     "    indented", "  fifth", "", "", "  last one"]
        let text = "first line of it\n\n" + Array(repeating: "some words", count: 20).joined(separator: " ") + "\n  indented\nfifth\n\n\nlast one"
        let long = ["a" + String(repeating: "a", count: 75), "  " + String(repeating: "a", count: 24) + " tail"]
        for (read, marker, screen) in [({ ClaudeDriver().promptField($0, written: "at its start") }, "❯ ", Self.claude), ({ CodexDriver().promptField($0, written: "at its start") }, "› ", Self.codex)] as [((TerminalScreen) -> String?, String, ([String], Int, Int?) -> TerminalScreen)] {
            #expect(read(screen([marker + lines[0]] + lines.dropFirst(), 10, nil)) == text)
            #expect(read(screen([marker + long[0], long[1]], 31, nil)) == String(repeating: "a", count: 100) + " tail")
            #expect(read(screen([marker + "hello world"], 13, nil)) == "hello world")
            #expect(read(screen([marker + "see [Pasted text #1]"], 20, nil)) == nil)
            // What is suggested in an empty one has the cursor before it.
            #expect(read(screen([marker + "Try \"fix the tests\""], 2, nil)) == "")
            #expect(read(screen([marker], 2, nil)) == "")
            #expect(read(screen([marker + "at its start"], 2, nil)) == "at its start")
        }
    }

    @Test func whatIsNoPromptIsNotReadAsOne() {
        // As each asks to run a command, the cursor wherever it leaves it.
        let claude = [Self.rule, " Bash command", "", " Do you want to proceed?", " ❯ 1. Yes", "   2. No", "", " tab to amend · esc to cancel"]
        let codex = ["  $ touch /etc/x", "", "› 1. Yes, proceed (y)", "  2. No, and tell Codex what to do differently (esc)", "", "  Press enter to confirm or esc to cancel"]
        for y in 0..<8 { #expect(ClaudeDriver().promptField(.init(lines: claude, cursorX: 1, cursorY: y, cols: 80), written: "") == nil) }
        for y in 0..<6 { #expect(CodexDriver().promptField(.init(lines: codex, cursorX: 1, cursorY: y, cols: 80), written: "") == nil) }
        var part = Self.claude(["❯ words"], x: 7)
        part = .init(lines: part.lines.map { $0 == Self.rule ? "─── ↑ 8 more " + Self.rule.dropFirst(13) : $0 }, cursorX: 7, cursorY: part.cursorY, cols: 80)
        #expect(ClaudeDriver().promptField(part, written: "") == nil)
    }
}

/// The real CLIs in the app's own terminal, started by `claude.sh` and `codex.sh` (`LivePrompt`).
@MainActor @Test(.enabled(if: LivePrompt.scripts != nil),
                 .timeLimit(.minutes(2)), arguments: ["claude", "codex"])
func aRealAgentsPromptFollowsTheDraft(cli: String) async throws {
    _ = NSApplication.shared
    let scripts = try #require(LivePrompt.scripts)
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let control = PtydClient(onEvent: { _ in })
    let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
    defer { control.close(); _ = kill(daemon, SIGTERM) }
    let terminal = TerminalSession(pairKey: "live-\(cli)", cwd: fixture.directory.path, configuration: fixture.config, shellPath: fixture.shell)
    let window = mountOffscreen(terminal)
    defer { terminal.disconnect(); window.contentView = nil; window.close() }
    await terminal.start()
    try await terminal.waitUntilReady()
    try await terminal.submit("/bin/sh \(scripts)/\(cli).sh")
    terminal.launchedAgent = cli
    func field(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<150 {
            if await terminal.promptField() == text { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("The prompt reads \(await terminal.promptField() ?? "nothing"):\n\(await terminal.liveGridText() ?? "")", sourceLocation: sourceLocation)
    }
    try await field("")
    try await Task.sleep(for: .seconds(2))
    terminal.launchedAgentForeground = try await terminal.foregroundProcess()
    terminal.mirrorPrompt(of: cli)
    terminal.promptMirror.renew()
    let long = Array(repeating: "some words", count: 30).joined(separator: " ")
    for text in ["fix the test", "fix the tests, please", "one\n\nthree\n  four", long, "中文 and é", ""] {
        terminal.chatInput.text = text
        try await field(text)
    }
    // Written there by hand, and once more from the chat.
    try #require(window.contentView as? WorkspaceTerminalView).insertText("typed in it", replacementRange: NSRange(location: NSNotFound, length: 0))
    try await soon { terminal.chatInput.text == "typed in it" }
    terminal.chatInput.text = "from the chat"
    try await field("from the chat")
    // Sent as the chat sends it: once, and nothing of the draft with it.
    try await TranscriptChatModel.typing(into: { terminal })("from the chat", [], "\r", {})
    terminal.chatInput.text = ""
    try await field("")
    try await Task.sleep(for: .seconds(2))
    #expect(terminal.chatInput.text.isEmpty)
    // Codex names the conversation after it in its footer, too.
    let rows = await terminal.liveGridText()?.components(separatedBy: "\n") ?? []
    #expect(rows.filter { $0.dropFirst(2).trimmingCharacters(in: .whitespaces) == "from the chat" }.count == 1, "\(rows.joined(separator: "\n"))")
}
