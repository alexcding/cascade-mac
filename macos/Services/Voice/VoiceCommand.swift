import Foundation

extension LiveControlTurns.Request {
    /// Common navigation needs no second model turn. Match the complete utterance
    /// so a question, negation or compound request still goes through the planner.
    var directIntent: VoiceIntent? {
        let trim = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,!，。！"))
        var words = phrase.lowercased().trimmingCharacters(in: trim)
        for prefix in ["cascade, ", "cascade ", "please ", "请"] where words.hasPrefix(prefix) {
            words = String(words.dropFirst(prefix.count)).trimmingCharacters(in: trim)
        }
        let command: VoiceCommand
        switch words {
        case "open settings", "show settings", "打开设置": command = .command(.settings)
        case "show dashboard", "open dashboard", "打开仪表盘": command = .command(.overview)
        case "next tab", "下一个标签页": command = .nextTab
        case "previous tab", "上一个标签页": command = .previousTab
        case "next session", "下一个会话": command = .nextSession
        case "previous session", "上一个会话": command = .previousSession
        case "type that", "type that here", "把刚才的回答写进去":
            guard let previousReply else { return nil }
            // Reuse dictation's one-shot focus and permission checks. No Return.
            command = .dictate(previousReply)
        default: return nil
        }
        return VoiceIntent(forApp: true, commands: [command], understood: command.spokenCaption ?? "")
    }
}

/// What a spoken phrase asks the app to do, as the model chose it from what was on offer.
enum VoiceCommand: Equatable, Sendable {
    case session(String), nextSession, previousSession
    /// An open tab of the shown session's pane, by its id.
    case tab(String)
    /// A tool the pane can show, open or not.
    case tool(WorkspaceTool)
    case nextTab, previousTab
    /// One of the app's own commands, the menus' and shortcuts'.
    case command(ShellCommand)
    /// Clicks an element of the last look (`AppControl`).
    case press(String)
    /// Types into an element of the last look, or into the focus when nil; Return after when `submit`.
    case type(String, into: String?, submit: Bool)
    /// Right-clicks an element and chooses an item of its menu (a session row's Rename…,
    /// Remove…); with no item, opens the menu for the person.
    case menu(String, item: String)
    /// A short reply shown under the pointer and optionally spoken by ChatGPT Voice.
    case say(String)
    /// Writes what was said at the caret of what has the keyboard focus (`VoiceDictation`): a phrase
    /// that is no request, said while the person types. Only a spoken phrase's.
    case dictate(String)
    /// The model asks to see the terminals and chats on screen: the next step brings their pictures.
    case look
    /// Clicks a place in a picture it was sent ("c1 120 64"), at `words` when they are written there.
    case click(String, words: String)

    /// Only speak the app's own action names and explicit replies. UI labels can
    /// contain private text, and anything typed belongs to the person alone.
    var spokenCaption: String? {
        switch self {
        case .say(let text): text
        case .session: String(localized: "Show the session")
        case .nextSession: String(localized: "Next session")
        case .previousSession: String(localized: "Previous session")
        case .tab: String(localized: "Show the tab")
        case .nextTab: String(localized: "Next tab")
        case .previousTab: String(localized: "Previous tab")
        case .tool(let tool): tool.title
        case .command(let command): command.title.replacingOccurrences(of: "…", with: "")
        case .press, .menu, .click, .type, .dictate, .look: nil
        }
    }

    /// As the logs and the model's account of what was done tell it: what was dictated is the
    /// person's own text (a message, perhaps a secret said aloud), so only its length is told.
    var logged: String {
        if case .dictate(let text) = self { return "dictate(\(text.count) characters)" }
        return String(describing: self)
    }
}

/// The CLI that understands what is said: the person's own, signed in as they use it.
enum VoiceAgent: String, CaseIterable, Identifiable, Sendable {
    case claude, codex
    var id: String { rawValue }
    var title: String { self == .claude ? "Claude" : "Codex" }
    /// The models offered by name, each with what it is for; any other can be typed. Empty is the
    /// default: Claude's fastest, Codex's own configured one.
    var models: [(id: String, title: String)] {
        switch self {
        case .claude: [("", String(localized: "Haiku (fastest, cheapest)")), ("sonnet", "Sonnet"), ("opus", "Opus")]
        case .codex: [("", String(localized: "Codex's default")), ("gpt-6-luna", String(localized: "GPT-6 Luna (fast)"))]
        }
    }
}

/// What the app can be asked to do at the moment a phrase is heard.
struct VoiceTargets: Equatable, Sendable {
    struct Named: Equatable, Sendable, Encodable {
        let id: String
        let name: String
        /// The key shown beside a session in the sidebar ("⌘1"), for "session one".
        var key: String? = nil
    }
    /// What the phrase before was heard as, when it broke off mid-request: this one finishes it.
    var continues: String?
    /// The sidebar's sessions, in its order.
    var sessions: [Named] = []
    /// The session on screen, if one is.
    var current: String?
    /// The shown pane's open pages and files; its tools are in `tools`.
    var tabs: [Named] = []
    /// The tools the shown pane can show.
    var tools: [WorkspaceTool] = []
    /// The app's commands that can run now.
    var commands: [ShellCommand] = []
    /// Everything on screen to click or type into.
    var elements: [UIElement] = []
    /// What the person sees now, in a few lines: the window in front, what the main window
    /// shows, the pane's tab and what has the keyboard focus.
    var screen: String = ""
    /// The last few requests and what was done, oldest first.
    var recent: [String] = []
    /// The open tasks, as the model is told them.
    var tasks: [Named] = []
    /// What has the keyboard focus takes dictation (`VoiceDictation.target`).
    var dictation = false
    /// Local identity for delayed live requests. Never sent on the wire.
    var dictationFocus: VoiceDictation.Focus?
    /// The terminals and chats on screen, which the model may ask to see.
    var views: [Named] = []
    /// Their pictures, once it has.
    var pictures: [VoicePicture] = []
}

/// Why the app is looked at.
enum VoiceLook: Equatable, Sendable {
    /// A phrase was said: it alone may be dictated.
    case phrase
    /// A later step of it. `pictures`: the model asked to see the terminals and chats.
    case step(pictures: Bool)
    /// A task woke on its own: what is inside a terminal is left out, as only a person clicks there.
    case task
}

/// What the model made of a phrase.
struct VoiceIntent: Equatable, Sendable {
    /// Said to the app, whether or not anything could be done.
    var forApp: Bool
    var commands: [VoiceCommand]
    /// What the model took it to mean, or what was closest when nothing matched.
    var understood: String
    /// The words the model heard, when it was sent the recording.
    var heard: String = ""
    /// What the phrase cost; none when its actions were answered before the turn ended.
    var usage: VoiceUsage?
    /// The request needs another step on what these actions bring up.
    var more = false
    /// Tokens of turns that ended after their answer went out (an earlier phrase answered early, a
    /// warm-up), told now so the count is whole.
    var earlierUsage: VoiceUsage?
    /// Tasks it opened, noted or closed.
    var tasks: [VoiceTaskChange] = []
    /// The phrase broke off mid-request: nothing is done, and the next phrase finishes it.
    var unfinished = false
}

/// A phrase's tokens, as the CLI reported them: all it read (the cached part included) and wrote.
struct VoiceUsage: Codable, Equatable, Sendable {
    var input = 0
    var cached = 0
    var output = 0
}

/// A phrase said to the app that nothing could be done for: what was heard, and what the model
/// suggests instead.
struct VoiceMiss: Equatable, Sendable {
    /// Details can include labels, choices, file names and the words a person said.
    var spokenCaption: String { String(localized: "I couldn’t complete that action. Check Cascade for details.") }
    let heard: String
    let suggestion: String

    /// What the pointer says: what was heard, then what to say instead.
    var caption: String {
        let heard = heard.isEmpty ? "" : "“\(heard)”"
        return [heard, suggestion].filter { !$0.isEmpty }.joined(separator: " — ")
    }
}

/// The voice routes' wire shapes, read and written here so the rest never sees them.
enum VoiceWire {
    struct Request: Encodable {
        let cli: String
        var listening_id: UUID?
        let model: String?
        let heard: [String]
        /// The phrase's recording, when it is sent instead of the words.
        let audio: String?
        /// A step after the first: what the steps before did.
        var step: String? = nil
        /// Codex's fast service tier (`VoiceControl.fast`).
        var fast = false
        let sessions: [VoiceTargets.Named]
        let tabs: [VoiceTargets.Named]
        let tools: [String]
        let current: String?
        let commands: [VoiceTargets.Named]
        let elements: [VoiceTargets.Named]
        /// The elements' right-click menus: ids that share one ("e3 e4"), and its items ("Rename… | Fork").
        let menus: [VoiceTargets.Named]
        let recent: [String]
        var screen = ""
        let tasks: [VoiceTargets.Named]
        /// What woke the open tasks, when no one spoke.
        var wake: String? = nil
        /// Asked in the tasks' own conversation (`wake`'s turns).
        var background = false
        /// What the phrase before was heard as, when it broke off mid-request.
        var continues: String? = nil
        /// What has the keyboard focus takes dictation: the backend keeps a `dictate` only then.
        var dictation = false
        var views: [VoiceTargets.Named] = []
        var pictures: [Picture] = []
        struct Picture: Encodable { let id: String, path: String, width: Int, height: Int }
    }
    /// `POST /api/voice/start`'s body.
    struct Start: Encodable {
        let cli: String
        let model: String
        let fast: Bool
        /// The tasks' own conversation, opened when the first task is.
        var background = false
    }
    struct Reply: Decodable {
        struct Action: Codable {
            let action: String
            /// Missing is empty: `cascade-control` need not send it for next_tab and the like.
            var target: String = ""
            enum CodingKeys: String, CodingKey { case action, target, text, submit }
            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                action = try container.decode(String.self, forKey: .action)
                target = try container.decodeIfPresent(String.self, forKey: .target) ?? ""
                text = try container.decodeIfPresent(String.self, forKey: .text)
                submit = try container.decodeIfPresent(Bool.self, forKey: .submit)
            }
            let text: String?
            let submit: Bool?
        }
        var heard: String? = nil
        var usage: VoiceUsage? = nil
        var earlier_usage: VoiceUsage? = nil
        var more: Bool? = nil
        var tasks: [VoiceTaskChange]? = nil
        var unfinished: Bool? = nil
        let for_app: Bool?
        let actions: [Action]
        let understood: String
    }

    /// The commands a phrase may run: all but the ones a voice should not reach for, or that the
    /// session and tab actions already cover.
    static func offered(_ command: ShellCommand) -> Bool {
        switch command {
        case .checkForUpdates, .tray, .session1, .session2, .session3, .session4, .session5, .session6, .session7,
             .session8, .session9, .session10, .nextSession, .previousSession, .nextPage, .previousPage,
             // Turned off by voice, it could not be turned on again by voice.
             .voiceControl:
            false
        default: true
        }
    }

    static func request(cli: VoiceAgent, model: String? = nil, heard: [String], audio: URL? = nil, targets: VoiceTargets) -> Request {
        Request(cli: cli.rawValue, model: model, heard: heard, audio: audio?.path, sessions: targets.sessions, tabs: targets.tabs,
                tools: targets.tools.map(\.rawValue), current: targets.current,
                commands: targets.commands.map { .init(id: $0.rawValue, name: $0.title.replacingOccurrences(of: "…", with: "")) },
                elements: targets.elements.map { .init(id: $0.id, name: describe($0)) }, menus: menus(targets.elements),
                recent: targets.recent,
                screen: targets.screen, tasks: targets.tasks, continues: targets.continues, dictation: targets.dictation,
                views: targets.views, pictures: targets.pictures.map { .init(id: $0.id, path: $0.file.path, width: $0.width, height: $0.height) })
    }

    /// `button — Settings`, `text field — Address = github.com`, `row — payments (selected) [Settings]`.
    static func describe(_ element: UIElement) -> String {
        var text = "\(element.kind) — \(element.label.isEmpty ? "(unnamed)" : element.label)"
        if let value = element.value { text += element.kind == "row" ? " (\(value))" : " = \(value)" }
        if let near = element.near { text += " (by “\(near)”)" }
        if let window = element.window { text += " [\(window)]" }
        if let at = element.at { text += " @ \(at)" }
        return text
    }

    /// The right-click menus, one line for the rows that share one: a list of sessions is one line.
    static func menus(_ elements: [UIElement]) -> [VoiceTargets.Named] {
        var groups: [(items: [String], ids: [String])] = []
        for element in elements {
            guard let items = element.menu, !items.isEmpty else { continue }
            if let index = groups.firstIndex(where: { $0.items == items }) { groups[index].ids.append(element.id) }
            else { groups.append((items, [element.id])) }
        }
        return groups.map { .init(id: $0.ids.joined(separator: " "), name: $0.items.joined(separator: " | ")) }
    }

    /// The reply as commands; an action that names nothing the app has is dropped.
    static func intent(_ reply: Reply) -> VoiceIntent {
        let commands: [VoiceCommand] = reply.actions.compactMap { action in
            switch action.action {
            case "session": .session(action.target)
            case "next_session": .nextSession
            case "previous_session": .previousSession
            case "tab": .tab(action.target)
            case "tool": WorkspaceTool(rawValue: action.target).map(VoiceCommand.tool)
            case "next_tab": .nextTab
            case "previous_tab": .previousTab
            case "command": ShellCommand(rawValue: action.target).map(VoiceCommand.command)
            case "press": action.target.isEmpty ? nil : .press(action.target)
            case "type":
                // No text is Return alone, which only `submit` makes an action.
                (action.text ?? "").isEmpty && action.submit != true ? nil
                    : .type(action.text ?? "", into: action.target.isEmpty ? nil : action.target, submit: action.submit ?? false)
            case "menu": action.target.isEmpty ? nil : .menu(action.target, item: action.text ?? "")
            case "say": (action.text ?? "").trimmingCharacters(in: .whitespaces).isEmpty ? nil : .say(action.text ?? "")
            case "dictate": (action.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .dictate(action.text ?? "")
            case "look": .look
            case "click": action.target.isEmpty ? nil : .click(action.target, words: action.text ?? "")
            default: nil
            }
        }
        return VoiceIntent(forApp: reply.for_app ?? !commands.isEmpty, commands: commands, understood: reply.understood,
                           heard: reply.heard ?? "", usage: reply.usage, more: reply.more ?? false,
                           earlierUsage: reply.earlier_usage, tasks: reply.tasks ?? [],
                           unfinished: (reply.unfinished ?? false) && commands.isEmpty)
    }
}
