import Foundation

/// The second line of a session's or chat's row: what its agent asks, else the last message of its
/// conversation, and when. Kept apart from `SidebarEntry`, so a message redraws one row and never
/// rebuilds the list.
struct SidebarPreview: Equatable, Sendable {
    var text: String
    var at: Date?
    /// It waits on the person, so it stands out.
    var asks = false

    static var unheard: Self { .init(text: String(localized: "No messages yet")) }
    static func asking(_ what: String?, since: Date?) -> Self {
        .init(text: what ?? String(localized: "Waiting for your answer"), at: since, asks: true)
    }

    /// While the agent works: the last message of the turn, as the chat shows it, never the tools it runs.
    static func working(said: Self?, since start: Date?) -> Self {
        said.flatMap { $0.isSaid(since: start) ? $0 : nil } ?? .init(text: String(localized: "Thinking"), at: start)
    }
    /// Said in the turn that began at `start`. The prompt that began it is written about when its hook is heard.
    func isSaid(since start: Date?) -> Bool {
        guard let at, let start else { return false }
        return at >= start.addingTimeInterval(-2)
    }

    /// How long ago, in its largest unit: "now", then 5m, 3h, 2d, 6w, as the Mac's region writes them (5min in Canada).
    func age(now: Date = Date(), locale: Locale = .current) -> String {
        guard let at else { return "" }
        let seconds = now.timeIntervalSince(at)
        guard seconds >= 60 else { return String(localized: "now", comment: "How long ago a session was last active, under a minute; set small beside its name") }
        return Duration.seconds(seconds).formatted(.units(allowed: [.weeks, .days, .hours, .minutes], width: .narrow,
                                                          maximumUnitCount: 1, fractionalPart: .hide(rounded: .down)).locale(locale))
    }
}

extension SidebarEntry {
    /// What names its second line; nil for a row of one line. Of a paired Mac's, its sessions' alone.
    var previewKey: String? { sessionID.map { "session:\($0)" } ?? chatID.map { "chat:\($0)" } ?? (id.hasPrefix("remote-session:") ? id : nil) }
}

extension RemoteSessionStatus {
    /// The second line of a paired Mac's session, as that Mac's own row has it.
    var preview: SidebarPreview? {
        guard let said else { return nil }
        if needsInput { return .asking(said.isEmpty ? nil : said, since: lastActive) }
        if said.isEmpty { return busy ? .working(said: nil, since: lastActive) : .unheard }
        return .init(text: said, at: lastActive)
    }
}

extension AgentPermissionPrompt.Details {
    /// What the agent asks, on one line: its question, or what it wants to do.
    var summary: String {
        if let question = prompt?.questions?.first?.question, !question.isEmpty { return question }
        if prompt?.kind == "plan" { return String(localized: "Plan ready to review") }
        let line = detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        switch kind {
        case "run" where !line.isEmpty: return String(localized: "Wants to run \(line)")
        case "edit", "create": return String(localized: "Wants to edit \((line as NSString).lastPathComponent)")
        case "patch": return String(localized: "Wants to edit files")
        default: return String(localized: "Wants to use \(Self.name(ofTool: tool))")
        }
    }

    /// A tool's name as a person reads it: an MCP tool's without its server, its words apart.
    static func name(ofTool tool: String) -> String {
        (tool.components(separatedBy: "__").last ?? tool).replacingOccurrences(of: "_", with: " ")
    }
}
