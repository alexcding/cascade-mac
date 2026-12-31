import AppKit

/// The model and effort a new session's agent starts on, as its Start page chose them. Either may be
/// absent, which leaves it to the CLI.
struct AgentLaunchChoice: Equatable, Sendable {
    var model: AgentCatalog.Model?
    var effort: String?
}

extension AgentCatalog {
    /// Whether `selection` is what the agent is running. One with no effort leaves it to the CLI,
    /// so whatever level the CLI reports is its, unless another preset names that very level.
    func selection(_ selection: AgentSelection, isRunning running: AgentSelection, among presets: [AgentPreset]) -> Bool {
        let runningModel = model(running.model)?.id ?? running.model
        func sameModel(_ other: AgentSelection) -> Bool { model(other.model)?.id == runningModel }
        guard sameModel(selection) else { return false }
        if selection.effort == running.effort { return true }
        return selection.effort == nil
            && !presets.contains { sameModel($0.selection) && $0.selection.effort == running.effort }
    }
}

/// One thing typed at a running agent.
enum AgentInput: Equatable, Sendable {
    /// Text entered at its prompt, followed by Return: a slash command.
    case line(String)
    /// A bare key press, with no Return: a choice in a menu the agent has opened.
    case key(String)
}

/// Where Claude Code should send its status line, so the app can read the real context window.
struct AgentStatusLine: Equatable, Sendable {
    let script: String
    let taskID: String
    /// Seconds between runs besides Claude Code's own; the backend installs the same.
    static let refreshInterval = 2
}

/// One per agent CLI. Everything the app does differently between CLIs is behind this: how a
/// session is launched, how its model is switched, what its conversation commands are called, and
/// how the app draws it. The rest of the app holds a driver and never asks which CLI it is. What
/// the backend knows of a CLI comes with its transcript instead (`AgentProfile`); the backend's
/// registry lists the same CLIs (`every_cli_the_native_app_starts_is_known_here`).
protocol AgentDriver: Sendable {
    var accountProvider: AccountProvider { get }
    func withAccount(_ chosen: SessionAccount) -> any AgentDriver
    /// Its id: what sessions, hooks and requests carry, and the backend's `Agent` answers to.
    var cli: String { get }
    /// Its name, as a person knows it.
    var name: String { get }
    /// The one-word form, for tight columns and pickers.
    var shortName: String { get }
    /// What the chat's empty message field reads.
    var chatPlaceholder: String { get }
    /// Its mark in the asset catalogue.
    var asset: String { get }
    /// The provider a chat session names it by (Synara's `ProviderKind`: `claudeAgent`, `codex`).
    var chatProvider: String { get }
    /// Its brand colour, 0xRRGGBB, for what is that agent's and not the app's: its usage, its used
    /// context, its sidebar dot while it works. Not a palette colour, so it does not swap with the theme; it reads on
    /// light and dark.
    var brandColor: UInt32 { get }
    /// Its mark as a character, and a list row's face for it.
    var restingGlyph: String { get }
    var markGlyphFont: NSFont { get }
    var installationGuide: URL { get }
    /// The app names its conversation at launch, so a session keeps one conversation across
    /// restarts, and the app can check the CLI still has it before resuming it.
    var namesConversationAtLaunch: Bool { get }
    /// It runs the app's status line wrapper, which is how it reports its real context window.
    var takesStatusLine: Bool { get }
    /// What to tell a person after the app updated this CLI's hooks, which it may not use until
    /// they allow the change.
    var hooksChangedNotice: String { get }
    func launchCommand(sessionID: String?, fresh: Bool, selection: AgentCatalog.Model?, effort: String?,
                       statusLine: AgentStatusLine?) -> String
    /// Starts a fork of the conversation `source` names, as this CLI's adapter in the backend gives
    /// it: a new conversation, `sessionID` when the app names it, that begins with all of the
    /// source's and works in `directory`, the fork's worktree, not the source's. The source's own
    /// conversation is left as it was.
    func forkCommand(from source: String, in directory: String, sessionID: String?, statusLine: AgentStatusLine?) -> String
    /// The arguments that give a launch the app's agent gateway (its MCP server), started through
    /// `proxy`, the app's `cascade-mcp-proxy.sh`. The terminal's shell fills in the port file and
    /// run id, so the gateway knows which terminal is calling.
    func gatewayArguments(proxy: String) -> String
    /// The conversation a fork's `source` is, so the app can ask whether the CLI still has it.
    func forkedConversation(_ source: String) -> String
    /// What to type at the running agent to move it to `model`, without leaving the conversation.
    /// Throws when the CLI has no way to get there.
    func switchInputs(to model: AgentCatalog.Model, effort: String?, in catalog: AgentCatalog) throws -> [AgentInput]
    var compactCommand: String { get }
    var clearCommand: String { get }
    /// A slash command that opens a conversation's first message is run, not read as words.
    var runsCommandAsFirstPrompt: Bool { get }
    /// Escape mid-turn puts what was queued back in the CLI's box (Codex); otherwise the first of it runs next (Claude).
    /// A chat's Stop does the same (measured with both CLIs, `docs/CHAT-COMMANDS.md`).
    var stopGivesBackQueued: Bool { get }
    /// Reads the list a command opened in the terminal, for the chat to show (`AgentMenu`); nil for a
    /// CLI whose lists the app does not know.
    var menuReader: (@Sendable ([String]) -> AgentMenu?)? { get }
    /// The CLI's own prompt, if the terminal shows it: what is typed there is a message, not an answer.
    func promptLine(_ rows: [String]) -> AgentPromptLine?
    /// A draft already in the CLI belongs to whoever typed it on the host.
    func hasPromptDraft(_ rows: [String]) -> Bool
    /// The text visible in the live composer, excluding the CLI's own decoration.
    func composerText(_ rows: [String]) -> String?
    /// What is written in its prompt, as it was written; empty for an empty one, nil where there is none or it cannot be told.
    /// `written`: what was there last, which with the cursor at its start looks as what the CLI suggests does.
    func promptField(_ screen: TerminalScreen, written: String) -> String?
    /// The permission it asks for in its terminal, with all it is for in sight; nil for anything else.
    func screenPrompt(_ rows: [String]) -> ScreenPrompt?
    /// The keys that take the cursor to the end of `text`, written in its prompt, from anywhere in it.
    func keysToEnd(of text: String) -> String
}

enum AgentDrivers {
    /// Every agent CLI the app runs, in the order it offers them. The first is the default.
    static let all: [any AgentDriver] = [ClaudeDriver(), CodexDriver()]
    static var primary: any AgentDriver { all[0] }
    /// The CLI with this id; nil for a plain shell or a CLI the app does not run.
    static func of(_ cli: String?) -> (any AgentDriver)? { all.first { $0.cli == cli } }
    /// The CLI a chat's provider runs; nil for a provider the app does not drive.
    static func of(chatProvider provider: String?) -> (any AgentDriver)? { all.first { $0.chatProvider == provider } }
    /// A session with no `cli` recorded runs the default CLI, as the backend assumes.
    static func driver(for cli: String?) -> any AgentDriver { of(cli) ?? primary }
    /// Each CLI as (id, short name), for pickers of one agent's usage.
    static var choices: [(key: String, title: String)] { all.map { ($0.cli, $0.shortName) } }
    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }
    /// `value` inside a double-quoted shell word, where the shell still expands `$NAME`.
    static func doubleQuoted(_ value: String) -> String {
        value.reduce(into: "") { out, c in
            if "\\\"$`".contains(c) { out.append("\\") }
            out.append(c)
        }
    }
    /// The gateway proxy's arguments as JSON strings, the port file and run id left to the shell.
    static func gatewayProxyArguments(_ proxy: String) -> String {
        let path = doubleQuoted(proxy.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))
        return #"\"\#(path)\",\"$CASCADE_PORT_FILE\",\"$CASCADE_RUN_ID\""#
    }
}

extension AgentDriver {
    var menuReader: (@Sendable ([String]) -> AgentMenu?)? { nil }
    func promptLine(_ rows: [String]) -> AgentPromptLine? { nil }
    var sidebarTint: NSColor {
        NSColor(srgbRed: CGFloat(brandColor >> 16 & 0xff) / 255, green: CGFloat(brandColor >> 8 & 0xff) / 255,
                blue: CGFloat(brandColor & 0xff) / 255, alpha: 1)
    }
}

struct ClaudeDriver: AgentDriver {
    let accountProvider = AccountProvider.claude
    var account: @Sendable () -> SessionAccount = { .standard }
    func withAccount(_ chosen: SessionAccount) -> any AgentDriver {
        return ClaudeDriver(account: { chosen })
    }
    let cli = "claude"
    let name = "Claude Code"
    let shortName = "Claude"
    var chatPlaceholder: String { String(localized: "Ask Claude") }
    let asset = "AgentClaude"
    let chatProvider = "claudeAgent"
    let brandColor = SidebarStatusStyle.claude
    /// Claude Code's own asterisk in full bloom.
    let restingGlyph = "✻"
    var markGlyphFont: NSFont { .systemFont(ofSize: 14, weight: .ultraLight) }
    let installationGuide = URL(string: "https://docs.claude.com/en/docs/claude-code/setup")!
    /// `--session-id` takes an id the app chooses, and `--resume` finds it again.
    let namesConversationAtLaunch = true
    /// `--settings` gives it a status line for this launch only.
    let takesStatusLine = true
    /// It holds hooks changed outside it until they are reviewed in its `/hooks` menu.
    var hooksChangedNotice: String { String(localized: "Claude Code may ask you to review the change: allow it in /hooks.") }
    let compactCommand = "/compact"
    let clearCommand = "/clear"
    let runsCommandAsFirstPrompt = true
    let stopGivesBackQueued = false

    func promptLine(_ rows: [String]) -> AgentPromptLine? { ClaudePrompt.line(rows) }
    func hasPromptDraft(_ rows: [String]) -> Bool { ClaudePrompt.hasDraft(rows) }
    func composerText(_ rows: [String]) -> String? { ClaudePrompt.composerText(rows) }
    func screenPrompt(_ rows: [String]) -> ScreenPrompt? { ClaudePrompt.asked(rows) }
    func promptField(_ screen: TerminalScreen, written: String) -> String? { ClaudePrompt.field(screen, written: written) }
    /// Its Ctrl-E stays on the line, and it takes any number of arrows at once.
    func keysToEnd(of text: String) -> String { String(repeating: "\u{1b}[C", count: text.count) }

    func launchCommand(sessionID: String?, fresh: Bool, selection: AgentCatalog.Model?, effort: String?,
                       statusLine: AgentStatusLine?) -> String {
        var parts = accountProvider.command(account())
        if let id = sessionID, !id.isEmpty { parts += [fresh ? "--session-id" : "--resume", AgentDrivers.quote(id)] }
        if let selection { parts += ["--model", AgentDrivers.quote(selection.alias)] }
        if let effort { parts += ["--effort", AgentDrivers.quote(effort)] }
        if let statusLine, let settings = Self.settings(statusLine) { parts += ["--settings", AgentDrivers.quote(settings)] }
        return parts.joined(separator: " ")
    }

    /// `--resume` takes the source's transcript path, which finds it from the fork's own folder,
    /// and `--fork-session` keeps it as it was, writing on under `--session-id` instead.
    func forkCommand(from source: String, in directory: String, sessionID: String?, statusLine: AgentStatusLine?) -> String {
        var parts = accountProvider.command(account())
        if let id = sessionID, !id.isEmpty { parts += ["--session-id", AgentDrivers.quote(id)] }
        parts += ["--fork-session", "--resume", AgentDrivers.quote(source)]
        if let statusLine, let settings = Self.settings(statusLine) { parts += ["--settings", AgentDrivers.quote(settings)] }
        return parts.joined(separator: " ")
    }
    /// `--mcp-config` for this launch only, a stdio server the user's own configuration never sees.
    /// Joined by `=`: the option takes several configs, so a first prompt after it would be read
    /// as one more ("MCP config file not found").
    func gatewayArguments(proxy: String) -> String {
        let args = AgentDrivers.gatewayProxyArguments(proxy)
        return #"--mcp-config="{\"mcpServers\":{\"cascade\":{\"type\":\"stdio\",\"command\":\"/bin/sh\",\"args\":[\#(args)]}}}""#
    }

    /// The transcript is named by the conversation's id.
    func forkedConversation(_ source: String) -> String {
        ((source as NSString).lastPathComponent as NSString).deletingPathExtension
    }

    /// Claude Code takes both at its prompt, mid-conversation.
    func switchInputs(to model: AgentCatalog.Model, effort: String?, in catalog: AgentCatalog) throws -> [AgentInput] {
        // No effort is Claude's own choice again: `/model` alone would keep the level it is at.
        let level = effort ?? (model.efforts.isEmpty ? nil : "auto")
        return [.line("/model \(model.alias)")] + (level.map { [.line("/effort \($0)")] } ?? [])
    }

    /// Settings for this launch only: the user's own settings file is never written.
    private static func settings(_ line: AgentStatusLine) -> String? {
        let command = "/bin/sh \(AgentDrivers.quote(line.script)) \(AgentDrivers.quote(line.taskID))"
        // Run again every couple of seconds as well: Claude Code does not rerun it when the terminal
        // is resized, and the line is laid out to the width it is given.
        let value: [String: Any] = ["statusLine": ["type": "command", "command": command,
                                                   "refreshInterval": AgentStatusLine.refreshInterval]]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Claude Code writes at a `❯` between two rules across the terminal; what it asks has no such place.
enum ClaudePrompt {
    private static func rule(_ row: String) -> Bool { row.trimmingCharacters(in: .whitespaces).hasPrefix("──────────") }

    static func composerText(_ rows: [String]) -> String? {
        guard let at = rows.lastIndex(where: { $0.hasPrefix("❯") }), at > 0, rule(rows[at - 1]),
              let end = rows[(at + 1)...].firstIndex(where: rule) else { return nil }
        return ([String(rows[at].dropFirst())] + rows[(at + 1)..<end]).joined(separator: "\n")
    }

    /// Under a rule: "Bash command", what it is for, the command between two dashed lines, and "Do you want to proceed?". A file's edit is
    /// the same, with the file's name over it. Its own lines start at the terminal's edge and what the agent wrote never does, so a
    /// command with such lines in it hides none of itself.
    static func asked(_ rows: [String]) -> ScreenPrompt? {
        guard let (over, marked) = ScreenPrompt.asked(in: rows, yes: "Yes"), let top = over.lastIndex(where: { $0.hasPrefix("──────────") }),
              let question = over.lastIndex(where: { !ScreenPrompt.text($0).isEmpty }), question > top + 1,
              ScreenPrompt.text(over[question]).hasPrefix("Do you want to ") else { return nil }
        let heading = ScreenPrompt.text(over[top + 1]), body = over[(top + 2)..<question]
        let dashed = body.indices.filter { body[$0].hasPrefix("╌╌╌╌╌╌╌╌╌╌") }
        guard !heading.isEmpty, dashed.count == 2 else { return nil }
        let inside = body[(dashed[0] + 1)..<dashed[1]], about = body[..<dashed[0]]
        // Why it asks, where it says so: a rule of the person's, or what it could not check.
        let note = body[(dashed[1] + 1)...]
        guard !inside.allSatisfy({ ScreenPrompt.text($0).isEmpty }) else { return nil }
        func words(_ rows: ArraySlice<String>) -> String { rows.map(ScreenPrompt.text).filter { !$0.isEmpty }.joined(separator: " ") }
        return heading == "Bash command" ? ScreenPrompt(tool: "Bash", detail: inside, reason: [words(about), words(note)], marked: marked)
            : ScreenPrompt(tool: heading, detail: about + inside, reason: [words(note)], marked: marked)
    }

    /// Between its two rules, which say so when some of it is out of sight.
    static func field(_ screen: TerminalScreen, written: String) -> String? {
        let rows = screen.lines
        guard let at = rows.lastIndex(where: { $0.hasPrefix("❯") }), at > 0, rule(rows[at - 1]), !rows[at - 1].contains(" more "),
              let end = rows[(at + 1)...].firstIndex(where: rule), !rows[end].contains(" more ") else { return nil }
        return PromptField.text(rows[at..<end], cursor: (screen.cursorX, screen.cursorY), room: screen.cols - 5, written: written)
    }

    static func hasDraft(_ rows: [String]) -> Bool {
        guard let at = rows.lastIndex(where: { $0.hasPrefix("❯") }) else { return false }
        if at > 0, rule(rows[at - 1]), let end = rows[(at + 1)...].firstIndex(where: rule) {
            if rows[(at + 1)..<end].contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) { return true }
        } else if rows[(at + 1)...].contains(where: rule) {
            // The last marker belongs to history above the composer.
            return false
        }
        return !rows[at].dropFirst().trimmingCharacters(in: .whitespaces).isEmpty
    }

    static func line(_ rows: [String]) -> AgentPromptLine? {
        guard let at = rows.lastIndex(where: { $0.hasPrefix("❯") }), at > 0, rule(rows[at - 1]),
              rows[(at + 1)...].contains(where: rule) else { return nil }
        return rows.contains { $0.contains("esc to interrupt") } ? .working : .idle
    }
}

struct CodexDriver: AgentDriver {
    let accountProvider = AccountProvider.codex
    var account: @Sendable () -> SessionAccount = { .standard }
    func withAccount(_ chosen: SessionAccount) -> any AgentDriver {
        var driver = self
        driver.account = { chosen }
        return driver
    }
    let cli = "codex"
    let name = "Codex"
    let shortName = "Codex"
    var chatPlaceholder: String { String(localized: "Ask Codex") }
    let asset = "AgentCodex"
    let chatProvider = "codex"
    let brandColor = SidebarStatusStyle.codex
    let restingGlyph = "⠿"
    var markGlyphFont: NSFont { .systemFont(ofSize: 16) }
    let installationGuide = URL(string: "https://github.com/openai/codex")!
    /// It names its own sessions, and `resume` takes the one it reports.
    let namesConversationAtLaunch = false
    /// It has no status line command: its footer is its own, and the app only picks what it shows.
    let takesStatusLine = false
    /// The text of the person's `config.toml`, read at each launch; tests give their own.
    var userConfig: @Sendable () -> String? = CodexDriver.readUserConfig
    /// Whether a session the app launches runs with `--yolo`, asking nothing and unsandboxed: Settings'
    /// choice, on unless turned off. A worktree's git data, the network and a build's DerivedData are
    /// all outside Codex's workspace sandbox, so its never-ask mode with the sandbox kept fails at them.
    var yolo: @Sendable () -> Bool = { CodexDriver.readsYolo() }
    /// The `UserDefaults` key Settings' switch writes.
    static let yoloKey = "codexYolo"
    static func readsYolo(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: yoloKey) as? Bool ?? true }
    var hooksChangedNotice: String { String(localized: "Codex may ask you to review the change before it uses them.") }
    let compactCommand = "/compact"
    let clearCommand = "/clear"
    /// Codex sends it to the model as it is written.
    let runsCommandAsFirstPrompt = false
    let stopGivesBackQueued = true
    let menuReader: (@Sendable ([String]) -> AgentMenu?)? = CodexMenu.read
    func promptLine(_ rows: [String]) -> AgentPromptLine? { CodexMenu.promptLine(rows) }
    func hasPromptDraft(_ rows: [String]) -> Bool { CodexMenu.hasDraft(rows) }
    func composerText(_ rows: [String]) -> String? { CodexMenu.composerText(rows) }
    func screenPrompt(_ rows: [String]) -> ScreenPrompt? { CodexMenu.asked(rows) }
    func promptField(_ screen: TerminalScreen, written: String) -> String? { CodexMenu.field(screen, written: written) }
    /// Its Ctrl-E goes on to the next line's end from the end of one. It draws anew for each arrow, a second for a dozen in a long text.
    func keysToEnd(of text: String) -> String { String(repeating: "\u{05}", count: text.count { $0 == "\n" } + 2) }

    func launchCommand(sessionID: String?, fresh: Bool, selection: AgentCatalog.Model?, effort: String?,
                       statusLine: AgentStatusLine?) -> String {
        var parts = accountProvider.command(account())
        if let id = sessionID, !id.isEmpty { parts += ["resume", AgentDrivers.quote(id)] }
        if yolo() { parts.append("--yolo") }
        if let selection { parts += ["-m", AgentDrivers.quote(selection.alias)] }
        if let effort { parts += ["-c", AgentDrivers.quote("model_reasoning_effort=\"\(effort)\"")] }
        parts += footerArguments(statusLine)
        return parts.joined(separator: " ")
    }

    /// `codex fork` takes the source's id and names the new conversation itself; its hooks report it.
    /// Without `-C` it offers to go back to the directory the source ran in, and that is its default.
    func forkCommand(from source: String, in directory: String, sessionID: String?, statusLine: AgentStatusLine?) -> String {
        (accountProvider.command(account()) + ["fork", "-C", AgentDrivers.quote(directory), AgentDrivers.quote(source)] + (yolo() ? ["--yolo"] : [])
            + footerArguments(statusLine)).joined(separator: " ")
    }

    /// What Codex's footer shows in the sessions the app launches. Its default is the model and the
    /// folder, and no context; these are its own items (`tui.status_line`), the context's as Claude's
    /// status line shows it, the branch in place of a worktree's long path.
    static let footerItems = ["model-with-reasoning", "context-used", "git-branch"]

    /// The footer for this launch only, `config.toml` never written; a footer the person chose in
    /// it is theirs, and kept.
    private func footerArguments(_ statusLine: AgentStatusLine?) -> [String] {
        guard statusLine != nil, !Self.choosesFooter(userConfig() ?? "") else { return [] }
        let items = Self.footerItems.map { "\"\($0)\"" }.joined(separator: ",")
        return ["-c", AgentDrivers.quote("tui.status_line=[\(items)]")]
    }

    /// Whether a `config.toml` sets `tui.status_line`: under `[tui]`, as a dotted key, in an inline
    /// `tui` table, or in the profile its `profile` key selects. Read line by line, which is how
    /// people write it: a value that runs over several lines is skipped whole, so a line of it is
    /// never taken for a table or a key.
    static func choosesFooter(_ toml: String) -> Bool {
        var table = ""
        var paths: [(path: String, value: Substring)] = []
        var open = 0
        for raw in toml.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if open > 0 { open += depth(line); continue }
            if line.hasPrefix("#") || line.isEmpty { continue }
            if line.hasPrefix("[") {
                // `[tui]`, `[ tui ] # a comment`; `[[x]]`, an array of tables, holds no footer.
                let header = line.prefix { $0 != "#" }.trimmingCharacters(in: .whitespaces)
                table = header.hasPrefix("[[") ? "[[]]"
                    : header.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).replacingOccurrences(of: " ", with: "")
                    .replacingOccurrences(of: "\"", with: "")
                continue
            }
            guard let equals = line.firstIndex(of: "=") else { continue }
            let key = line[..<equals].replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\"", with: "")
            let value = line[line.index(after: equals)...]
            open = depth(value)
            paths.append((table.isEmpty ? key : table + "." + key, value))
        }
        let profile = paths.first { $0.path == "profile" }.map {
            $0.value.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")).split(separator: "#").first
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")) } ?? ""
        }
        let prefixes = [""] + (profile.map { ["profiles.\($0)."] } ?? [])
        return paths.contains { entry in
            prefixes.contains { prefix in
                entry.path == prefix + "tui.status_line" || (entry.path == prefix + "tui" && entry.value.contains("status_line"))
            }
        }
    }

    /// How many more brackets a line opens than it closes, outside its strings and its comment.
    private static func depth(_ line: some StringProtocol) -> Int {
        var count = 0
        var quote: Character?
        var escaped = false
        for c in line {
            if let q = quote {
                if escaped { escaped = false } else if c == "\\" && q == "\"" { escaped = true } else if c == q { quote = nil }
                continue
            }
            switch c {
            case "\"", "'": quote = c
            case "[", "{": count += 1
            case "]", "}": count -= 1
            case "#": return count
            default: break
            }
        }
        return count
    }

    /// `$CODEX_HOME/config.toml`, else `~/.codex/config.toml`, as Codex finds it.
    static func readUserConfig() -> String? {
        let home = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".codex")
        return try? String(contentsOfFile: (home as NSString).appendingPathComponent("config.toml"), encoding: .utf8)
    }
    func forkedConversation(_ source: String) -> String { source }

    /// Config overrides for this launch only; `config.toml` is never written.
    func gatewayArguments(proxy: String) -> String {
        let args = AgentDrivers.gatewayProxyArguments(proxy)
        return #"-c 'mcp_servers.cascade.command="/bin/sh"' -c "mcp_servers.cascade.args=[\#(args)]""#
    }

    /// Codex's `/model` takes no argument: typed text after it goes to the model as a prompt. It
    /// opens a numbered picker instead, models in catalog order and then the model's reasoning
    /// levels, and a digit chooses a row. Max and Ultra sit one level down, behind the row after
    /// the ordinary levels. Every press is a digit, never Return, so if the picker failed to open
    /// the digits land in the prompt as text and nothing is sent.
    func switchInputs(to model: AgentCatalog.Model, effort: String?, in catalog: AgentCatalog) throws -> [AgentInput] {
        guard let row = catalog.models.firstIndex(where: { $0.id == model.id }), row < 9 else {
            throw BackendError.operation("\(model.name) is not in Codex’s model picker.")
        }
        let advanced: Set<String> = ["max", "ultra"]
        let ordinary = model.efforts.filter { !advanced.contains($0.id) }
        let deeper = model.efforts.filter { advanced.contains($0.id) }
        guard let level = effort ?? model.defaultEffort else {
            throw BackendError.operation("Choose a reasoning level for \(model.name).")
        }
        var inputs: [AgentInput] = [.line("/model"), .key("\(row + 1)")]
        if let index = ordinary.firstIndex(where: { $0.id == level }) {
            inputs.append(.key("\(index + 1)"))
        } else if let index = deeper.firstIndex(where: { $0.id == level }) {
            inputs += [.key("\(ordinary.count + 1)"), .key("\(index + 1)")]
        } else {
            throw BackendError.operation("\(model.name) has no \(level) reasoning level.")
        }
        return inputs
    }
}

extension APIClient {
    /// A CLI's catalog, or nil when the backend could not read it.
    func agentCatalog(cli: String) async -> AgentCatalog? {
        try? await get(APIClient.query(Routes.AGENT_CATALOG, ["cli": cli]))
    }
}
