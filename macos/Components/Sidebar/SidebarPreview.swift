import Foundation

/// The second line of a session's or chat's row: what its agent is doing or asking, else the last
/// thing said, and when. Kept apart from `SidebarEntry`, so a tool call redraws one row and never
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

    /// While the agent works: its latest call this turn, else what it has said since the turn began.
    /// A call that has ended stands until the next one, so the line does not flicker between them.
    static func working(call: AgentToolFeed.Call?, said: Self?, since start: Date?) -> Self {
        if let call, start.map({ call.started >= $0 }) ?? true { return .init(text: call.sentence, at: call.started) }
        // The prompt that began the turn is written about when its hook is heard.
        if let said, let at = said.at, let start, at >= start.addingTimeInterval(-2) { return said }
        return .init(text: String(localized: "Thinking"), at: start)
    }

    /// How long ago, in its largest unit: "now", then 5m, 3h, 2d, 6w.
    func age(now: Date = Date()) -> String {
        guard let at else { return "" }
        let seconds = now.timeIntervalSince(at)
        guard seconds >= 60 else { return String(localized: "now", comment: "How long ago a session was last active, under a minute; set small beside its name") }
        return Duration.seconds(seconds).formatted(.units(allowed: [.weeks, .days, .hours, .minutes], width: .narrow,
                                                          maximumUnitCount: 1, fractionalPart: .hide(rounded: .down)))
    }
}

extension SidebarEntry {
    /// What names its second line; nil for a row of one line. A paired Mac tells none of its own.
    var previewKey: String? { sessionID.map { "session:\($0)" } ?? chatID.map { "chat:\($0)" } }
}

extension AgentToolFeed.Call {
    /// The call as the sidebar tells it: in the agent's own words when it gave any.
    var sentence: String {
        if let about, !about.isEmpty { return about }
        let file = (label as NSString).lastPathComponent
        switch kind {
        case "run", "delegate": return label
        case "edit", "create": return String(localized: "Editing \(file)")
        case "patch": return String(localized: "Editing files")
        case "read": return String(localized: "Reading \(file)")
        case "fetch": return String(localized: "Reading \(URL(string: label)?.host() ?? label)")
        case "search", "web": return String(localized: "Searching for \(label)")
        case "plan": return String(localized: "Planning")
        default: return String(localized: "Using \(AgentPermissionPrompt.Details.name(ofTool: tool ?? label))")
        }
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
