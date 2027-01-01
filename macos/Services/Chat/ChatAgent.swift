import Foundation

/// What a chat talks to, in ACP's words: one endpoint. The chat (`TerminalChat`: its view, its message box and their menus) knows
/// only this. The terminal bridge (`TranscriptChatModel`, the CLI in its terminal) and the ACP bridge (`LiveChat`, the CLI headless)
/// are each one; an SDK's or an API's would be another. Nothing here asks which it is: an endpoint says what it can do
/// (`abilities`), lists its own `/` commands and runs them when they are sent as typed (`docs/CHAT-COMMANDS.md`).
@MainActor protocol ChatAgent: ChatAsking {
    /// What of the chat's own it can be asked for; the rest of `ChatAgent` is asked only where this says so.
    var abilities: ChatAbilities { get }
    /// `available_commands`: its own `/` commands.
    func availableCommands() async -> [ChatCommand]
    /// `session/prompt`: a message, or one of its commands as typed.
    func prompt(_ text: String, files: [ChatAttachment]) async throws

    /// `.modelByName`: `/model sonnet`, the model whose name or slug that is, or begins so.
    func chooseModel(named: String) async throws
    /// `.effort`: one of the model's effort levels, by its name.
    func setEffort(_ level: String) async throws
    /// `.fast`: on, off, or the other of what it is.
    func setFast(_ on: Bool?) async throws
    /// `.plan`
    func setPlan(_ on: Bool) async throws
    /// `.fork`: a new chat that knows this one.
    func fork() async throws
    /// `.compact`
    func compact() async throws
    /// `.rename`
    func rename(_ title: String) async throws
    /// `.newChat`: a chat beside it, with the same agent and folder, which `first` starts when there is one.
    func startNew(saying first: String?) async throws
    /// `.changes`: the folder's changes, over the chat.
    func showChanges() async throws
    /// `.status`: what `/status` tells of it.
    var statusLines: [String] { get }
}

struct ChatAbilities: OptionSet, Sendable {
    let rawValue: Int
    /// The box's model panel switches its model.
    static let modelPanel = Self(rawValue: 1 << 0)
    static let modelByName = Self(rawValue: 1 << 1)
    static let effort = Self(rawValue: 1 << 2)
    static let fast = Self(rawValue: 1 << 3)
    /// The box's access menu sets what it may do unasked.
    static let permissions = Self(rawValue: 1 << 4)
    static let plan = Self(rawValue: 1 << 5)
    static let fork = Self(rawValue: 1 << 6)
    static let compact = Self(rawValue: 1 << 7)
    static let rename = Self(rawValue: 1 << 8)
    static let newChat = Self(rawValue: 1 << 9)
    static let changes = Self(rawValue: 1 << 10)
    static let status = Self(rawValue: 1 << 11)
}

extension ChatAgent {
    private var unable: ChatRPCError { ChatRPCError(message: String(localized: "\(agentName) cannot do that here.")) }
    func chooseModel(named: String) async throws { throw unable }
    func setEffort(_ level: String) async throws { throw unable }
    func setFast(_ on: Bool?) async throws { throw unable }
    func setPlan(_ on: Bool) async throws { throw unable }
    func fork() async throws { throw unable }
    func compact() async throws { throw unable }
    func rename(_ title: String) async throws { throw unable }
    func startNew(saying first: String?) async throws { throw unable }
    func showChanges() async throws { throw unable }
    var statusLines: [String] { [] }
}

/// The chat's own `/` commands, the same for every endpoint: each is offered and done where the endpoint can do what it needs,
/// in place of an endpoint's command of the same name; any other goes to the endpoint as typed.
@MainActor enum ChatCommands {
    struct Own {
        let name: String
        let description: String
        var hint: String?
        let needs: ChatAbilities
        /// What follows it is its own: a command that takes nothing gives words after it to the endpoint, as typed
        /// (`/compact keep the API decisions`).
        var takesWords = false
    }

    static let own: [Own] = [
        Own(name: "model", description: String(localized: "Choose the model"), hint: String(localized: "[model]"), needs: .modelPanel, takesWords: true),
        Own(name: "effort", description: String(localized: "Choose how hard the model thinks"), hint: String(localized: "[level]"), needs: .effort, takesWords: true),
        Own(name: "fast", description: String(localized: "Turn fast mode on or off"), hint: "[on|off]", needs: .fast, takesWords: true),
        Own(name: "permissions", description: String(localized: "Choose what the agent may do without asking"), needs: .permissions),
        Own(name: "plan", description: String(localized: "Plan before changing anything"), hint: String(localized: "[message]"), needs: .plan, takesWords: true),
        Own(name: "default", description: String(localized: "Leave plan mode"), needs: .plan),
        Own(name: "status", description: String(localized: "The model, access and context of this chat"), needs: .status),
        Own(name: "compact", description: String(localized: "Make room in the context window"), needs: .compact),
        Own(name: "fork", description: String(localized: "Go on in a new chat that knows this one"), needs: .fork),
        Own(name: "new", description: String(localized: "Start a new chat"), hint: String(localized: "[message]"), needs: .newChat, takesWords: true),
        Own(name: "clear", description: String(localized: "Start a new chat"), hint: String(localized: "[message]"), needs: .newChat, takesWords: true),
        Own(name: "rename", description: String(localized: "Rename this chat"), hint: String(localized: "<name>"), needs: .rename, takesWords: true),
        Own(name: "diff", description: String(localized: "Show the folder’s changes, untracked files included"), needs: .changes),
        Own(name: "mention", description: String(localized: "Mention a file"), needs: []),
    ]

    /// The chat's own the endpoint can do, but those a command of the person's own takes the name of (a project's `/status`).
    static func offered(by agent: any ChatAgent, theirs: [ChatCommand]) -> [Own] {
        let personal = Set(theirs.filter(\.personal).map(\.name))
        return own.filter { agent.abilities.isSuperset(of: $0.needs) && !personal.contains($0.name) }
    }

    /// The `/` menu: the chat's own the endpoint can do, then the endpoint's.
    static func menu(for agent: any ChatAgent) async -> [ComposerCompletion.Menu.Row] {
        let all = await agent.availableCommands()
        let mine = offered(by: agent, theirs: all), names = Set(mine.map(\.name))
        let theirs = all.filter { !names.contains($0.name) }
        return mine.map { own in
            var row = row(own.name, hint: own.hint, description: own.description)
            row.kind = ComposerCompletion.chatCommandKind
            return row
        } + theirs.map { row($0.name, hint: $0.hint, description: $0.description) }
    }
    private static func row(_ name: String, hint: String?, description: String?) -> ComposerCompletion.Menu.Row {
        let detail = [hint, description].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  ")
        return ComposerCompletion.Source.command(name, detail: detail.isEmpty ? nil : detail)
    }

    /// Does `text` when it is one of the chat's own the endpoint can do; false sends it to the endpoint as typed.
    static func run(_ text: String, on agent: any ChatAgent, in chat: TerminalChat?) async throws -> Bool {
        guard let parsed = ChatCommand.parse(text), own.contains(where: { $0.name == parsed.name }) else { return false }
        let (name, rest) = parsed
        guard let command = offered(by: agent, theirs: await agent.availableCommands()).first(where: { $0.name == name }),
              command.takesWords || rest.isEmpty else { return false }
        let box = chat?.box
        switch command.name {
        case "model":
            guard !rest.isEmpty else { box?.choosingModel = true; return true }
            // An endpoint that cannot pick by name is told the words, as typed.
            guard agent.abilities.contains(.modelByName) else { return false }
            do { try await agent.chooseModel(named: rest) } catch { box?.choosingModel = true; throw error }
        case "effort":
            guard !rest.isEmpty else { box?.choosingModel = true; return true }
            try await agent.setEffort(rest)
        case "fast":
            let asked = rest.lowercased()
            try await agent.setFast(asked == "on" ? true : asked == "off" ? false : nil)
        case "permissions": box?.opening = .permission
        case "status": box?.opening = .status(title: String(localized: "This chat"), lines: agent.statusLines)
        case "plan":
            try await agent.setPlan(true)
            if !rest.isEmpty { try await agent.prompt(rest, files: []) }
        case "default": try await agent.setPlan(false)
        case "compact": try await agent.compact()
        case "fork": try await agent.fork()
        case "new", "clear": try await agent.startNew(saying: rest.isEmpty ? nil : rest)
        case "rename":
            guard !rest.isEmpty else { throw ChatRPCError(message: String(localized: "Write the new name after /\(name).")) }
            try await agent.rename(rest)
        case "diff": try await agent.showChanges()
        case "mention": chat?.composer.write("@")
        default: return false
        }
        return true
    }
}
