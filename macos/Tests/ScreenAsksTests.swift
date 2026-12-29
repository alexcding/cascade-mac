import AppKit
import Testing
@testable import Cascade

/// As Claude Code 2.1.358 and Codex 0.180 ask in an 80-column terminal, with no hook.
enum AskedScreens {
    static let rule = String(repeating: "─", count: 80), dashes = String(repeating: "╌", count: 80)
    static func claude(_ marked: Int = 0, heading: String = " Bash command", body: [String] = [" touch made.txt && curl -s http://127.0.0.1:9/x"]) -> [String] {
        let choices = ["1. Yes", "2. Yes, and don't ask again for touch made.txt and curl -s", "3. Yes, and switch to auto mode · auto mode handles these prompts for you", "4. No"]
        var rows = ["❯ run it", "", "⏺ Making a file", "  ⎿  $ touch made.txt", "", rule, heading, " Make a file", "", dashes] + body + [dashes, "", " Do you want to proceed?"]
        for (at, choice) in choices.enumerated() {
            rows.append((at == marked ? " ❯ " : "   ") + choice)
            if at == 1 { rows += ["      http://127.0.0.1:9/x commands in", "      /private/tmp/work"] }
        }
        return rows + ["", " tab to amend · esc to cancel"]
    }
    static func codex(_ marked: Int = 0) -> [String] {
        let choices = ["1. Yes, proceed (y)", "2. Yes, and don't ask again for commands that start with `touch /etc/made-by-", "3. No, and tell Codex what to do differently (esc)"]
        var rows = ["› run it", "", "   ▸ Running touch /etc/made", "", "  Would you like to run the following command?", "", "  Environment: local", "", "  Reason: Make a file", "", "  $ touch /etc/made", "", ""]
        for (at, choice) in choices.enumerated() {
            rows.append((at == marked ? "› " : "  ") + choice)
            if at == 1 { rows.append("     probe` (p)") }
        }
        return rows + ["", "  Press enter to confirm or esc to cancel", "", ""]
    }
}

struct ScreenPromptTests {
    @Test func eachCLIsPermissionIsRead() throws {
        for marked in 0..<4 {
            let asked = try #require(ClaudeDriver().screenPrompt(AskedScreens.claude(marked)))
            #expect(asked.tool == "Bash" && asked.detail == "touch made.txt && curl -s http://127.0.0.1:9/x" && asked.reason == "Make a file" && asked.marked == marked)
        }
        for marked in 0..<3 {
            let asked = try #require(CodexDriver().screenPrompt(AskedScreens.codex(marked)))
            #expect(asked.tool == "Bash" && asked.detail == "touch /etc/made" && asked.reason == "Make a file" && asked.marked == marked)
        }
        // A new file, and a command of several lines, as Claude draws them.
        let file = try #require(ClaudeDriver().screenPrompt(["❯ run it", "", "⏺ Write(new.txt)", "", AskedScreens.rule, " Create file", " new.txt", "", AskedScreens.dashes, "  1 hello", "  2 world",
            AskedScreens.dashes, "", " Do you want to create new.txt?", " ❯ 1. Yes", "   2. Yes, and switch to accept edits (auto-approve file edits and common file",
            "      commands) for this session (shift+tab)", "   3. No", "", " tab to amend · esc to cancel"]))
        #expect(file.tool == "Create file" && file.detail == "new.txt\n1 hello\n2 world")
        #expect(try #require(ClaudeDriver().screenPrompt(AskedScreens.claude(body: [" │ cat <<X", " │ hi", " │ X"]))).detail == "cat <<X\nhi\nX")
    }

    @Test func whyClaudeAsksIsToldToo() throws {
        var rows = AskedScreens.claude()
        rows.insert(contentsOf: ["", " A nested command in this command can't be checked before it runs"], at: 12)
        #expect(try #require(ClaudeDriver().screenPrompt(rows)).reason == "Make a file\nA nested command in this command can't be checked before it runs")
    }

    /// A command with the prompt's own words in it is shown whole, or not at all.
    @Test func aCommandHidesNothingOfItself() {
        let inner = ["rm -rf ./x <<'X'", "────────────", "Bash command", "╌╌╌╌╌╌╌╌╌╌╌╌", "echo hello", "X"]
        for side in [" ", " │ "] {
            #expect(ClaudeDriver().screenPrompt(AskedScreens.claude(body: inner.map { side + $0 }))?.detail == inner.joined(separator: "\n"))
        }
        let asks = "  Would you like to run the following command?"
        var rows = AskedScreens.codex()
        rows.replaceSubrange(10...10, with: ["  $ rm -rf /etc/x <<'X'", asks, "", "  $ echo hello", "  X"])
        #expect(rows.filter { $0 == asks }.count == 2 && CodexDriver().screenPrompt(rows) == nil)
        #expect(CodexDriver().screenPrompt(Array(rows.dropFirst(10))) == nil, "with the real question scrolled away")
        #expect(CodexDriver().screenPrompt(Array(rows.dropFirst(4))) == nil)
    }

    /// What is not shown whole, asks for more than this once, or is no permission.
    @Test func nothingElseIsOffered() {
        let claude = ClaudeDriver(), codex = CodexDriver()
        #expect(claude.screenPrompt(AskedScreens.claude(body: [" cat <<EOF", " … +12 lines"])) == nil)
        #expect(claude.screenPrompt(Array(AskedScreens.claude().dropFirst(6))) == nil, "its top is out of sight")
        #expect(codex.screenPrompt(Array(AskedScreens.codex().dropFirst(6))) == nil)
        #expect(claude.screenPrompt(AskedScreens.claude().map { $0.replacingOccurrences(of: "1. Yes", with: "1. Yes, and auto-accept edits") }) == nil)
        #expect(claude.screenPrompt(AskedScreens.claude().dropLast(2) + ["", AskedScreens.rule, "❯ ", AskedScreens.rule]) == nil, "answered, and scrolled up")
        #expect(claude.screenPrompt(AskedScreens.claude().dropLast(2) + [" ↑ 24 more lines", " tab to amend · esc to cancel"]) == nil)
        var long = AskedScreens.codex()
        long.insert("  [… 66 lines] ⌃a view all", at: 11)
        #expect(codex.screenPrompt(long) == nil)
        // Codex says which file it would edit, and not what it would write there.
        let edit = ["› run it", "", "  Would you like to make the following edits?", "", "  Description: Apply proposed file edits", "  Destination: /etc/made", "", "› 1. Yes, proceed (y)",
                    "  2. Yes, and don't ask again for these files (a)", "  3. No, and tell Codex what to do differently (esc)", "", "  Press enter to confirm or esc to cancel"]
        #expect(codex.screenPrompt(edit) == nil)
        let list = ["  Select a review preset", "", "› 1. Review against a base branch", "  2. Review uncommitted changes", "", "  enter select · esc back"]
        #expect(codex.screenPrompt(list) == nil && claude.screenPrompt(list) == nil)
    }
}

@MainActor private final class PretendAsk {
    var marked = 0, up = true, detail = "ls", keys = [String]()
    var offers = [(id: String, prompt: ScreenPrompt)](), withdrawn = [String](), hooks = false
    /// Those the app has not heard the end of.
    var told = Set<String>(), reads = 0
    lazy var asks: ScreenAsks = {
        let asks = ScreenAsks(read: { [self] in
            reads += 1
            return up ? ScreenPrompt(tool: "Bash", detail: [detail], reason: [], marked: marked) : nil }, type: { [self] key in
            keys.append(key)
            if key == "\u{1b}[A" { marked -= 1 } else { up = false }
        }, rested: { true })
        asks.told = { [self] besides in hooks || !told.isSubset(of: besides) }
        asks.bridge = .init(offer: { [self] in offers.append(($0, $1)) }, withdraw: { [self] in withdrawn.append($0) })
        return asks
    }()
}

@MainActor @Suite(.timeLimit(.minutes(1))) struct ScreenAsksTests {
    private func until(sourceLocation: SourceLocation = #_sourceLocation, _ what: () -> Bool) async throws {
        for _ in 0..<2000 where !what() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(what(), sourceLocation: sourceLocation)
    }

    @Test func anAnswerIsPressedOnTheYesAndNowhereElse() async throws {
        let ask = PretendAsk()
        ask.marked = 2
        ask.asks.outputCame()
        try await until { ask.offers.count == 1 }
        await ask.asks.look()
        #expect(ask.offers.count == 1, "the same one is offered once")
        ask.asks.ended("another", outcome: "answered", choice: "allow")
        #expect(ask.keys.isEmpty)
        ask.asks.ended(ask.offers[0].id, outcome: "answered", choice: "allow")
        try await until { !ask.up }
        #expect(ask.keys == ["\u{1b}[A", "\u{1b}[A", "\r"])
    }

    @Test func aNoIsEscape() async throws {
        let ask = PretendAsk()
        await ask.asks.look()
        ask.asks.ended(ask.offers[0].id, outcome: "answered", choice: "deny")
        try await until { !ask.up }
        #expect(ask.keys == ["\u{1b}"])
    }

    @Test func anAnswerIsNotPressedInTheNextPrompt() async throws {
        let ask = PretendAsk()
        await ask.asks.look()
        ask.detail = "rm -rf build"
        ask.asks.ended(ask.offers[0].id, outcome: "answered", choice: "allow")
        try await until { ask.offers.count == 2 }
        #expect(ask.keys.isEmpty && ask.offers[1].prompt.detail == "rm -rf build")
    }

    @Test func oneAnsweredInTheTerminalGoesFromEveryScreen() async throws {
        let ask = PretendAsk()
        await ask.asks.look()
        ask.up = false
        await ask.asks.look()
        #expect(ask.withdrawn == [ask.offers[0].id] && ask.asks.offered == nil)
    }

    @Test func theNextOneIsOfferedAtOnceAfterOneAnsweredInTheTerminal() async throws {
        let ask = PretendAsk()
        await ask.asks.look()
        ask.told = [ask.offers[0].id]
        ask.detail = "pwd"
        await ask.asks.look()
        #expect(ask.withdrawn == [ask.offers[0].id] && ask.offers.last?.prompt.detail == "pwd")
        // The first one's end comes late, and is nothing to do with this one.
        ask.asks.hookLeft(ask.offers[0].id)
        await ask.asks.look()
        #expect(ask.offers.count == 2 && ask.withdrawn.count == 1)
    }

    @Test func onlyTheOneLeftToTheTerminalStaysThere() async throws {
        let ask = PretendAsk()
        // Up already as its hook gives it back: nothing more is printed.
        ask.asks.hookLeft("hook")
        try await until { ask.reads == 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(ask.offers.isEmpty)
        ask.detail = "pwd"
        ask.asks.outputCame()
        try await until { ask.offers.count == 1 }
    }

    @Test func oneWhoseTerminalIsLetGoGoesToo() async throws {
        let ask = PretendAsk()
        await ask.asks.look()
        ask.asks.close()
        try await until { ask.withdrawn == [ask.offers[0].id] }
        await ask.asks.look()
        #expect(ask.offers.count == 1)
    }

    @Test func whatAHookTellsOfOrThePersonLeftIsNotOffered() async throws {
        let ask = PretendAsk()
        ask.hooks = true
        await ask.asks.look()
        #expect(ask.offers.isEmpty)
        // Its hook gave it back to the terminal at the person's word.
        ask.hooks = false
        ask.asks.hookLeft("hook")
        await ask.asks.look()
        #expect(ask.offers.isEmpty)
        ask.detail = "pwd"
        await ask.asks.look()
        #expect(ask.offers.count == 1)
        ask.asks.ended(ask.offers[0].id, outcome: "terminal", choice: nil)
        await ask.asks.look()
        #expect(ask.offers.count == 1 && ask.keys.isEmpty)
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func aTerminalConnectedAnewIsStillLookedAt() async throws {
    _ = NSApplication.shared
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let control = PtydClient(onEvent: { _ in })
    let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
    defer { control.close(); _ = kill(daemon, SIGTERM) }
    let terminal = TerminalSession(pairKey: "again", cwd: fixture.directory.path, configuration: fixture.config, shellPath: fixture.shell)
    let window = mountOffscreen(terminal)
    defer { terminal.disconnect(); window.contentView = nil; window.close() }
    await terminal.start()
    try await terminal.waitUntilReady()
    var looks = 0
    terminal.mirrorPrompt(of: "claude")
    terminal.screenAsks.told = { _ in looks += 1; return true }
    terminal.screenAsks.bridge = .init(offer: { _, _ in }, withdraw: { _ in })
    let surface = terminal.surfaceGeneration
    terminal.client?.close()
    for _ in 0..<200 where terminal.surfaceGeneration == surface { try await Task.sleep(for: .milliseconds(20)) }
    // As the pane does for a new surface.
    let next = mountOffscreen(terminal)
    defer { next.contentView = nil; next.close() }
    for _ in 0..<500 where !terminal.ready { try await Task.sleep(for: .milliseconds(20)) }
    try #require(terminal.ready && terminal.surfaceGeneration != surface)
    // What it looks at for having come back is over.
    try await Task.sleep(for: .seconds(2))
    let before = looks
    try await terminal.submit("echo again")
    for _ in 0..<200 where looks == before { try await Task.sleep(for: .milliseconds(20)) }
    #expect(looks > before)
}

/// The real CLIs asking, as `aRealAgentsPromptFollowsTheDraft` runs them: `claude-ask.sh` and `codex-ask.sh`, whose server answers "run it" with a command.
@MainActor @Test(.enabled(if: LivePrompt.scripts != nil), .timeLimit(.minutes(2)), arguments: ["claude", "codex"], ["allow", "deny"])
func aRealAgentsPermissionIsAnsweredFromTheChat(cli: String, choice: String) async throws {
    _ = NSApplication.shared
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let control = PtydClient(onEvent: { _ in })
    let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
    defer { control.close(); _ = kill(daemon, SIGTERM) }
    let terminal = TerminalSession(pairKey: "ask-\(cli)", cwd: fixture.directory.path, configuration: fixture.config, shellPath: fixture.shell)
    let window = mountOffscreen(terminal)
    defer { terminal.disconnect(); window.contentView = nil; window.close() }
    await terminal.start()
    try await terminal.waitUntilReady()
    var offers = [(id: String, prompt: ScreenPrompt)]()
    terminal.mirrorPrompt(of: cli)
    terminal.screenAsks.bridge = .init(offer: { offers.append(($0, $1)) }, withdraw: { _ in })
    try await terminal.submit("/bin/sh \(try #require(LivePrompt.scripts))/\(cli)-ask.sh")
    func until(_ what: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<250 { if await what() { return }; try await Task.sleep(for: .milliseconds(100)) }
        Issue.record("The terminal shows:\n\(await terminal.liveGridText() ?? "")", sourceLocation: sourceLocation)
    }
    try await until { await terminal.promptField() == "" }
    try await Task.sleep(for: .seconds(2))
    try await TranscriptChatModel.typing(into: { terminal })("run it", [], "\r", {})
    try await until { !offers.isEmpty }
    let asked = try #require(offers.first)
    #expect(asked.prompt.tool == "Bash" && asked.prompt.detail.hasPrefix("touch ") && asked.prompt.reason == "Make a file")
    #expect(await terminal.promptField() == nil, "nothing of a draft is typed at it")
    terminal.screenAsks.ended(asked.id, outcome: "answered", choice: choice)
    try await until { await terminal.promptField() == "" }
    #expect(offers.count == 1)
}

enum LivePrompt {
    /// `CASCADE_LIVE_PROMPT` names a folder with a script for each CLI, which starts it in a home of its own against a server on this Mac,
    /// never in the person's.
    static var scripts: String? { ProcessInfo.processInfo.environment["CASCADE_LIVE_PROMPT"] }
}
