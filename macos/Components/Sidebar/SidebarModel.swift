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
    /// Since when it is busy.
    var since: Date?
    /// Its dot is lit: loading, yellow or green (`SidebarPlaces`).
    var active: Bool { busy || needsInput || done }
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
    /// Those just made from here (`RemotePeersStore.made`).
    var made: Set<String> = []
    /// Its sessions' agent states by id; nil from a Mac that does not report them, whose sessions
    /// are drawn live, as opening one is how to find out.
    var states: [String: RemoteSessionStatus]? = nil
    var chats: [ChatThreadShell] = []
}

/// What a paired Mac's heading's menu starts from: how its section is listed, and the projects it can leave out.
struct SidebarRemoteList: Equatable {
    var options = SidebarListOptions()
    var projects: [RemoteProject] = []
}

struct SidebarEntry: Equatable {
    var isHeading: Bool {
        switch role { case .label: true; default: false }
    }
    /// A row with a destination. Headings don't react to the pointer.
    var hoverable: Bool { destination != nil || folds }
    /// A heading with New Project and the list's menu under the pointer: Projects, and a paired Mac's.
    var offersAdd: Bool { id == Self.projectsID || remotePeer != nil }
    /// The paired Mac whose section this heads.
    var remotePeer: String? { id.hasPrefix(Self.remotePrefix) ? String(id.dropFirst(Self.remotePrefix.count)) : nil }
    static let remotePrefix = "label:remote:"
    /// A paired Mac's row, not this Mac's.
    var remote: Bool { id.hasPrefix("remote-") }
    /// A folder, a project's or the chats', which a click opens and closes.
    var folds: Bool { role == .project }
    /// A paired Mac's project folder: its New Task makes one there.
    var isRemoteProject: Bool { id.hasPrefix("remote-project:") }
    /// A folder with a button that starts something in it: a project's, this Mac's or a paired one's, and this Mac's chats'.
    var starts: Bool { projectID != nil || isRemoteProject || id == Self.chatsID }
    /// A session's or a chat's row, this Mac's or a paired one's.
    var isThread: Bool {
        switch role { case .session, .chat: true; default: false }
    }
    enum Role: Equatable {
        case nav                                  // Dashboard
        case label                                // the "Projects" heading, and the others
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
    /// Agent recorded by the paired Mac, independent of what is currently running in its shell.
    var remoteAgentCLI: String?
    /// Secondary text after the title: a session's project, where sessions are not listed by project, and the paired
    /// Mac a pinned row is on.
    var subtitle = ""
    /// A heading that opens and closes what is under it: whether it is open. Nil for every other row.
    var disclosure: Bool?
    /// A number at the row's trailing edge, not shown at zero: how many pull requests the page lists.
    var badge = 0
    /// A session's or chat's row of two lines: its name, and what it is at (`SidebarPreview`).
    var twoLines = false
    /// Listed in Pinned, rather than among the others.
    var pinned = false
    /// Projects' or a paired Mac's heading while its list leaves some out (`SidebarListOptions.filters`).
    var filtering = false

    /// Every destination this entry can take the selection to: a row is its own destination.
    var destinations: [SidebarDestination] { destination.map { [$0] } ?? [] }
    var sessionID: String? { if case .session(let id) = destination { id } else { nil } }
    var projectID: String? { if case .project(let id) = destination { id } else { nil } }
    /// What a session's menu names it by: this Mac's session id, or a paired Mac's session row id
    /// (`AppViewModel.remoteSession(_:)` reads it back).
    var sessionKey: String? { sessionID ?? (id.hasPrefix("remote-session:") ? id : nil) }
    /// What Pin and Unpin name the row by, a project's, a session's or a chat's, this Mac's or a paired one's; nil for
    /// one that cannot be pinned.
    var pinKey: String? { isThread || projectID != nil || isRemoteProject ? id : nil }
    var chatID: String? { if case .chat(let id) = destination { id } else { nil } }

    /// Dashboard, Pull Requests and Automation, then what is pinned under a heading of its own while anything is
    /// (`pinnedRows`), listed nowhere else, then the Projects heading with the projects, each a folder of
    /// its sessions. Headings are flat rows, not groups, but each shows or hides the rows after it up to the
    /// next heading: a click closes Pinned, Projects, Sessions or a paired Mac's section (`order.hiddenSections`).
    ///
    /// After the projects come the chats in a folder of their own, a bubble where a project has its folder:
    /// every one of them, a project's or not, newest first (as `chats` comes), each by its title alone. That
    /// folder is there only once there is a chat; its button starts another, as does New Task.
    ///
    /// The menu beside Projects says how they are listed (`order.list`): without the folders, sorted, or only
    /// some. `activity` is when each session and chat was last active, by `previewKey`; `places`, where Active
    /// First has each; `kept`, the row selected, is listed whatever the filters say.
    ///
    /// Each paired Mac follows in a section of its own, headed by its name, of the same rows (`remoteRows`),
    /// listed as Projects is but for which of its projects are (`order.list(on:)`), and without those pinned, which
    /// stand in Pinned with this Mac's.
    /// Only while the Mac is there: offline, still connecting or no longer paired, it has nothing to
    /// open, and lists nothing; Settings → Remote says which.
    static func make(projects: [Project], sessions: [WorkspaceSession],
                     status: [String: SidebarSessionStatus] = [:], order: SidebarOrder = .init(),
                     chats: [ChatThreadShell] = [], remote: [SidebarRemoteSection] = [],
                     pullRequests: Int = 0, activity: [String: Date] = [:], places: SidebarPlaces = .init(),
                     kept: SidebarDestination? = nil, now: Date = Date()) -> [Self] {
        let list = order.list
        let projects = displayOrder(projects, dragged: order.projects)
        let since = list.since(now)
        func row(_ session: WorkspaceSession) -> Row {
            let state = status[session.id] ?? SidebarSessionStatus(cli: session.cli)
            var tip = session.worktree
            if !state.live { tip += "\n" + String(localized: "Stopped — click to resume") }
            var entry = Self(id: "session:\(session.id)", title: session.label,
                             symbol: "", detail: session.worktree, destination: .session(session.id),
                             role: .session(state)).withTip(tip)
            entry.forked = session.forkedFrom?.isEmpty == false
            entry.twoLines = list.twoLines
            return Row(entry, project: session.projectId, cli: state.cli ?? session.cli, state: state, since: state.since,
                       last: activity[entry.id], created: session.createdAt, places: places, now: now)
        }
        func row(_ chat: ChatThreadShell) -> Row {
            // Not a project's: a row is its title alone.
            var entry = Self(id: "chat:\(chat.id)", title: chat.label, symbol: "chat", detail: chat.cwd, destination: .chat(chat.id),
                             role: .chat(.init(chat))).withTip(chat.cwd)
            entry.twoLines = list.twoLines
            return Row(entry, project: chatsID, cli: chat.cli, state: SidebarChatStatus(chat).session, since: chat.workingSince,
                       last: activity[entry.id] ?? chat.lastTurnAt, created: chat.createdAt, places: places, now: now)
        }
        let open = { (id: String) in !order.hiddenSections.contains(id) }
        func label(_ id: String, _ title: String) -> Self {
            var heading = Self(id: id, title: title, symbol: "", role: .label)
            heading.disclosure = open(id)
            return heading
        }
        var every = displayOrder(sessions, dragged: order.sessions).map { row($0) }
        let projectIDs = Set(projects.map(\.id))
        var result: [Self] = [
            .init(id: "overview", title: String(localized: "Dashboard"), symbol: "dashboard", destination: .overview),
            .init(id: "pull-requests", title: String(localized: "Pull Requests"), symbol: "pullRequests",
                  destination: .pullRequests, badge: pullRequests),
            .init(id: "automation", title: String(localized: "Automation"), symbol: "automation", destination: .automation)
        ]
        var talks = chats.map { row($0) }
        var folders = projects.map { project in
            Folder(id: project.id, name: project.name, row: folder("project:\(project.id)", project.name, symbol: project.symbol, detail: project.workspace,
                                                                   destination: .project(project.id), []))
        }
        var pinned = pinnedRows(order.pinned, from: &folders, sessions: &every, chats: &talks, by: list, since: since, kept: kept)
        var there: [(section: SidebarRemoteSection, rows: RemoteParts)] = []
        for section in remote where section.peer.reach == .online {
            var rows = remoteParts(section, list: list, places: places, now: now)
            pinned += pinnedRows(order.pinned, from: &rows.folders, sessions: &rows.sessions, chats: &rows.chats, by: list, since: since, kept: kept)
                .map { row in
                    var row = row
                    row.subtitle = row.subtitle.isEmpty ? section.peer.name : "\(row.subtitle) · \(section.peer.name)"
                    return row
                }
            there.append((section, rows))
        }
        // One order for them all, whichever Mac each is on.
        let place = Dictionary(order.pinned.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        pinned.sort { place[$0.id] ?? .max < place[$1.id] ?? .max }
        if !pinned.isEmpty {
            result.append(label(pinnedID, String(localized: "Pinned")))
            if open(pinnedID) { result += pinned }
        }
        // Always there: with filters that leave nothing, its menu is the way back.
        var heading = label(projectsID, String(localized: "Projects"))
        heading.filtering = list.filters
        result.append(heading)
        if open(projectsID) {
            result += listing(folders, sessions: every, chats: talks, chatsID: chatsID, by: list, since: since, kept: kept)
        }
        // Sessions whose project was deleted stay, under a heading of their own: listed bare after the
        // projects they read as the last project's.
        let orphans = every.filter { !projectIDs.contains($0.project) && $0.listed(by: list, since: since, kept: kept) }
        if !orphans.isEmpty {
            result.append(label("label:sessions", String(localized: "Sessions")))
            if open("label:sessions") { result += sorted(orphans, by: list.sort) }
        }
        for (section, rows) in there {
            let list = order.list(on: section.peer.id)
            var heading = label(remotePrefix + section.peer.id, section.peer.name)
            heading.filtering = list.filters
            result.append(heading)
            if open(heading.id) { result += remoteRows(section, rows, list: list, kept: kept, now: now) }
        }
        return result
    }

    /// A session's or chat's row, with what it is sorted and filtered by.
    private struct Row {
        var entry: SidebarEntry
        let project: String, cli: String?
        /// Since when it stands among the active ones, its dot lit or out only just now (`SidebarPlaces`); nil for an idle one.
        let began: Date?
        /// When it was last active: now, for one at work.
        let active: Date, created: Date
        /// Whether when it was last active is known. An older paired Mac does not say, and no number of days
        /// leaves out what may have been active in them.
        let dated: Bool

        init(_ entry: SidebarEntry, project: String, cli: String?, state: SidebarSessionStatus, since: Date?, last: Date?, created: String?,
             places: SidebarPlaces, now: Date, dated: Bool = true) {
            let created = created.flatMap(backendTimestamp) ?? .distantPast
            (self.entry, self.project, self.cli, self.created) = (entry, project, cli, created)
            began = places.began(entry.id) ?? (state.active ? since ?? .distantFuture : nil)
            active = state.busy ? now : max(places.rested(entry.id) ?? created, last ?? created, created)
            self.dated = state.busy || dated
        }

        /// Before `other` with the active ones first, by when they became so, then the idle ones, the latest first.
        func goesFirst(over other: Row) -> Bool? {
            switch (began, other.began) {
            case (let a?, let b?): a == b ? nil : a < b
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): active == other.active ? nil : active > other.active
            }
        }

        func listed(by list: SidebarListOptions, since: Date?, kept: SidebarDestination?) -> Bool {
            if let kept, entry.destination == kept { return true }
            return list.allows(project) && (list.cli == nil || cli == list.cli) && (!dated || since.map { active >= $0 } ?? true)
        }
    }
    /// A project as its section lists it: its folder's row, with nothing in it yet.
    private struct Folder { let id: String, name: String, row: SidebarEntry }

    private static func sorted(_ rows: [Row], by sort: SidebarListOptions.Sort) -> [Self] {
        func before(_ a: Row, _ b: Row) -> Bool? {
            switch sort {
            case .manual: nil
            case .created: a.created == b.created ? nil : a.created > b.created
            case .priority: a.goesFirst(over: b)
            }
        }
        return rows.enumerated().sorted { before($0.element, $1.element) ?? ($0.offset < $1.offset) }.map(\.element.entry)
    }

    /// The rows `pins` names, in that order, taken out of what is left to list: a project whole, a folder of its
    /// sessions that are not pinned themselves, and a session or a chat as a row of its own, a session with its
    /// project after its name. Pinned, a row is listed whatever is filtered; a folder's sessions still go by the
    /// agent and the days asked for.
    private static func pinnedRows(_ pins: [String], from folders: inout [Folder], sessions: inout [Row], chats: inout [Row],
                                   by list: SidebarListOptions, since: Date?, kept: SidebarDestination?) -> [Self] {
        guard !pins.isEmpty else { return [] }
        let keys = Set(pins)
        let names = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var rows: [String: Self] = [:]
        for row in sessions + chats where keys.contains(row.entry.id) {
            var entry = row.entry
            entry.subtitle = names[row.project] ?? ""
            rows[entry.id] = entry
        }
        sessions.removeAll { keys.contains($0.entry.id) }
        chats.removeAll { keys.contains($0.entry.id) }
        let anyProject = list.with { $0.only = nil }
        for folder in folders where keys.contains(folder.row.id) {
            var entry = folder.row
            entry.children = sorted(sessions.filter { $0.project == folder.id && $0.listed(by: anyProject, since: since, kept: kept) }, by: list.sort)
            rows[entry.id] = entry
        }
        let whole = Set(folders.filter { keys.contains($0.row.id) }.map(\.id))
        sessions.removeAll { whole.contains($0.project) }
        folders.removeAll { whole.contains($0.id) }
        return pins.compactMap { key in
            var entry = rows.removeValue(forKey: key)
            entry?.pinned = true
            return entry
        }
    }

    /// What a heading has under it, this Mac's Projects or a paired Mac's, as `list` says: the projects' folders, then
    /// what is listed without one, then the chats' folder. `strays`: sessions of no project in `folders` are listed too.
    private static func listing(_ folders: [Folder], sessions: [Row], chats: [Row], chatsID: String, by list: SidebarListOptions,
                                since: Date?, kept: SidebarDestination?, strays: Bool = false, made: Set<String> = []) -> [Self] {
        func listed(_ row: Row) -> Bool { row.listed(by: list, since: since, kept: kept) }
        let names = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var result: [Self] = [], folders = folders
        var loose = strays ? sessions.filter { names[$0.project] == nil && listed($0) } : []
        if list.groupsProjects {
            if list.projectsByActivity {
                let last = Dictionary(sessions.map { ($0.project, $0.active) }, uniquingKeysWith: max)
                folders = folders.enumerated().sorted {
                    let a = last[$0.element.id] ?? .distantPast, b = last[$1.element.id] ?? .distantPast
                    return a != b ? a > b : $0.offset < $1.offset
                }.map(\.element)
            }
            let rows = Dictionary(grouping: sessions.filter(listed), by: \.project)
            for folder in folders {
                let shown = kept != nil && folder.row.destination == kept
                    || made.contains(folder.id) && !sessions.contains { $0.project == folder.id }
                // A folder with nothing in it says nothing of what an agent or a time is asked for.
                guard rows[folder.id] != nil || shown
                        || list.allows(folder.id) && !list.hidesEmptyProjects && list.cli == nil && list.days == nil else { continue }
                var entry = folder.row
                entry.children = sorted(rows[folder.id] ?? [], by: list.sort)
                result.append(entry)
            }
        } else {
            // Without its folder, a session says its project after its name.
            loose = sessions.filter { (strays || names[$0.project] != nil) && listed($0) }.map { row in
                var row = row
                row.entry.subtitle = names[row.project] ?? ""
                return row
            }
        }
        let talks = chats.filter(listed)
        if !list.groupsChats { loose += talks }
        result += sorted(loose, by: list.sort)
        if list.groupsChats, !talks.isEmpty { result.append(chatsFolder(chatsID, sorted(talks, by: list.sort))) }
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

    /// A paired Mac's rows, as this Mac's are: a folder for each project there, sessions of no project it
    /// listed, then its chats in theirs, listed as `list` says.
    static func remoteRows(_ section: SidebarRemoteSection, list: SidebarListOptions = .init(), places: SidebarPlaces = .init(),
                           kept: SidebarDestination? = nil, now: Date = Date()) -> [Self] {
        remoteRows(section, remoteParts(section, list: list, places: places, now: now), list: list, kept: kept, now: now)
    }
    private static func remoteRows(_ section: SidebarRemoteSection, _ rows: RemoteParts, list: SidebarListOptions,
                                   kept: SidebarDestination?, now: Date) -> [Self] {
        listing(rows.folders, sessions: rows.sessions, chats: rows.chats, chatsID: "remote-chats:\(section.peer.id)", by: list,
                since: list.since(now), kept: kept, strays: true, made: section.made)
    }

    /// What a paired Mac's rows are made of, those pinned still among them.
    private struct RemoteParts { var folders: [Folder], sessions: [Row], chats: [Row] }
    /// No row names a path of this Mac's, so none offers Finder; a session opens its terminal there, and a chat
    /// opens read-only.
    private static func remoteParts(_ section: SidebarRemoteSection, list: SidebarListOptions, places: SidebarPlaces, now: Date) -> RemoteParts {
        let peer = section.peer
        func row(_ session: WorkspaceSession) -> Row {
            let told = section.states.map { $0[session.id] ?? RemoteSessionStatus() }
            let state = told.map { SidebarSessionStatus(live: $0.live, busy: $0.busy, needsInput: $0.needsInput, done: $0.done == true, cli: $0.cli ?? session.cli, since: $0.workingSince) }
                ?? SidebarSessionStatus(live: true, cli: session.cli)
            var entry = Self(id: "remote-session:\(peer.id):\(session.id)", title: session.label, symbol: "",
                             destination: .remoteSession(peer: peer.id, session: session.id), role: .session(state))
                .withTip(String(localized: "Runs on \(peer.name): \(session.worktree)"))
            entry.remoteAgentCLI = session.agent.driver?.cli
            // A Mac that does not say what its agents are at has nothing for a second line.
            entry.twoLines = list.twoLines && told?.said != nil
            return Row(entry, project: session.projectId, cli: state.cli, state: state, since: state.since ?? told?.lastActive,
                       last: told?.lastActive, created: session.createdAt, places: places, now: now,
                       dated: told?.lastActive != nil || told?.said != nil)
        }
        func row(_ chat: ChatThreadShell) -> Row {
            let entry = Self(id: "remote-chat:\(peer.id):\(chat.id)", title: chat.label, symbol: "chat",
                             destination: .remoteChat(peer: peer.id, thread: chat.id), role: .chat(.init(chat)))
                .withTip(String(localized: "On \(peer.name), read only"))
            return Row(entry, project: chatsID, cli: chat.cli, state: SidebarChatStatus(chat).session, since: chat.workingSince,
                       last: chat.lastTurnAt, created: chat.createdAt, places: places, now: now)
        }
        let folders = section.projects.map { project in
            Folder(id: project.id, name: project.name,
                   row: folder("remote-project:\(peer.id):\(project.id)", project.name, symbol: Project.symbol(for: project.icon), []))
        }
        return RemoteParts(folders: folders, sessions: section.sessions.map { row($0) }, chats: section.chats.map { row($0) })
    }

    /// The session to show once those `removed` are gone, `shown` among them: the next in its folder as `entries` list
    /// it, else the one before. Without folders, the nearest of its project (`project`); a pinned one gives way to its
    /// project's elsewhere too. Else the nearest,
    /// but for a pinned one, whose neighbours are any project's. Nil with none left.
    static func successor(of shown: SidebarDestination, without removed: Set<SidebarDestination>, in entries: [Self],
                          project: (SidebarDestination) -> String?) -> SidebarDestination? {
        // Each folder's rows, and the rows of no folder under each heading.
        let lists = entries.map(\.children) + entries.split(whereSeparator: \.isHeading).map(Array.init)
        let rows = lists.lazy.map { $0.compactMap { row in
            switch row.destination { case .session, .remoteSession: row.destination; default: nil }
        } }
        guard let list = rows.first(where: { $0.contains(shown) }), let index = list.firstIndex(of: shown) else { return nil }
        let left = (list[(index + 1)...] + list[..<index].reversed()).filter { !removed.contains($0) }
        let home = project(shown)
        if let near = left.first(where: { project($0) == home }) { return near }
        // Pinned rows and their folder are apart: the project may have others under another heading.
        let elsewhere = home == nil ? nil : rows.lazy.joined().first { !removed.contains($0) && $0 != shown && project($0) == home }
        // Those pinned beside it are any project's, and no neighbours of it.
        let pinned = entries.contains { $0.pinned && $0.destination == shown }
        return elsewhere ?? (pinned ? nil : left.first)
    }

    /// The Chats folder's id.
    static let chatsID = "chats"
    /// The Pinned heading's id.
    static let pinnedID = "label:pinned"
    /// The Projects heading's id: it offers New Project under the pointer.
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

