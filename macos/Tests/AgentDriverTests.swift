import Foundation
import SwiftUI
import Testing
@testable import Cascade

@Suite struct AgentDriverTests {
    private let opus = AgentCatalog.Model(id: "claude-opus-5", alias: "opus", name: "Opus 5",
                                          efforts: [.init(id: "high", name: "High")], defaultEffort: "high")
    private static func levels(_ ids: [String]) -> [AgentCatalog.Effort] { ids.map { .init(id: $0, name: $0) } }
    private let astra = AgentCatalog.Model(id: "gpt-6-astra", alias: "gpt-6-astra", name: "GPT-6-Astra",
                                           efforts: levels(["low", "medium", "high", "xhigh", "max", "ultra"]), defaultEffort: "medium")
    private let older = AgentCatalog.Model(id: "gpt-5.5", alias: "gpt-5.5", name: "GPT-5.5",
                                           efforts: levels(["low", "medium", "high", "xhigh"]), defaultEffort: "medium")

    @Test func aPresetWithNoEffortRunsAtAnyLevelNoOtherPresetNames() {
        let catalog = AgentCatalog(models: [opus, astra])
        let loose = AgentSelection(model: "opus", effort: nil), fixed = AgentSelection(model: "claude-opus-5", effort: "high")
        let running = AgentSelection(model: "claude-opus-5", effort: "medium")
        #expect(catalog.selection(loose, isRunning: running, among: [AgentPreset(selection: loose)]))
        #expect(!catalog.selection(AgentSelection(model: "gpt-6-astra", effort: nil), isRunning: running, among: []),
                "Another model is not running")
        let both = [AgentPreset(selection: loose), AgentPreset(selection: fixed)]
        let atHigh = AgentSelection(model: "claude-opus-5", effort: "high")
        #expect(catalog.selection(fixed, isRunning: atHigh, among: both))
        #expect(!catalog.selection(loose, isRunning: atHigh, among: both), "The preset that names the level is the one running")
        #expect(catalog.selection(loose, isRunning: running, among: both))
    }

    @Test func claudeSwitchesAtItsPromptByAlias() throws {
        let driver = AgentDrivers.driver(for: nil)
        let catalog = AgentCatalog(models: [opus])
        #expect(driver.cli == "claude")
        #expect(try driver.switchInputs(to: opus, effort: "high", in: catalog) == [.line("/model opus"), .line("/effort high")])
        #expect(try driver.switchInputs(to: opus, effort: nil, in: catalog) == [.line("/model opus"), .line("/effort auto")],
                "No effort hands the level back to Claude")
        let haiku = AgentCatalog.Model(id: "claude-haiku-4-5", alias: "haiku", name: "Haiku 4.5", efforts: [], defaultEffort: nil)
        #expect(try driver.switchInputs(to: haiku, effort: nil, in: catalog) == [.line("/model haiku")])
    }

    /// The launch line goes through the terminal's shell, which fills in the port file and run id.
    private static func shellWords(_ line: String) throws -> [String] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "for word in " + line + "; do printf '%s\\0' \"$word\"; done"]
        process.environment = ["CASCADE_PORT_FILE": "/Data Dir/.server-port", "CASCADE_RUN_ID": "run-1"]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return output.split(separator: "\0", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    @Test func bothAgentsAreGivenTheGatewayThroughTheProxy() throws {
        let proxy = "/Apps/Cas\"ca$de.app/cascade-mcp-proxy.sh"
        let claude = try Self.shellWords(
            SessionAgent.claude.command(sessionID: "id-1", fresh: true, prompt: "Fix the build", gatewayProxy: proxy) ?? "")
        let flag = try #require(claude.first { $0.hasPrefix("--mcp-config=") })
        // One value, joined: the option is variadic, and the prompt after it must stay the prompt.
        #expect(claude.last == "Fix the build")
        let config = try JSONSerialization.jsonObject(with: Data(flag.dropFirst("--mcp-config=".count).utf8)) as? [String: Any]
        let server = (config?["mcpServers"] as? [String: Any])?["cascade"] as? [String: Any]
        #expect(server?["command"] as? String == "/bin/sh")
        #expect(server?["args"] as? [String] == [proxy, "/Data Dir/.server-port", "run-1"])

        let codex = try Self.shellWords(SessionAgent.codex.command(sessionID: nil, gatewayProxy: proxy) ?? "")
        #expect(codex.contains(#"mcp_servers.cascade.command="/bin/sh""#))
        #expect(codex.contains(#"mcp_servers.cascade.args=["/Apps/Cas\"ca$de.app/cascade-mcp-proxy.sh","/Data Dir/.server-port","run-1"]"#))
        #expect(SessionAgent.claude.command(sessionID: "id-1")?.contains("--mcp-config") == false, "Only when asked")
    }

    @Test func claudeLaunchCarriesTheStatusLineWithoutTouchingUserSettings() throws {
        let line = AgentStatusLine(script: "/Apps/Cascade Dev.app/it's.sh", taskID: "task-1")
        let command = ClaudeDriver().launchCommand(sessionID: "new", fresh: true, selection: nil, effort: nil, statusLine: line)
        #expect(command.hasPrefix("claude --session-id 'new' --settings '"))
        // Undo the shell quoting: what Claude receives must be the JSON naming the wrapper and task.
        let quoted = String(command.dropFirst("claude --session-id 'new' --settings ".count))
        let json = String(quoted.dropFirst().dropLast()).replacingOccurrences(of: "'\"'\"'", with: "'")
        let value = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: Any]])
        #expect(value["statusLine"]?["type"] as? String == "command")
        #expect(value["statusLine"]?["command"] as? String == "/bin/sh '/Apps/Cascade Dev.app/it'\"'\"'s.sh' 'task-1'")
        // Laid out to the terminal's width, and Claude Code does not rerun it on a resize.
        #expect(value["statusLine"]?["refreshInterval"] as? Int == AgentStatusLine.refreshInterval)
    }

    /// Settings' switch, on by default: a Codex session the app launches, resumes or forks asks no
    /// permission, so no prompt stops it; turned off, Codex asks as its own config says.
    @Test func codexRunsWithYoloUnlessSettingsTurnsItOff() throws {
        var codex = CodexDriver(); codex.userConfig = { nil }; codex.yolo = { true }
        #expect(try Self.shellWords(codex.launchCommand(sessionID: nil, fresh: true, selection: nil, effort: nil, statusLine: nil))
                == ["codex", "--yolo"])
        #expect(try Self.shellWords(codex.launchCommand(sessionID: "019a", fresh: false, selection: nil, effort: nil, statusLine: nil))
                == ["codex", "resume", "019a", "--yolo"])
        #expect(try Self.shellWords(codex.forkCommand(from: "019a", in: "/r/b", sessionID: nil, statusLine: nil))
                == ["codex", "fork", "-C", "/r/b", "019a", "--yolo"])
        codex.yolo = { false }
        #expect(!codex.launchCommand(sessionID: "019a", fresh: false, selection: nil, effort: nil, statusLine: nil).contains("--yolo"))
        #expect(!codex.forkCommand(from: "019a", in: "/r/b", sessionID: nil, statusLine: nil).contains("--yolo"))
        // Nothing stored is on. A store of its own: other tests read the app's while this runs.
        let suite = "codex-yolo-\(UUID().uuidString)", defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(CodexDriver.readsYolo(defaults))
        defaults.set(false, forKey: CodexDriver.yoloKey)
        #expect(!CodexDriver.readsYolo(defaults))
    }

    /// Codex's own footer shows no context by default: a launch the app makes asks it for one, for
    /// that launch alone, unless the person's `config.toml` chose a footer of its own.
    @Test func codexLaunchShowsContextInItsFooterUnlessThePersonChoseOne() throws {
        let line = AgentStatusLine(script: "/Apps/Cascade.app/s.sh", taskID: "task-1")
        let footer = #"tui.status_line=["model-with-reasoning","context-used","git-branch"]"#
        var codex = CodexDriver(); codex.yolo = { false }
        codex.userConfig = { "model = \"gpt\"\n[tui]\nsidebar_width_percent = 24\n" }
        let launch = try Self.shellWords(codex.launchCommand(sessionID: "019a", fresh: false, selection: nil, effort: nil, statusLine: line))
        #expect(Array(launch.prefix(3)) == ["codex", "resume", "019a"])
        #expect(Array(launch.suffix(2)) == ["-c", footer])
        let fork = try Self.shellWords(codex.forkCommand(from: "019a-old", in: "/r/b", sessionID: nil, statusLine: line))
        #expect(fork == ["codex", "fork", "-C", "/r/b", "019a-old", "-c", footer])
        // No config file, or one that cannot be read, chose nothing.
        var bare = CodexDriver(); bare.userConfig = { nil }; bare.yolo = { false }
        #expect(try Self.shellWords(bare.launchCommand(sessionID: nil, fresh: true, selection: nil, effort: nil, statusLine: line))
                == ["codex", "-c", footer])
        // Only when the app asks, as it does for every session it launches.
        #expect(!codex.launchCommand(sessionID: nil, fresh: true, selection: nil, effort: nil, statusLine: nil).contains("status_line"))

        for chosen in ["[tui]\nstatus_line = [\"git-branch\"]", "tui.status_line = []",
                       "tui = { status_line = [\"context-remaining\"] }", "[ tui ]\n\"status_line\" = []",
                       // A comment after the header, a value over several lines before it, the profile chosen.
                       "[tui] # mine\nstatus_line = [\"git-branch\"]",
                       "notify = [\n  \"a\",\n  [\"b\"],\n]\n[tui]\nstatus_line = [\n  \"git-branch\",\n]",
                       "profile = \"fast\" # quick\n[profiles.fast.tui]\nstatus_line = []"] {
            codex.userConfig = { chosen }
            #expect(!codex.launchCommand(sessionID: nil, fresh: true, selection: nil, effort: nil, statusLine: line).contains("status_line"),
                    "\(chosen)")
        }
        for notChosen in ["[profiles.fast.tui]\nstatus_line = []", "# tui.status_line = []", "[tui.model_availability_nux]\nx = 1",
                          "[tui]\nnotify = [\n  \"[x] status_line = 1\",\n]", "[[tui]]\nstatus_line = []", ""] {
            #expect(!CodexDriver.choosesFooter(notChosen), "\(notChosen)")
        }
    }

    /// A fork's first launch copies the source's conversation under the fork's own id, and still
    /// takes the composer's prompt; without a source it is an ordinary launch.
    @Test func aForkLaunchCopiesTheSourceConversationUnderItsOwnID() {
        let claude = SessionAgent.claude.command(sessionID: "new", fresh: true,
                                                 forking: ("/h/.claude/projects/-r-a/old's.jsonl", "/r/b"))
        #expect(claude == "claude --session-id 'new' --fork-session --resume '/h/.claude/projects/-r-a/old'\"'\"'s.jsonl'")
        // Codex would otherwise offer the source's directory, and default to it.
        #expect(SessionAgent.codex.command(sessionID: nil, fresh: true, prompt: "go on", forking: ("019a-old", "/r/b 2"))
                == "codex fork -C '/r/b 2' '019a-old'\(CodexDriver.readsYolo() ? " --yolo" : "") 'go on'")
        #expect(SessionAgent.claude.command(sessionID: "new", fresh: true, forking: nil) == "claude --session-id 'new'")
        #expect(SessionAgent.shell.command(sessionID: nil, forking: ("old", "/r/b")) == nil)
        // A handoff is read from its file by the shell, as one argument with any prompt after it.
        #expect(SessionAgent.claude.command(sessionID: "own", handoff: "/d/it's.md")
            == #"claude --resume 'own' "$(cat '/d/it'"'"'s.md')""#)
        #expect(SessionAgent.claude.command(sessionID: "new", fresh: true, prompt: "go on", handoff: "/d/h.md")
            == #"claude --session-id 'new' "$(cat '/d/h.md')"$'\n\ngo on'"#)
        // Whether the source is still there is asked of the conversation it names.
        #expect(ClaudeDriver().forkedConversation("/h/.claude/projects/-r-a/0f3c-old.jsonl") == "0f3c-old")
        #expect(CodexDriver().forkedConversation("019a-old") == "019a-old")
    }

    /// The rows as Codex 0.155 draws them: models in catalog order, the ordinary levels, then
    /// "More reasoning…" holding Max and Ultra.
    @Test func codexSwitchesByChoosingRowsInItsPickerAndNeverPressesReturnThere() throws {
        let driver = AgentDrivers.driver(for: "codex")
        let catalog = AgentCatalog(models: [astra, older])
        #expect(try driver.switchInputs(to: older, effort: "high", in: catalog) == [.line("/model"), .key("2"), .key("3")])
        #expect(try driver.switchInputs(to: astra, effort: "ultra", in: catalog) == [.line("/model"), .key("1"), .key("5"), .key("2")])
        #expect(try driver.switchInputs(to: astra, effort: nil, in: catalog) == [.line("/model"), .key("1"), .key("2")])
        #expect(throws: (any Error).self) { try driver.switchInputs(to: older, effort: "max", in: catalog) }
        #expect(throws: (any Error).self) { try driver.switchInputs(to: opus, effort: "high", in: catalog) }
    }

    @Test func presetsDropGoneModelsAndFallBackToTheCatalogWhenNoneAreLeft() {
        let catalog = AgentCatalog(models: [opus, astra])
        var list = AgentPresetList()
        #expect(list.resolved(in: catalog).map(\.selection) == [.init(model: "claude-opus-5", effort: "high"), .init(model: "gpt-6-astra", effort: "medium")])
        // The stand-ins are the same rows on every render.
        #expect(list.resolved(in: catalog) == list.resolved(in: catalog))
        let kept = AgentPreset(selection: .init(model: "opus", effort: "high"),
                               shortcut: AgentShortcut(key: "1", command: true, control: true))
        list.presets = [kept, AgentPreset(selection: .init(model: "retired-model", effort: "low"))]
        #expect(list.resolved(in: catalog) == [kept])
        list.presets = [AgentPreset(selection: .init(model: "retired-model", effort: "low"))]
        #expect(list.resolved(in: catalog).count == 2)
        list.presets = [kept]
        #expect(AgentPresetList(rawValue: list.rawValue) == list)
        #expect(kept.shortcut?.title == "⌃⌘1")
        #expect(kept.shortcut?.keyboardShortcut == KeyboardShortcut("1", modifiers: [.command, .control]))
    }
}
