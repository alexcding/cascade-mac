import Foundation

struct WorkspaceSession: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let projectId: String
    let workspace: String
    let worktree: String
    let title: String
    let branch: String
    let url: String
    let createdAt: String?
    var kind: String? = nil
    var jiraKey: String? = nil
    var cli: String? = nil
    var sessionId: String? = nil
    /// This session's own run destination; empty means it follows the project's.
    var runScheme: String? = nil
    var runSim: String? = nil
    /// The name the user gave it from the sidebar. Display only: the worktree, branch and page
    /// title stay what they were. Empty means it is shown by its worktree folder.
    var name: String? = nil
    /// What a forked session's agent starts from, until its own conversation exists: the backend
    /// sets it, and the app clears it once it resumes the fork's own. Empty for any other session.
    var forkFrom: String? = nil
    /// The session this one was forked from; empty for one that was not. Kept for good.
    var forkedFrom: String? = nil

    var label: String {
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        let folder = (worktree as NSString).lastPathComponent
        return folder.isEmpty ? (title.isEmpty ? id : title) : folder
    }
}

enum SidebarDestination: Hashable, Codable {
    case newSession, overview, pullRequests, automation, terminal, project(String), session(String)
    /// A chat session, by its thread id, listed in the Chats folder.
    case chat(String)
    /// A chat on a paired Mac, shown read-only: the Mac's id (its certificate's fingerprint) and
    /// the thread's, listed in that Mac's section.
    case remoteChat(peer: String, thread: String)
    /// A session on a paired Mac, its agent's terminal opened live (`RemoteTerminalModel`): the
    /// Mac's id and the session's, listed under its project in that Mac's section.
    case remoteSession(peer: String, session: String)

    /// True for destinations that exist only while the sidebar lists them. A chat is listed from
    /// its own store, read apart from the inventory, so it is not checked against the inventory's
    /// rows: a deleted chat leaves by its `chat-removed` event (`AppCoordinator.chatRemoved`).
    var isSidebarBacked: Bool {
        switch self {
        case .project, .session: true
        case .newSession, .overview, .pullRequests, .automation, .terminal, .chat, .remoteChat, .remoteSession: false
        }
    }
}

/// What the sidebar knows about a session's agent at render time, drawn as the row's status dot
/// (`SidebarStatusDot`): busy is an arc going round in the agent's colour, waiting on a person a yellow
/// dot, a turn finished and not yet looked at a green one, anything else none.
struct SidebarSessionStatus: Equatable {
    var live = false
    var busy = false
    var needsInput = false
    var done = false
    var cli: String?
}

/// What the sidebar draws of a chat: its agent's state, as the backend last reported it.
struct SidebarChatStatus: Equatable {
    var working = false
    var needsInput = false
    var cli: String?

    init(working: Bool = false, needsInput: Bool = false, cli: String? = nil) {
        (self.working, self.needsInput, self.cli) = (working, needsInput, cli)
    }
    init(_ chat: ChatThreadShell) { self.init(working: chat.working, needsInput: chat.needsInput, cli: chat.cli) }

    /// The status dot's terms: a chat is never "stopped", its agent starts with each message.
    var session: SidebarSessionStatus { SidebarSessionStatus(live: true, busy: working, needsInput: needsInput, done: false, cli: cli) }
}

/// A paired Mac's section: the Mac, and what it showed when last read.
struct SidebarRemoteSection: Equatable {
    let peer: RemotePeer
    var sessions: [WorkspaceSession] = []
    var projects: [RemoteProject] = []
    /// Its sessions' agent states by id; nil from a Mac that does not report them, whose sessions
    /// are drawn live, as opening one is how to find out.
    var states: [String: RemoteSessionStatus]? = nil
    var chats: [ChatThreadShell] = []
}

struct SidebarEntry: Equatable {
    var isHeading: Bool {
        switch role { case .label: true; default: false }
    }
    /// A row with a destination. Headings don't react to the pointer.
    var hoverable: Bool { destination != nil || folds }
    /// A heading with New Project under the pointer: Tasks.
    var offersAdd: Bool { id == Self.projectsID }
    /// A folder, a project's or the chats', which a click opens and closes.
    var folds: Bool { role == .project }
    /// A folder with a button that starts something in it: a paired Mac's has none here.
    var starts: Bool { projectID != nil || id == Self.chatsID }
    /// A session's or a chat's row, this Mac's or a paired one's.
    var isThread: Bool {
        switch role { case .session, .chat: true; default: false }
    }
    enum Role: Equatable {
        case nav                                  // Dashboard
        case label                                // the "Tasks" heading, and the others
        case project                              // a project's folder, and the chats'
        case session(SidebarSessionStatus)
        case chat(SidebarChatStatus)
    }

    let id: String
    let title: String
    let symbol: String
    var detail = ""
    var destination: SidebarDestination?
    var children: [SidebarEntry] = []
    var role: Role = .nav
    var tooltip: String?
    /// A session made by forking another, marked after its name.
    var forked = false
    /// Secondary text after the title: a session's project, where sessions are not listed by project.
    var subtitle = ""
    /// A heading that opens and closes what is under it: whether it is open. Nil for every other row.
    var disclosure: Bool?
    /// A number at the row's trailing edge, not shown at zero: how many pull requests the page lists.
    var badge = 0
    /// A session's or chat's row of two lines: its name, and what it is at (`SidebarPreview`).
    var twoLines = false
    /// The Tasks heading while its list leaves some out (`SidebarListOptions.filters`).
    var filtering = false

    /// Every destination this entry can take the selection to: a row is its own destination.
    var destinations: [SidebarDestination] { destination.map { [$0] } ?? [] }
    var sessionID: String? { if case .session(let id) = destination { id } else { nil } }
    var projectID: String? { if case .project(let id) = destination { id } else { nil } }
    /// What a session's menu names it by: this Mac's session id, or a paired Mac's session row id
    /// (`AppViewModel.remoteSession(_:)` reads it back).
    var sessionKey: String? { sessionID ?? (id.hasPrefix("remote-session:") ? id : nil) }
    var chatID: String? { if case .chat(let id) = destination { id } else { nil } }

    /// Dashboard, Pull Requests and Automation, then the Tasks heading with the projects, each a folder of
    /// its sessions. Headings are flat rows, not groups, but each shows or hides the rows after it up to the
    /// next heading: a click closes Tasks, Sessions or a paired Mac's section (`order.hiddenSections`).
    ///
    /// After the projects come the chats in a folder of their own, a bubble where a project has its folder:
    /// every one of them, a project's or not, newest first (as `chats` comes), each by its title alone. That
    /// folder is there only once there is a chat; its button starts another, as does New Task.
    ///
    /// The menu beside Tasks says how they are listed (`order.list`): without the folders, sorted, or only
    /// some. `activity` is when each session and chat was last active, by `previewKey`; `kept`, the row
    /// selected, is listed whatever the filters say.
    ///
    /// Each paired Mac follows in a section of its own, headed by its name, of the same rows (`remoteRows`).
    /// Only while the Mac is there: offline, still connecting or no longer paired, it has nothing to
    /// open, and lists nothing; Settings → Remote says which.
    static func make(projects: [Project], sessions: [WorkspaceSession],
                     status: [String: SidebarSessionStatus] = [:], order: SidebarOrder = .init(),
                     chats: [ChatThreadShell] = [], remote: [SidebarRemoteSection] = [],
                     pullRequests: Int = 0, activity: [String: Date] = [:], kept: SidebarDestination? = nil,
                     now: Date = Date()) -> [Self] {
        let list = order.list
        let projects = displayOrder(projects, dragged: order.projects)
        let since = list.days.map { now.addingTimeInterval(-Double($0) * 86_400) }
        /// A row with what it is sorted and filtered by.
        struct Row { let entry: SidebarEntry, project: String, cli: String?, rank: Int, active: Date, created: Date }
        func sorted(_ rows: [Row]) -> [Self] {
            func before(_ a: Row, _ b: Row) -> Bool? {
                switch list.sort {
                case .manual: nil
                case .created: a.created == b.created ? nil : a.created > b.created
                case .activity: a.active == b.active ? nil : a.active > b.active
                case .priority: a.rank != b.rank ? a.rank < b.rank : a.active == b.active ? nil : a.active > b.active
                }
            }
            return rows.enumerated().sorted { before($0.element, $1.element) ?? ($0.offset < $1.offset) }.map(\.element.entry)
        }
        func listed(_ row: Row) -> Bool {
            if let kept, row.entry.destination == kept { return true }
            return list.allows(row.project) && (list.cli == nil || row.cli == list.cli) && since.map { row.active >= $0 } ?? true
        }
        func moments(_ entry: Self, created: String?, updated: String? = nil, working: Bool) -> (active: Date, created: Date) {
            let created = created.flatMap(backendTimestamp) ?? .distantPast
            let last = entry.previewKey.flatMap { activity[$0] } ?? updated.flatMap(backendTimestamp) ?? created
            return (working ? now : max(last, created), created)
        }
        func row(_ session: WorkspaceSession) -> Row {
            let state = status[session.id] ?? SidebarSessionStatus(cli: session.cli)
            var tip = session.worktree
            if !state.live { tip += "\n" + String(localized: "Stopped — click to resume") }
            var entry = Self(id: "session:\(session.id)", title: session.label,
                             symbol: "", detail: session.worktree, destination: .session(session.id),
                             role: .session(state)).withTip(tip)
            entry.forked = session.forkedFrom?.isEmpty == false
            entry.twoLines = list.twoLines
            // Date.now would differ at each build: one at work is as recent as any, and equal to the others.
            let when = moments(entry, created: session.createdAt, working: state.busy)
            return Row(entry: entry, project: session.projectId, cli: state.cli ?? session.cli,
                       rank: state.needsInput ? 0 : state.done ? 1 : state.busy ? 2 : 3, active: when.active, created: when.created)
        }
        func row(_ chat: ChatThreadShell) -> Row {
            // Not a project's: a row is its title alone.
            var entry = Self(id: "chat:\(chat.id)", title: chat.label, symbol: "chat", detail: chat.cwd, destination: .chat(chat.id),
                             role: .chat(.init(chat))).withTip(chat.cwd)
            entry.twoLines = list.twoLines
            let when = moments(entry, created: chat.createdAt, updated: chat.updatedAt, working: chat.working)
            return Row(entry: entry, project: chatsID, cli: chat.cli, rank: chat.needsInput ? 0 : chat.working ? 2 : 3,
                       active: when.active, created: when.created)
        }
        let open = { (id: String) in !order.hiddenSections.contains(id) }
        func label(_ id: String, _ title: String) -> Self {
            var heading = Self(id: id, title: title, symbol: "", role: .label)
            heading.disclosure = open(id)
            return heading
        }
        let every = displayOrder(sessions, dragged: order.sessions).map { row($0) }
        let rows = Dictionary(grouping: every.filter(listed), by: \.project)
        let projectIDs = Set(projects.map(\.id))
        var result: [Self] = [
            .init(id: "overview", title: String(localized: "Dashboard"), symbol: "dashboard", destination: .overview),
            .init(id: "pull-requests", title: String(localized: "Pull Requests"), symbol: "pullRequests",
                  destination: .pullRequests, badge: pullRequests),
            .init(id: "automation", title: String(localized: "Automation"), symbol: "automation", destination: .automation)
        ]
        var shown = projects
        // Always there: with filters that leave nothing, its menu is the way back.
        var heading = label(projectsID, String(localized: "Tasks"))
        heading.filtering = list.filters
        result.append(heading)
        if open(projectsID) {
            var loose: [Row] = []
            if list.groupsProjects {
                if list.projectsByActivity {
                    let last = Dictionary(every.map { ($0.project, $0.active) }, uniquingKeysWith: max)
                    shown = shown.enumerated().sorted {
                        let a = last[$0.element.id] ?? .distantPast, b = last[$1.element.id] ?? .distantPast
                        return a != b ? a > b : $0.offset < $1.offset
                    }.map(\.element)
                }
                result += shown.filter { project in
                    if rows[project.id] != nil || kept == .project(project.id) { return true }
                    // A folder with nothing in it says nothing of what an agent or a time is asked for.
                    return list.allows(project.id) && !list.hidesEmptyProjects && list.cli == nil && list.days == nil
                }.map { project in
                    folder("project:\(project.id)", project.name, symbol: project.symbol, detail: project.workspace,
                           destination: .project(project.id), sorted(rows[project.id] ?? []))
                }
            } else {
                // Without its folder, a session says its project after its name.
                let names = Dictionary(shown.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
                loose = every.filter { names[$0.project] != nil && listed($0) }.map { row in
                    var entry = row.entry
                    entry.subtitle = names[row.project] ?? ""
                    return Row(entry: entry, project: row.project, cli: row.cli, rank: row.rank, active: row.active, created: row.created)
                }
            }
            let talks = chats.map { row($0) }.filter(listed)
            if !list.groupsChats { loose += talks }
            result += sorted(loose)
            if list.groupsChats, !talks.isEmpty { result.append(chatsFolder(chatsID, sorted(talks))) }
        }
        // Sessions whose project was deleted stay, under a heading of their own: listed bare after the
        // projects they read as the last project's.
        let orphans = every.filter { !projectIDs.contains($0.project) && listed($0) }
        if !orphans.isEmpty {
            result.append(label("label:sessions", String(localized: "Sessions")))
            if open("label:sessions") { result += sorted(orphans) }
        }
        for section in remote where section.peer.reach == .online {
            let heading = label("label:remote:\(section.peer.id)", section.peer.name)
            result.append(heading)
            if open(heading.id) { result += remoteRows(section) }
        }
        return result
    }

    /// A project's folder, or the chats', this Mac's or a paired one's.
    private static func folder(_ id: String, _ title: String, symbol: String, detail: String = "",
                               destination: SidebarDestination? = nil, _ children: [Self]) -> Self {
        .init(id: id, title: title, symbol: symbol, detail: detail, destination: destination, children: children, role: .project)
    }
    private static func chatsFolder(_ id: String, _ chats: [Self]) -> Self {
        folder(id, String(localized: "Chats"), symbol: "chat", chats)
    }

    /// A paired Mac's rows, as this Mac's are: a folder for each project with a session there, sessions of no
    /// project it listed, then its chats in theirs. No row names a path of this Mac's, so none offers Finder;
    /// a session opens its terminal there, and a chat opens read-only.
    static func remoteRows(_ section: SidebarRemoteSection) -> [Self] {
        let peer = section.peer
        func row(_ session: WorkspaceSession) -> Self {
            let state = section.states.map { states in
                let state = states[session.id] ?? RemoteSessionStatus()
                return SidebarSessionStatus(live: state.live, busy: state.busy, needsInput: state.needsInput,
                                            cli: state.cli ?? session.cli)
            } ?? SidebarSessionStatus(live: true, cli: session.cli)
            return Self(id: "remote-session:\(peer.id):\(session.id)", title: session.label, symbol: "",
                        destination: .remoteSession(peer: peer.id, session: session.id), role: .session(state))
                .withTip(String(localized: "Runs on \(peer.name): \(session.worktree)"))
        }
        let sessions = Dictionary(grouping: section.sessions, by: \.projectId)
        var result = section.projects.compactMap { project in
            sessions[project.id].map {
                folder("remote-project:\(peer.id):\(project.id)", project.name, symbol: Project.symbol(for: project.icon), $0.map(row))
            }
        }
        let listed = Set(section.projects.map(\.id))
        result += section.sessions.filter { !listed.contains($0.projectId) }.map(row)
        let chats = section.chats.map { chat in
            Self(id: "remote-chat:\(peer.id):\(chat.id)", title: chat.label, symbol: "chat",
                 destination: .remoteChat(peer: peer.id, thread: chat.id), role: .chat(.init(chat)))
                .withTip(String(localized: "On \(peer.name), read only"))
        }
        if !chats.isEmpty { result.append(chatsFolder("remote-chats:\(peer.id)", chats)) }
        return result
    }

    /// The Chats folder's id.
    static let chatsID = "chats"
    /// The Tasks heading's id: it offers New Project under the pointer.
    static let projectsID = "label:projects"

    /// Projects as the sidebar lists them: dragged order first, then the backend's.
    static func displayOrder(_ projects: [Project], dragged: [String]) -> [Project] {
        let rank = Dictionary(dragged.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return projects.enumerated().sorted { lhs, rhs in
            let l = rank[lhs.element.id] ?? Int.max, r = rank[rhs.element.id] ?? Int.max
            return l != r ? l < r : lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Sessions as the sidebar lists them: dragged order first, then creation order.
    static func displayOrder(_ sessions: [WorkspaceSession], dragged: [String]) -> [WorkspaceSession] {
        let rank = Dictionary(dragged.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        return sessions.sorted {
            if (rank[$0.id] ?? Int.max) != (rank[$1.id] ?? Int.max) { return (rank[$0.id] ?? Int.max) < (rank[$1.id] ?? Int.max) }
            if ($0.createdAt ?? "") != ($1.createdAt ?? "") { return ($0.createdAt ?? "") < ($1.createdAt ?? "") }
            if $0.label != $1.label { return $0.label.localizedStandardCompare($1.label) == .orderedAscending }
            return $0.id < $1.id
        }
    }

    private func withTip(_ value: String) -> Self { var copy = self; copy.tooltip = value; return copy }

    var descendants: [Self] { [self] + children.flatMap(\.descendants) }
}

