import AppKit
import Testing

private let sidebarProject = Project(id: "p1", name: "Project", repo: "o/r", color: nil, workspace: "/tmp")
private func workspaceSession(_ id: String, created: String?, project: String = "p1", url: String = "") -> WorkspaceSession {
    .init(id: id, projectId: project, workspace: "/tmp", worktree: "/tmp/\(id)", title: id,
          branch: id, url: url, createdAt: created)
}

@Test func theSidebarListsProjectsWithTheirSessionsThenOrphans() {
    let sessions = [workspaceSession("new", created: "2026-02", url: "https://example.com/task"),
                    workspaceSession("old", created: nil),
                    workspaceSession("orphan", created: "2026-01", project: "deleted")]
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: sessions)
    // Dashboard, Pull Requests, Automation, Tasks (sessions nested), Sessions (orphans); no chat, no Chats.
    #expect(entries.map(\.id) == ["overview", "pull-requests", "automation", "label:projects", "project:p1", "label:sessions", "session:orphan"])
    #expect(entries.first { $0.id == "project:p1" }?.children.map(\.id) == ["session:old", "session:new"])
    for session in sessions {
        #expect(entries.flatMap(\.descendants).filter { $0.destination == .session(session.id) }.count == 1)
    }
    #expect(entries.filter { $0.role == .label }.allSatisfy { $0.destination == nil && $0.children.isEmpty })
    #expect(Set(entries.flatMap(\.descendants).map(\.id)).count == entries.flatMap(\.descendants).count)
}

@Test func theReportedSidebarUsesTheResolvedMacOrder() {
    let sessions = [workspaceSession("old", created: "2026-01"), workspaceSession("new", created: "2026-02")]
    let chat = ChatThreadShell(id: "c", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    var order = SidebarOrder(sessions: ["new", "old"])
    func groups() -> [RemoteSessionReport.Group] {
        SidebarEntry.make(projects: [sidebarProject], sessions: sessions, order: order, chats: [chat]).compactMap(\.remoteGroup)
    }
    #expect(groups() == [.init(folder: "p1", items: ["new", "old"]), .init(folder: "chats", items: ["chat:c"])])
    order.sessions = ["old", "new"]
    #expect(groups().first?.items == ["old", "new"])
    order.list.groupsProjects = false
    order.list.groupsChats = false
    #expect(groups().flatMap(\.items) == ["old", "new", "chat:c"])
    order.list.only = ["chats"]
    #expect(groups() == [.init(folder: nil, items: ["chat:c"])])
}

/// What the menu beside Tasks chooses: the folders, the order, what is left out, and rows of one line or two.
@Test func theTasksMenuDecidesHowTheyAreListed() {
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp"),
                    Project(id: "p3", name: "Empty", repo: "o/t", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("a", created: "2026-01-01T00:00:00Z"), workspaceSession("b", created: "2026-01-02T00:00:00Z"),
                    workspaceSession("x", created: "2026-01-03T00:00:00Z", project: "p2")]
    let chat = ChatThreadShell(id: "c", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    let now = Date(timeIntervalSince1970: 1_768_000_000) // 2026-01-09
    let activity = ["session:a": now.addingTimeInterval(-3_600), "session:b": now.addingTimeInterval(-5 * 86_400),
                    "session:x": now.addingTimeInterval(-7_200), "chat:c": now.addingTimeInterval(-60)]
    let status = ["a": SidebarSessionStatus(live: true, cli: "claude"), "b": SidebarSessionStatus(live: true, needsInput: true, cli: "codex"),
                  "x": SidebarSessionStatus(live: true, busy: true, cli: "claude", since: now.addingTimeInterval(-600))]
    func tasks(kept: SidebarDestination? = nil, _ change: (inout SidebarListOptions) -> Void) -> [SidebarEntry] {
        var order = SidebarOrder()
        change(&order.list)
        return Array(SidebarEntry.make(projects: projects, sessions: sessions, status: status, order: order, chats: [chat],
                                       activity: activity, kept: kept, now: now).drop { $0.id != SidebarEntry.projectsID })
    }
    func ids(kept: SidebarDestination? = nil, _ change: (inout SidebarListOptions) -> Void) -> [String] {
        tasks(kept: kept, change).dropFirst().flatMap { [$0.id] + $0.children.map(\.id) }
    }
    #expect(ids { _ in } == ["project:p1", "session:a", "session:b", "project:p2", "session:x", "project:p3", "chats", "chat:c"])
    #expect(ids { $0.hidesEmptyProjects = true }.contains("project:p3") == false)
    #expect(ids(kept: .project("p3")) { $0.hidesEmptyProjects = true }.contains("project:p3"), "but the one shown, as one just made is")
    #expect(SidebarListOptions().with { $0.hidesEmptyProjects = true }.leavesOut && !SidebarListOptions().leavesOut)
    // Sorted within each folder, or across them all without the folders.
    #expect(ids { $0.sort = .created }.prefix(3) == ["project:p1", "session:b", "session:a"])
    #expect(ids { $0.sort = .priority }.prefix(3) == ["project:p1", "session:b", "session:a"], "the active one first")
    #expect(ids { $0.groupsProjects = false; $0.groupsChats = false; $0.sort = .priority } == ["session:x", "session:b", "chat:c", "session:a"],
            "by when each became active, then the latest")
    let loose = tasks { $0.groupsProjects = false }
    #expect(loose.first { $0.id == "session:x" }?.subtitle == "Second", "without its folder a session says its project")
    #expect(ids { $0.projectsByActivity = true }.filter { $0.hasPrefix("project:") } == ["project:p2", "project:p1", "project:p3"])
    // Left out, but never the one shown; the heading says that some are.
    #expect(ids { $0.only = ["p2"] } == ["project:p2", "session:x"])
    #expect(ids { $0.cli = "codex" } == ["project:p1", "session:b"])
    #expect(ids { $0.days = 3 } == ["project:p1", "session:a", "project:p2", "session:x", "chats", "chat:c"])
    #expect(ids(kept: .session("b")) { $0.only = ["p2"] } == ["project:p1", "session:b", "project:p2", "session:x"])
    #expect(tasks { $0.cli = "codex" }.first?.filtering == true && tasks { _ in }.first?.filtering == false)
    #expect(tasks { $0.twoLines = true }.flatMap(\.descendants).filter { $0.previewKey != nil }.allSatisfy { $0.twoLines })
    #expect(tasks { _ in }.flatMap(\.descendants).allSatisfy { !$0.twoLines })

    #expect(SidebarListOptions().toggling("p1").only == ["p1"])
    #expect(SidebarListOptions().toggling("p1").toggling("p1").only == nil, "with none left all are listed")
    var order = SidebarOrder(projects: ["p2", "p1"])
    order.list.only = ["p1"]
    #expect(order.removing(project: "p1") == SidebarOrder(projects: ["p2"]), "a deleted project is no filter")

    // A paired Mac's section is listed the same but for its projects, which are its own.
    order.setList(order.list(on: "mac").with { $0.sort = .created; $0.only = ["r1", "r2"] }, on: "mac")
    #expect(order.list.only == ["p1"] && order.list.sort == .created && order.list(on: "mac").only == ["r1", "r2"] && order.leavesOut)
    #expect(order.pruned(paired: ["mac"]) { _ in nil } == order, "its projects not read yet")
    #expect(order.pruned(paired: ["mac"]) { _ in ["r2"] }.remoteOnly == ["mac": ["r2"]])
    #expect(order.pruned(paired: []) { _ in nil }.remoteOnly.isEmpty, "a Mac no longer paired")
}

/// Each item of the Tasks menu chooses the options it names.
@MainActor @Test func theTasksMenuTellsWhatWasChosen() throws {
    var chosen: SidebarListOptions?
    func pick(_ path: [String], from options: SidebarListOptions = .init()) throws -> SidebarListOptions? {
        chosen = nil
        var menu: NSMenu? = SidebarListMenu(options) { chosen = $0 }.menu(projects: [("p1", "Project")])
        for title in path.dropLast() { menu = try #require(menu?.items.first { $0.title == title }?.submenu) }
        let item = try #require(menu?.items.last { $0.title == path.last })
        if let action = item.action { _ = (item.target as? NSObject)?.perform(action, with: item) }
        return chosen
    }
    #expect(try pick(["Two Lines"])?.twoLines == true)
    #expect(try pick(["Single Line"]) == nil, "chosen already")
    #expect(try pick(["Group By", "Chats"])?.groupsChats == false)
    #expect(try pick(["Sort By", "Active First"])?.sort == .priority)
    #expect(try pick(["Sort By", "Last Activity"])?.projectsByActivity == true)
    #expect(try pick(["Filter", "Project", "Project"])?.only == ["p1"])
    #expect(try pick(["Filter", "Past Day"])?.days == 1)
    #expect(try pick(["Filter", "Clear Filters"]) == nil, "nothing to clear")
    #expect(try pick(["Filter", "Clear Filters"], from: .init(cli: "codex", days: 7)) == .init())
}

/// Active First: a row keeps its place while it is loading, yellow or green, and moves only as it goes idle.
@Test func aRowMovesOnlyOnceItIsIdle() {
    let sessions = ["a", "b", "c", "d"].map { workspaceSession($0, created: "2026-01-01T00:00:00Z") }
    let working = SidebarSessionStatus(live: true, busy: true), waiting = SidebarSessionStatus(live: true, busy: true, needsInput: true)
    let done = SidebarSessionStatus(live: true, done: true), idle = SidebarSessionStatus(live: true)
    var places = SidebarPlaces(), now = Date(timeIntervalSince1970: 1_768_000_000)
    var status = ["a": idle, "b": idle, "c": idle, "d": idle]
    var order = SidebarOrder()
    order.list.sort = .priority
    func ids(_ change: [String: SidebarSessionStatus], after wait: TimeInterval = 60) -> [String] {
        now += wait
        status.merge(change) { $1 }
        places.note(status: status, chats: [], remote: [], activity: [:], now: now)
        return SidebarEntry.make(projects: [sidebarProject], sessions: sessions, status: status, order: order, places: places, now: now)
            .first { $0.id == "project:p1" }?.children.compactMap(\.sessionID) ?? []
    }
    #expect(ids(["c": working]) == ["c", "a", "b", "d"])
    #expect(ids(["b": working]) == ["c", "b", "a", "d"], "one that starts goes after the last active one")
    #expect(ids(["d": working]) == ["c", "b", "d", "a"])
    #expect(ids(["d": waiting]) == ["c", "b", "d", "a"], "yellow stays")
    #expect(ids(["c": done]) == ["c", "b", "d", "a"], "green stays")
    #expect(ids(["c": working, "d": working]) == ["c", "b", "d", "a"], "and so does one that goes on")
    #expect(ids(["b": done]) == ["c", "b", "d", "a"])
    #expect(ids(["b": idle]) == ["c", "b", "d", "a"], "seen, it does not move right away")
    #expect(places.nextMove(after: now) == now + SidebarPlaces.linger)
    #expect(ids([:], after: SidebarPlaces.linger) == ["c", "d", "b", "a"], "idle a while, it goes under the last active one")
    #expect(places.nextMove(after: now) == nil)
    #expect(ids(["c": idle]) == ["c", "d", "b", "a"])
    #expect(ids(["c": working]) == ["c", "d", "b", "a"], "active again before that, it has not moved")
    #expect(places.nextMove(after: now) == nil)
    #expect(ids(["c": idle]) == ["c", "d", "b", "a"])
    #expect(ids([:], after: SidebarPlaces.linger) == ["d", "c", "b", "a"], "over those idle before it")
    #expect(ids(["c": working]) == ["d", "c", "b", "a"], "and starts again where it stands")
}

/// Projects by Last Activity go by the time alone: a finished session nobody has opened holds none on top.
@Test func aGreenSessionDoesNotHoldItsProjectOnTop() {
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("green", created: "2026-01-01T00:00:00Z"), workspaceSession("new", created: "2026-01-01T00:00:00Z", project: "p2")]
    let now = Date(timeIntervalSince1970: 1_768_000_000)
    let status = ["green": SidebarSessionStatus(live: true, done: true), "new": SidebarSessionStatus(live: true)]
    var order = SidebarOrder()
    order.list.projectsByActivity = true
    let rows = SidebarEntry.make(projects: projects, sessions: sessions, status: status, order: order,
                                 activity: ["session:green": now.addingTimeInterval(-86_400), "session:new": now.addingTimeInterval(-60)], now: now)
    #expect(rows.map(\.id).filter { $0.hasPrefix("project:") } == ["project:p2", "project:p1"])
}

/// What is not an agent at work or a message leaves an idle chat where it is, and a turn queued after another
/// does not send a chat behind the others.
@Test func aChatKeepsItsPlaceThroughARenameAndAQueuedTurn() {
    func chat(_ id: String, _ state: String, turn: String, updated: String) -> ChatThreadShell {
        ChatThreadShell(id: id, projectId: ChatProject.standalone, title: id, workingDirectory: "/tmp", createdAt: "2026-01-01T00:00:00Z",
                        updatedAt: updated, latestTurn: .init(state: state, startedAt: turn))
    }
    var places = SidebarPlaces(), order = SidebarOrder()
    order.list.sort = .priority
    func ids(_ chats: [ChatThreadShell]) -> [String] {
        places.note(status: [:], chats: chats, remote: [], activity: [:], now: Date(timeIntervalSince1970: 1_768_000_000))
        return SidebarEntry.make(projects: [], sessions: [], order: order, chats: chats, places: places)
            .first { $0.id == SidebarEntry.chatsID }?.children.compactMap(\.chatID) ?? []
    }
    let old = chat("old", "completed", turn: "2026-01-02T00:00:00Z", updated: "2026-01-02T00:00:00Z")
    let new = chat("new", "completed", turn: "2026-01-03T00:00:00Z", updated: "2026-01-03T00:00:00Z")
    #expect(ids([old, new]) == ["new", "old"])
    #expect(ids([chat("old", "completed", turn: "2026-01-02T00:00:00Z", updated: "2026-01-04T00:00:00Z"), new]) == ["new", "old"])
    let first = chat("old", "running", turn: "2026-01-05T00:00:00Z", updated: ""), second = chat("new", "running", turn: "2026-01-05T00:01:00Z", updated: "")
    #expect(ids([first, second]) == ["old", "new"])
    #expect(ids([chat("old", "running", turn: "2026-01-05T00:02:00Z", updated: ""), second]) == ["old", "new"])
}

/// One that starts working joins those already running below them, whatever its place in the manual order.
@Test func aResumedSessionGoesBelowThoseAlreadyRunning() {
    let sessions = ["a", "b", "c", "d"].map { workspaceSession($0, created: "2026-01-01T00:00:00Z") }
    let now = Date(timeIntervalSince1970: 1_768_000_000)
    let status = ["a": SidebarSessionStatus(live: true, busy: true, since: now.addingTimeInterval(-1)),
                  "b": SidebarSessionStatus(live: true, busy: true, since: now.addingTimeInterval(-60)),
                  "c": SidebarSessionStatus(live: true, busy: true, since: now.addingTimeInterval(-600))]
    var order = SidebarOrder()
    order.list.sort = .priority
    let rows = SidebarEntry.make(projects: [sidebarProject], sessions: sessions, status: status, order: order, now: now)
    #expect(rows.first { $0.id == "project:p1" }?.children.compactMap(\.sessionID) == ["c", "b", "a", "d"])
}

/// A removed session gives way to the next in its folder, else the one before, and never to another project's.
@Test func aRemovedSessionGivesWayToItsNeighbourInTheProject() {
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let sessions = [("a", "p1"), ("b", "p1"), ("c", "p1"), ("x", "p2")].map { workspaceSession($0.0, created: "2026-01-01T00:00:00Z", project: $0.1) }
    let owners = Dictionary(uniqueKeysWithValues: sessions.map { (SidebarDestination.session($0.id), $0.projectId) })
    func next(_ shown: String, without removed: [String] = [], folders: Bool = true) -> SidebarDestination? {
        var order = SidebarOrder()
        order.list.groupsProjects = folders
        order.sessions = folders ? [] : ["a", "x", "b", "c"]
        return SidebarEntry.successor(of: .session(shown), without: Set((removed + [shown]).map { .session($0) }),
                                      in: SidebarEntry.make(projects: projects, sessions: sessions, order: order), project: { owners[$0] })
    }
    #expect(next("a") == .session("b") && next("b") == .session("c"))
    #expect(next("c") == .session("b"), "the last gives way to the one before")
    #expect(next("a", without: ["b"]) == .session("c"), "one removed with it is passed over")
    #expect(next("x") == nil, "none left in the project")
    #expect(next("a", folders: false) == .session("b"), "its own project's before the nearest")
    #expect(next("x", folders: false) == .session("b"))
}

/// Pinned rows stand over Tasks as pinned or dragged, whatever Tasks is sorted or filtered by, and are listed nowhere else.
@Test func pinnedRowsStandOverTasksInTheirOwnOrder() {
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let sessions = [("a", "p1"), ("b", "p1"), ("x", "p2"), ("y", "p2")].map { workspaceSession($0.0, created: "2026-01-01", project: $0.1) }
    let chat = ChatThreadShell(id: "c", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    var order = SidebarOrder()
    func entries() -> [SidebarEntry] { Array(SidebarEntry.make(projects: projects, sessions: sessions, order: order, chats: [chat]).dropFirst(3)) }
    func ids() -> [String] { entries().flatMap(\.descendants).map(\.id) }
    let plain = ids()
    for key in ["session:a", "project:p2", "chat:c", "session:x", "session:gone"] { order.togglePin(key) }
    #expect(ids() == ["label:pinned", "session:a", "project:p2", "session:y", "chat:c", "session:x", "label:projects", "project:p1", "session:b"])
    #expect(entries().first { $0.id == "session:a" }?.subtitle == sidebarProject.name)

    order.movePinned("chat:c", before: "session:a")
    order.movePinned("project:p2", before: nil)
    let pinned = ["label:pinned", "chat:c", "session:a", "session:x", "project:p2", "session:y"]
    #expect(Array(ids().prefix(6)) == pinned)
    order.list.sort = .priority
    order.list.only = ["p1"]
    #expect(Array(ids().prefix(6)) == pinned, "neither sorted nor filtered with Tasks")
    order.list = .init()
    order.list.groupsProjects = false
    #expect(ids() == pinned + ["label:projects", "session:b"])
    order.list = .init()

    // Closed, its rows are hidden and not back in Tasks.
    order.hiddenSections = ["label:pinned"]
    #expect(ids() == ["label:pinned", "label:projects", "project:p1", "session:b"])
    order.hiddenSections = []

    // The one pinned session of a project gives way to the project's others, under Tasks.
    let owners = Dictionary(uniqueKeysWithValues: sessions.map { (SidebarDestination.session($0.id), $0.projectId) })
    #expect(SidebarEntry.successor(of: .session("a"), without: [.session("a")], in: entries(), project: { owners[$0] }) == .session("b"))
    #expect(SidebarEntry.successor(of: .session("b"), without: [.session("b")], in: entries(), project: { owners[$0] }) == .session("a"))
    let gone = Set(["a", "b"].map(SidebarDestination.session))
    #expect(SidebarEntry.successor(of: .session("a"), without: gone, in: entries(), project: { owners[$0] }) == nil, "never another project's")

    #expect(!order.removing(project: "p2").pinned.contains("project:p2"))
    order.togglePin("chat:c"); order.togglePin("chat:c")
    #expect(order.pinned.last == "chat:c", "pinned again, it is last")
    for key in order.pinned { order.togglePin(key) }
    #expect(ids() == plain, "with nothing pinned there is no heading")
}

/// A paired Mac's rows are pinned with this Mac's, in the one order, say which Mac they are on, and go with it.
@Test func aPairedMacsRowsArePinnedWithThisMacs() {
    let section = SidebarRemoteSection(peer: RemotePeer(id: "ab", name: "Studio", reach: .online),
                                       sessions: [workspaceSession("a", created: "2026-01", project: "r1"), workspaceSession("b", created: "2026-02", project: "r2")],
                                       projects: [RemoteProject(id: "r1", name: "One"), RemoteProject(id: "r2", name: "Two")])
    var order = SidebarOrder()
    order.pinned = ["remote-project:ab:r2", "session:here", "remote-session:ab:a"]
    func rows(_ reach: RemotePeer.Reach = .online) -> [SidebarEntry] {
        var section = section
        if reach != .online { section = SidebarRemoteSection(peer: RemotePeer(id: "ab", name: "Studio", reach: reach), sessions: section.sessions, projects: section.projects) }
        return Array(SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("here", created: "2026-01")], order: order, remote: [section]).dropFirst(3))
    }
    #expect(rows().flatMap(\.descendants).map(\.id) == ["label:pinned", "remote-project:ab:r2", "remote-session:ab:b", "session:here", "remote-session:ab:a",
                                                        "label:projects", "project:p1", "label:remote:ab", "remote-project:ab:r1"])
    #expect(rows()[1...3].map(\.subtitle) == ["Studio", sidebarProject.name, "One · Studio"] && rows()[1...3].allSatisfy(\.pinned))
    order.movePinned("remote-session:ab:a", before: "session:here")
    #expect(rows()[1...3].map(\.id) == ["remote-project:ab:r2", "remote-session:ab:a", "session:here"])
    // Its section closed, they are still there; the Mac away, they are not, and keep their places.
    order.hiddenSections = ["label:remote:ab"]
    #expect(rows().prefix(4).map(\.id) == ["label:pinned", "remote-project:ab:r2", "remote-session:ab:a", "session:here"])
    #expect(rows(.offline).map(\.id) == ["label:pinned", "session:here", "label:projects", "project:p1"])
    #expect(order.pruned(paired: ["ab"]) { _ in nil }.pinned == order.pinned)
    #expect(order.pruned(paired: []) { _ in nil }.pinned == ["session:here"])
}

/// Last Activity is no order of its own any more: a list kept so is by priority, the rest of its choices as they were.
@Test func aListKeptByLastActivityIsByPriority() throws {
    let kept = try JSONEncoder().encode(SidebarListOptions(sort: .priority, days: 7, twoLines: true))
    let old = String(decoding: kept, as: UTF8.self).replacingOccurrences(of: "\"priority\"", with: "\"activity\"")
    #expect(try JSONDecoder().decode(SidebarListOptions.self, from: Data(old.utf8)) == .init(sort: .priority, days: 7, twoLines: true))
}

/// While voice control listens each session's key shows with no ⌘ held, and goes when it stops.
@MainActor @Test func sessionKeysStayWhileVoiceControlListens() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    func sidebar(listens: Bool) -> CocoaSidebar {
        .init(entries: SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("first", created: "2026-01")]),
              selection: .overview, sessionShortcuts: ["first": "⌘1"], keepsSessionShortcuts: listens,
              onSelect: { _ in })
    }
    let coordinator = CocoaSidebar.Coordinator(parent: sidebar(listens: false), preferences: preferences)
    defer { coordinator.stopShortcutHints() }
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    let window = NSWindow(contentRect: outline.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = outline
    func keys() -> [String] {
        window.layoutIfNeeded()
        return (0..<outline.numberOfRows).compactMap { outline.view(atColumn: 0, row: $0, makeIfNecessary: true) }
            .flatMap(\.subviews).compactMap { $0 as? NSTextField }.filter { !$0.isHidden && $0.stringValue.hasPrefix("⌘") }.map(\.stringValue)
    }
    coordinator.update(sidebar(listens: false))
    #expect(keys().isEmpty)
    coordinator.update(sidebar(listens: true))
    #expect(keys() == ["⌘1"])
    coordinator.update(sidebar(listens: false))
    #expect(keys().isEmpty)
}

@MainActor @Test func cocoaOutlineRetainsNodesSelectionAndExpansionAcrossRefresh() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    var selected: SidebarDestination = .overview
    func sidebar(_ sessions: [WorkspaceSession], selection: SidebarDestination) -> CocoaSidebar {
        .init(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions),
              selection: selection, onSelect: { selected = $0 })
    }
    let first = workspaceSession("first", created: "2026-01")
    let value = sidebar([first], selection: .overview)
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    func node(_ id: String) throws -> CocoaSidebar.Node {
        try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == id })
    }
    let original = try node("session:first")
    outline.selectRowIndexes(IndexSet(integer: outline.row(forItem: original)), byExtendingSelection: false)
    #expect(selected == .session("first"))
    let second = workspaceSession("second", created: "2026-02")
    coordinator.update(sidebar([first, second], selection: selected))
    #expect(try node("session:first") === original)
    #expect(outline.item(atRow: outline.selectedRow) as? CocoaSidebar.Node === original)
    let project = try node("project:p1")
    #expect(project.children.map(\.entry.id) == ["session:first", "session:second"])
    coordinator.update(sidebar([first, second], selection: .overview))
    outline.collapseItem(project)
    coordinator.update(sidebar([first, second], selection: .session("first")))
    #expect(outline.isItemExpanded(project), "a session chosen elsewhere opens its folder")
    #expect((outline.item(atRow: outline.selectedRow) as? CocoaSidebar.Node)?.entry.id == "session:first")
    outline.collapseItem(project)
    coordinator.update(sidebar([first], selection: .project("p1")))
    #expect(!outline.isItemExpanded(project))
    // A project's page, or the New Task its row opened, shows its row selected.
    #expect(outline.item(atRow: outline.selectedRow) as? CocoaSidebar.Node === project)
    #expect(preferences.stringArray(forKey: "sidebar.collapsed")?.contains("project:p1") == true)
}

@Test func sidebarSessionRowsCarryAgentStatus() {
    let sessions = [workspaceSession("busy", created: "2026-01"), workspaceSession("stopped", created: "2026-02")]
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: sessions,
                                    status: ["busy": .init(live: true, busy: true, cli: "claude")])
    let rows = entries.flatMap(\.descendants)
    #expect(rows.first { $0.id == "session:busy" }?.role == .session(.init(live: true, busy: true, cli: "claude")))
    #expect(rows.first { $0.id == "session:stopped" }?.role == .session(.init()))
    #expect(rows.first { $0.id == "session:stopped" }?.tooltip?.contains("Stopped") == true)
    #expect(rows.first { $0.id == "project:p1" }?.role == .project)
}

@MainActor @Test func faviconFallbackIsLimitedToPublicHosts() {
    #expect(FaviconStore.isPublicHost("github.com") && FaviconStore.isPublicHost("issues.apache.org"))
    for host in ["localhost", "jira", "jira.internal", "build.corp", "printer.local", "nas.lan", "10.0.0.4", "::1", "app.test"] {
        #expect(!FaviconStore.isPublicHost(host), "\(host) should stay private")
    }
}

/// A section heading is set in the sidebar's own heading font, not the source list's group font:
/// the list styles a cell's `textField` as it displays a group row, so a heading keeps none.
@MainActor @Test func sectionHeadingKeepsTheSidebarsHeadingFont() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-heading")
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("orphan", created: nil, project: "deleted")]),
                             selection: .overview, onSelect: { _ in })
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.headerView = nil
    outline.style = .sourceList
    outline.rowSizeStyle = .medium
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    scroll.documentView = outline
    let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = scroll
    coordinator.update(value)
    outline.expandItem(nil, expandChildren: true)
    window.layoutIfNeeded(); outline.displayIfNeeded()
    let expected = SidebarMetrics.headingFont
    var headings = 0
    for row in 0..<outline.numberOfRows {
        guard let node = outline.item(atRow: row) as? CocoaSidebar.Node, node.entry.isHeading,
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView else { continue }
        let title = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == node.entry.title })
        #expect(title.font == expected, "\(node.entry.title) is set in \(String(describing: title.font))")
        headings += 1
    }
    #expect(headings >= 2)
    window.close()
}

/// A session in its project's folder has its name under the project's, and one in no folder where the icon is;
/// each has its dot at the trailing edge, in line with every other.
@MainActor @Test func aSessionsNameLinesUpWithItsProjectsAndItsDotEndsTheRow() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-columns")
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("loose", created: nil, project: "deleted"),
                                                                                               workspaceSession("nested", created: nil)],
                                                                 status: ["loose": .init(live: true, done: true), "nested": .init(live: true, done: true)]),
                             selection: .overview, onSelect: { _ in })
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.headerView = nil
    outline.style = .sourceList
    outline.rowSizeStyle = .medium
    outline.indentationPerLevel = 0
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    scroll.documentView = outline
    let window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = scroll
    coordinator.update(value)
    outline.expandItem(nil, expandChildren: true)
    window.layoutIfNeeded(); outline.displayIfNeeded()
    var titleX: [String: CGFloat] = [:], dotX: [String: CGFloat] = [:], rowEnd: CGFloat = 0
    for row in 0..<outline.numberOfRows {
        guard let node = outline.item(atRow: row) as? CocoaSidebar.Node,
              let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView else { continue }
        cell.needsLayout = true; cell.layoutSubtreeIfNeeded()
        let title = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == node.entry.title })
        titleX[node.entry.id] = cell.convert(title.frame, to: outline).minX
        if let dot = cell.subviews.compactMap({ $0 as? SidebarStatusDot }).first, !dot.isHidden {
            dotX[node.entry.id] = cell.convert(dot.frame, to: outline).midX
        }
        if case .project = node.entry.role { rowEnd = cell.convert(cell.bounds, to: outline).maxX }
    }
    window.close()
    let loose = try #require(titleX["session:loose"])
    let project = try #require(titleX["project:p1"]), nested = try #require(titleX["session:nested"])
    #expect(nested == project && loose < project, "a session in a folder is under its name, one in none where its icon would be")
    let looseDot = try #require(dotX["session:loose"]), nestedDot = try #require(dotX["session:nested"])
    #expect(looseDot == nestedDot && nestedDot < rowEnd && nestedDot > rowEnd - 18, "the dots in one line at the rows' end")
}

@MainActor @Test func sessionReorderStaysInsideItsProjectAndTheDraggedOrderIsTheApps() throws {
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("x", created: "2026-02", project: "p2"),
                    workspaceSession("b", created: "2026-03"), workspaceSession("c", created: "2026-04")]
    let moved = try #require(AppViewModel.reordered(sessions, movingSession: "c", before: "a"))
    // Siblings trade their own slots; the other project's session keeps its place.
    #expect(moved.map(\.id) == ["c", "x", "a", "b"])
    #expect(try #require(AppViewModel.reordered(moved, movingSession: "c", before: nil)).map(\.id) == ["a", "x", "b", "c"])
    #expect(AppViewModel.reordered(sessions, movingSession: "a", before: "x") == nil)
    #expect(AppViewModel.reordered(sessions, movingSession: "a", before: "b") == nil)
    #expect(AppViewModel.reordered(sessions, movingSession: "missing", before: nil) == nil)

    // The dragged order wins over creation order; ids it does not know come last, ids that are gone are ignored.
    let dragged = ["gone", "c", "x", "a", "b"]
    #expect(SidebarEntry.displayOrder(sessions.shuffled(), dragged: dragged).map(\.id) == ["c", "x", "a", "b"])
    #expect(SidebarEntry.displayOrder(sessions + [workspaceSession("new", created: "2025-01")], dragged: dragged).last?.id == "new")
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp"),
                    Project(id: "p3", name: "Third", repo: "o/t", color: nil, workspace: "/tmp")]
    #expect(SidebarEntry.displayOrder(projects, dragged: ["p3", "gone", "p1"]).map(\.id) == ["p3", "p1", "p2"])
    let entries = SidebarEntry.make(projects: projects, sessions: sessions, order: .init(projects: ["p2"], sessions: dragged))
    #expect(entries.filter { $0.projectID != nil }.map(\.id) == ["project:p2", "project:p1", "project:p3"])
    #expect(entries.first { $0.id == "project:p1" }?.children.map(\.id) == ["session:c", "session:a", "session:b"])
    // It survives a relaunch through the app's own preferences.
    let preferences = TestDefaults.store("cascade-sidebar-order-test")
    #expect(UserDefaultsSidebarOrderStore(preferences: preferences).load() == SidebarOrder())
    let arranged = SidebarOrder(projects: ["p2"], sessions: dragged, pinned: ["project:p2", "chat:c"], hiddenSections: ["label:sessions"],
                                list: .init(groupsChats: false, sort: .priority, only: ["p2"], days: 7, twoLines: true))
    UserDefaultsSidebarOrderStore(preferences: preferences).save(arranged)
    #expect(UserDefaultsSidebarOrderStore(preferences: preferences).load() == arranged)
}

/// A project row is a folder until an icon is chosen for it in the project's forms, and the
/// draft those forms edit sends the icon to the backend, storing nothing for the folder.
@MainActor @Test func projectRowsDrawTheIconChosenForThem() throws {
    #expect(SidebarEntry.make(projects: [sidebarProject], sessions: []).first { $0.id == "project:p1" }?.symbol == ProjectDraft.defaultIcon)
    let iconed = Project(id: "p1", name: "Project", repo: "o/r", color: nil, workspace: "/tmp", icon: "hammer")
    #expect(SidebarEntry.make(projects: [iconed], sessions: []).first { $0.id == "project:p1" }?.symbol == "hammer")
    #expect(Project(id: "p1", name: "Project", repo: "o/r", color: nil, workspace: "/tmp", icon: "").symbol == ProjectDraft.defaultIcon)
    // One saved on a newer macOS, which this one has no symbol for, is drawn as the folder.
    #expect(Project(id: "p1", name: "Project", repo: "o/r", color: nil, workspace: "/tmp", icon: "no.such.symbol").symbol == ProjectDraft.defaultIcon)
    #expect(SidebarIcons.rowSymbol("hammer") != nil)

    #expect(ProjectDraft(iconed).icon == "hammer")
    #expect(ProjectDraft(sidebarProject).icon.isEmpty)
    let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ProjectDraft(iconed))) as? [String: Any]
    #expect(body?["icon"] as? String == "hammer")
}

@MainActor private final class SidebarDropInfo: NSObject, @MainActor NSDraggingInfo {
    let draggingPasteboard = NSPasteboard(name: .init("cascade-sidebar-test-\(UUID().uuidString)"))
    init(placement: String) {
        super.init()
        draggingPasteboard.clearContents()
        draggingPasteboard.setString(placement, forType: CocoaSidebar.dragType)
    }
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 0 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
                                searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

@MainActor @Test func draggingASidebarRowMovesItAmongItsSiblingsAndKeepsItListed() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp"),
                    Project(id: "p3", name: "Third", repo: "o/t", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("b", created: "2026-02"),
                    workspaceSession("c", created: "2026-03"), workspaceSession("x", created: "2026-04", project: "p2"),
                    workspaceSession("orphan", created: "2026-05", project: "deleted")]
    var moves: [String] = []
    var value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions),
                             selection: .overview, onSelect: { _ in })
    value.onMoveProject = { moves.append("project \($0) before \($1 ?? "end")") }
    value.onMoveSession = { moves.append("session \($0) before \($1 ?? "end")") }
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    func rows() -> [String] { (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? CocoaSidebar.Node)?.entry.id } }
    func node(_ id: String) throws -> CocoaSidebar.Node {
        try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == id })
    }
    func root(_ id: String) throws -> Int { outline.childIndex(forItem: try node(id)) }
    func drop(_ placement: String, on item: CocoaSidebar.Node?, at index: Int) -> Bool {
        let info = SidebarDropInfo(placement: placement)
        defer { info.draggingPasteboard.releaseGlobally() }
        guard coordinator.outlineView(outline, validateDrop: info, proposedItem: item, proposedChildIndex: index) == .move else { return false }
        return coordinator.outlineView(outline, acceptDrop: info, item: item, childIndex: index)
    }
    let before = rows()

    // Rows that must not move, and drops that leave a row's own list.
    #expect(coordinator.outlineView(outline, pasteboardWriterForItem: try node("session:orphan")) == nil)
    #expect(coordinator.outlineView(outline, pasteboardWriterForItem: try node("label:projects")) == nil)
    #expect(coordinator.outlineView(outline, pasteboardWriterForItem: try node("session:b")) != nil)
    #expect(!drop("session:a", on: try node("project:p2"), at: 0))
    #expect(!drop("session:a", on: nil, at: try root("project:p2")))
    // Dropping a row where it already is moves nothing.
    #expect(!drop("session:a", on: try node("project:p1"), at: 0))
    #expect(!drop("session:a", on: try node("project:p1"), at: 1))
    #expect(rows() == before && moves.isEmpty)

    // A session moves among its project's sessions, by gap or by landing on a sibling.
    #expect(drop("session:c", on: try node("project:p1"), at: 0))
    #expect(drop("session:a", on: try node("project:p1"), at: 3))
    #expect(drop("session:a", on: try node("session:c"), at: -1))
    #expect(moves == ["session c before a", "session a before end", "session a before c"])
    #expect(try node("project:p1").children.map(\.entry.id) == ["session:a", "session:c", "session:b"])

    // A project moves within Projects, carrying its sessions; among another project's sessions lands after it.
    moves = []
    #expect(drop("project:p3", on: try node("project:p1"), at: -1))
    #expect(drop("project:p3", on: try node("project:p1"), at: 1))
    #expect(drop("project:p1", on: nil, at: try root("project:p2") + 1))
    #expect(moves == ["project p3 before p1", "project p3 before p2", "project p1 before end"])

    // Every row is still listed, and the model's answer in the new order is not a reload.
    #expect(rows().sorted() == before.sorted())
    let kept = try node("session:b")
    let answer = ["p3", "p2", "p1"]
    value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions,
                                                    order: .init(projects: answer, sessions: ["a", "c", "b"])),
                         selection: .overview, onSelect: { _ in })
    value.onMoveProject = { moves.append("project \($0) before \($1 ?? "end")") }
    value.onMoveSession = { moves.append("session \($0) before \($1 ?? "end")") }
    let shown = rows()
    coordinator.update(value)
    #expect(rows() == shown)
    #expect(try node("session:b") === kept)

    // Dropped ON a row, the dragged row takes its place — so one step down is a real move,
    // and a project's open sessions count as the project.
    moves = []
    #expect(drop("project:p3", on: try node("project:p2"), at: -1))
    #expect(drop("project:p1", on: try node("project:p2"), at: 0))
    #expect(drop("project:p1", on: try node("session:x"), at: -1))
    #expect(drop("session:a", on: try node("session:c"), at: -1))
    // A session dropped on its own folder's row goes to the top; the top one stays put.
    #expect(!drop("session:c", on: try node("project:p1"), at: -1))
    #expect(drop("session:b", on: try node("project:p1"), at: -1))
    #expect(drop("session:b", on: try node("project:p1"), at: 3))
    #expect(moves == ["project p3 before p1", "project p1 before p2", "project p1 before p3",
                      "session a before b", "session b before c", "session b before end"])
    #expect(try node("project:p1").children.map(\.entry.id) == ["session:c", "session:a", "session:b"])
    #expect(rows().sorted() == before.sorted())

    // Sorted by anything else, the order is not the person's to drag.
    value.list.sort = .priority
    value.list.projectsByActivity = true
    coordinator.update(value)
    #expect(try !coordinator.canDrag(node("session:b")) && !coordinator.canDrag(node("project:p1")))

    // Pinned always is, sessions and projects among each other, and nothing crosses between it and Tasks.
    var pins = SidebarOrder()
    pins.pinned = ["session:a", "project:p2", "session:b"]
    var list = SidebarListOptions(sort: .priority)
    list.projectsByActivity = true
    value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions, order: pins),
                         selection: .overview, list: list, onSelect: { _ in })
    var toggled: [String] = []
    value.onMovePinned = { moves.append("pinned \($0) before \($1 ?? "end")") }
    value.onTogglePin = { toggled.append($0) }
    coordinator.update(value)
    moves = []
    #expect(drop("session:b", on: try node("session:a"), at: -1))
    #expect(drop("session:a", on: try node("project:p2"), at: -1))
    #expect(!drop("session:a", on: try node("project:p1"), at: -1))
    #expect(try !coordinator.canDrag(node("project:p1")))
    #expect(moves == ["pinned session:b before session:a", "pinned session:a before end"])
    for (id, title) in [("project:p2", "Unpin"), ("project:p1", "Pin")] {
        let menu = try #require(coordinator.menu(for: try node(id)))
        let item = try #require(menu.items.first { $0.title == title })
        _ = item.target?.perform(item.action, with: item)
    }
    #expect(toggled == ["project:p2", "project:p1"])
}

/// A row that moved out from under a still pointer, or whose exit a menu or a drag swallowed,
/// kept its hover buttons beside the row the pointer went to. The list decides: one row, never a heading.
@MainActor @Test func onlyTheRowUnderThePointerIsHovered() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("b", created: "2026-02")]
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions),
                             selection: .overview, onSelect: { _ in })
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = SidebarOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    let window = NSWindow(contentRect: outline.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = outline
    coordinator.outline = outline
    coordinator.update(value)
    outline.layoutSubtreeIfNeeded()
    func index(_ id: String) throws -> Int {
        try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? CocoaSidebar.Node)?.entry.id == id })
    }
    func rowView(_ id: String) throws -> SidebarRowView {
        try #require(outline.rowView(atRow: try index(id), makeIfNecessary: true) as? SidebarRowView)
    }
    func lit() -> [String] {
        (0..<outline.numberOfRows).compactMap { row in
            guard let view = outline.rowView(atRow: row, makeIfNecessary: false) as? SidebarRowView, view.hovered else { return nil }
            return (outline.item(atRow: row) as? CocoaSidebar.Node)?.entry.id
        }
    }
    let a = try rowView("session:a"), b = try rowView("session:b"), heading = try rowView("label:projects")
    // Each row heard the pointer arrive and neither heard it leave: both hovered, the glitch.
    a.setPointed(true); b.setPointed(true)
    #expect(lit().sorted() == ["session:a", "session:b"])

    outline.syncHover(pointedRow: try index("session:b"))
    #expect(lit() == ["session:b"], "the row under the pointer, and no other")
    outline.syncHover(pointedRow: try index("label:projects"))
    #expect(lit().isEmpty && !heading.hovered, "a heading with nothing to hover is not hovered")
    outline.syncHover(pointedRow: -1)
    #expect(lit().isEmpty, "the pointer is off the list")

    // The pointer moving over a row hovers it, whichever row was.
    b.setPointed(true)
    let point = outline.convert(NSPoint(x: 40, y: outline.rect(ofRow: try index("session:a")).midY), to: nil)
    outline.mouseMoved(with: try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
    #expect(lit() == ["session:a"], "the row the pointer moved over, and no other")

    // The list follows the pointer through one area, made once; the rows have none of their own.
    outline.updateTrackingAreas(); outline.updateTrackingAreas()
    #expect(outline.trackingAreas.filter { $0.owner === outline && $0.options.contains(.mouseMoved) }.count == 1)
    #expect(a.trackingAreas.isEmpty && b.trackingAreas.isEmpty)
    window.close()
}

/// The gap style hides the pressed row before any pasteboard writer is asked for, so a row with
/// nothing to drag has to refuse the drag itself, or a wobbly click leaves its slot empty.
@MainActor @Test func aRowThatCannotMoveRefusesTheDragBeforeTheTableHidesIt() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    let sessions = [workspaceSession("a", created: "2026-01"),
                    workspaceSession("orphan", created: "2026-05", project: "deleted")]
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions),
                             selection: .overview, onSelect: { _ in })
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = SidebarOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    outline.canDrag = { coordinator.canDrag($0) }
    // In a window, as on screen: out of one the table refuses every drag by itself.
    let window = NSWindow(contentRect: outline.frame, styleMask: [.titled], backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = outline
    coordinator.outline = outline
    coordinator.update(value)
    outline.layoutSubtreeIfNeeded()
    func canDrag(_ id: String) throws -> Bool {
        let row = try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? CocoaSidebar.Node)?.entry.id == id })
        return outline.canDragRows(with: [row], at: NSPoint(x: 40, y: outline.rect(ofRow: row).midY))
    }

    for id in ["overview", "pull-requests", "automation", "label:projects", "session:orphan"] {
        #expect(try !canDrag(id), "\(id)")
    }
    for id in ["project:p1", "session:a"] { #expect(try canDrag(id), "\(id)") }
    window.close()
}

@MainActor @Test func aDraggedSidebarRowCarriesAPictureOfItself() throws {
    _ = NSApplication.shared
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("a", created: "2026-01")])
    let session = try #require(entries.flatMap(\.descendants).first { $0.id == "session:a" })
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    cell.configure(session)
    cell.layoutSubtreeIfNeeded()
    let component = try #require(cell.draggingImageComponents.first)
    #expect(cell.draggingImageComponents.count == 1)
    #expect(component.frame == cell.bounds)
    // The title is drawn: some pixel of the picture is not transparent.
    let image = try #require(component.contents as? NSImage)
    let bitmap = try #require(image.representations.first as? NSBitmapImageRep)
    let inked = (0..<bitmap.pixelsWide).contains { x in (0..<bitmap.pixelsHigh).contains { y in (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.1 } }
    #expect(inked)
}

/// A session's row of two lines: its name, with how long ago it was last at
/// work; then what it is at, with its status dot. The key that selects
/// the session takes the dot's place while ⌘ is held, and the time's while voice control listens.
@MainActor @Test func aSessionsRowSaysWhatItIsAt() throws {
    _ = NSApplication.shared
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("a", created: "2026-01")],
                                    status: ["a": SidebarSessionStatus(live: true, cli: "claude")])
    let project = try #require(entries.flatMap(\.descendants).first { $0.id.hasPrefix("project:") })
    var idle = try #require(entries.flatMap(\.descendants).first { $0.id == "session:a" })
    idle.twoLines = true
    #expect(idle.previewKey == "session:a" && project.previewKey == nil)
    var working = idle
    working.role = .session(SidebarSessionStatus(live: true, busy: true, cli: "claude"))
    let folder = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    folder.configure(project)
    folder.needsLayout = true; folder.layoutSubtreeIfNeeded()
    let folderTitle = try #require(folder.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == project.title }).frame
    // A folder's icon is grey, and its title's colour once its row is selected.
    #expect(folder.icon.contentTintColor == SidebarPalette.icon)
    folder.selected = true
    #expect(folder.icon.contentTintColor == NSColor.labelColor, "a selected row's icon is its title's colour")
    folder.selected = false
    let row = SidebarRowView(frame: folder.frame)
    row.isSelected = true
    let reused = SidebarCellView(frame: folder.frame)
    reused.configure(project)
    row.addSubview(reused)
    #expect(reused.icon.contentTintColor == NSColor.labelColor, "a cell put into a selected row takes its colour")

    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.twoLineHeight))
    func label(_ text: String) -> NSTextField? {
        cell.needsLayout = true; cell.layoutSubtreeIfNeeded()
        return cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == text && !$0.isHidden }
    }
    let dot = try #require(cell.subviews.compactMap { $0 as? SidebarStatusDot }.first)
    let said = SidebarPreview(text: "All 48 tests pass", at: Date(timeIntervalSinceNow: -320))
    cell.configure(idle, preview: said)
    #expect(cell.accessibilityLabel() == "\(idle.title), Idle", "the row is known by its name and status")
    #expect(cell.accessibilityValue() as? String == "All 48 tests pass")
    let texts = AppControl.children(cell).compactMap { ($0 as? NSAccessibilityElementProtocol as? NSObject)?.value(forKey: "accessibilityValue") as? String }
    #expect(texts == [idle.title], "voice control, which knows a row by its texts, is not told what its agent said")
    #expect(cell.icon.isHidden && dot.isHidden, "a session has no icon, and an idle one no sign")
    let title = try #require(label(idle.title)), name = title.frame
    // "5m", or as this Mac's region has it.
    let ago = said.age()
    let line = try #require(label("All 48 tests pass")), age = try #require(label(ago)).frame
    #expect(name.minX < folderTitle.minX && line.frame.minX == name.minX, "both lines start in one place, where an icon would be in no folder")
    #expect(name.minY >= 0 && line.frame.minY >= name.maxY && line.frame.maxY <= cell.bounds.height)
    #expect(name.maxX < age.minX && age.maxX <= cell.bounds.width, "the name ends before the time")
    #expect(line.textColor == title.textColor && line.alphaValue == SidebarMetrics.lineOpacity, "its name's colour, faded")
    let quiet = line.frame
    var stopped = idle
    stopped.role = .session(.init(cli: "claude"))
    cell.configure(stopped, preview: said)
    #expect(label(stopped.title)?.textColor == .labelColor && cell.alphaValue == 1, "a stopped session's name is not greyed, as if disabled")

    cell.configure(working, preview: .init(text: "Run the tests", at: Date()))
    let doing = try #require(label("Run the tests")), font = try #require(doing.font)
    #expect(!dot.isHidden && dot.state == .working(cli: "claude") && label("now") != nil)
    #expect(doing.frame == quiet && doing.frame.maxX < dot.frame.minX && dot.frame.maxX <= cell.bounds.width, "the words do not move as the dot comes")
    let middle = doing.frame.minY + font.ascender - (font.capHeight + font.xHeight) / 4
    #expect(abs(dot.frame.midY - middle) <= 0.5, "the dot is on the letters' middle, not the label frame's")
    let buttons = cell.subviews.compactMap { $0 as? SidebarAccessoryButton }
    cell.hovered = true
    #expect(!dot.isHidden && buttons.allSatisfy(\.isHidden), "the pointer brings no button")
    cell.hovered = false
    var waiting = idle
    waiting.role = .session(.init(live: true, busy: true, needsInput: true, cli: "claude"))
    cell.configure(waiting, preview: .asking("Wants to run ls", since: Date()))
    #expect(label("Wants to run ls")?.textColor == SidebarPalette.waiting, "one that waits on the person is in its dot's yellow")
    #expect(label("Wants to run ls")?.alphaValue == SidebarMetrics.askingOpacity)

    cell.configure(working, shortcut: "⌘1", preview: said)
    let held = try #require(label("⌘1")).frame
    #expect(dot.isHidden && label(ago)?.frame == age, "with ⌘ held the key takes the dot's place, and the time stays")
    #expect(held.minY > name.maxY - 1 && held.maxX == age.maxX && line.frame.maxX <= held.minX, "on the second line, whose words end before it")
    var single = working
    single.twoLines = false
    cell.configure(single, shortcut: "⌘1", preview: said)
    #expect(label("⌘1")?.frame.maxX == age.maxX && dot.isHidden && label(ago) == nil, "in a row of one line there is only the one place")
    cell.configure(single, preview: said)
    #expect(!dot.isHidden && label(ago) == nil, "its dot has it while there is one")
    single.role = idle.role
    cell.configure(single, preview: said)
    #expect(dot.isHidden && label(ago)?.frame.maxX == age.maxX && label("All 48 tests pass") == nil, "and the time when there is none")
    #expect(try #require(label(single.title)).frame.maxX < age.minX)
    cell.configure(single, shortcut: "⌘1", keepsDot: true, preview: said)
    #expect(label("⌘1") != nil && label(ago) == nil)

    cell.configure(working, shortcut: "⌘1", keepsDot: true, preview: said)
    let key = try #require(label("⌘1")).frame
    #expect(label(ago) == nil && !dot.isHidden, "the key takes the time's place, and the dot keeps its own")
    #expect(key.maxX == age.maxX && label(working.title)?.frame.origin == name.origin && name.width > 0)
    cell.configure(working, preview: said)
    #expect(label("⌘1") == nil && label(ago)?.frame == age)
    // A cell reused for a row of one line keeps none of it.
    cell.configure(project)
    #expect(label("All 48 tests pass") == nil && label(ago) == nil && cell.accessibilityValue() == nil)
}

/// A folder's name is a size over its sessions', in its icon's grey, which a second line has too. A row of two lines is the row of one with its
/// second line added under it: the same name, as far from the row's top. Both tell the time.
@MainActor @Test func aSecondLineIsAddedUnderTheSameRow() throws {
    _ = NSApplication.shared
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("a", created: "2026-01")])
    let project = try #require(entries.first { $0.id == "project:p1" })
    var session = try #require(project.children.first)
    let cell = SidebarCellView(frame: .zero)
    func label(_ text: String) -> NSTextField? { cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == text && !$0.isHidden } }
    func name(_ entry: SidebarEntry, height: CGFloat) throws -> (font: NSFont?, color: NSColor?, y: CGFloat) {
        cell.frame = NSRect(x: 0, y: 0, width: 240, height: height)
        cell.configure(entry, preview: .init(text: "Done", at: Date(timeIntervalSinceNow: -320)))
        cell.layoutSubtreeIfNeeded()
        let label = try #require(label(entry.title))
        return (label.font, label.textColor, label.frame.minY)
    }
    let ago = SidebarPreview(text: "Done", at: Date(timeIntervalSinceNow: -320)).age()
    let folder = try name(project, height: SidebarMetrics.listHeight)
    #expect(folder.color == SidebarPalette.icon && cell.icon.contentTintColor == folder.color)
    let one = try name(session, height: SidebarMetrics.listHeight)
    #expect(label(ago) != nil && label("Done") == nil)
    #expect(folder.y == one.y, "a folder's name is as far from its first session as two sessions are")
    session.twoLines = true
    let two = try name(session, height: SidebarMetrics.twoLineHeight)
    #expect(label(ago) != nil && label("Done") != nil)
    #expect(label("Done")?.textColor == .labelColor)
    #expect(one == two && folder.font == .systemFont(ofSize: SidebarMetrics.folderSize) && one.font == .systemFont(ofSize: SidebarMetrics.threadSize))
}

/// What a row's second line says of an agent, and how long ago.
@MainActor @Test func aSessionsSecondLineIsWhatItsAgentIsAt() {
    let now = Date(timeIntervalSince1970: 1_000_000)
    func age(_ seconds: TimeInterval) -> String { SidebarPreview(text: "", at: now.addingTimeInterval(-seconds)).age(now: now, locale: Locale(identifier: "en_US")) }
    let ages: [TimeInterval] = [5, 60, 119, 7_199, 259_200, 1_296_000]
    #expect(ages.map(age) == ["now", "1m", "1m", "1h", "3d", "2w"])
    #expect(SidebarPreview.unheard.age().isEmpty)

    let said = SidebarPreview(text: "Looking", at: now.addingTimeInterval(5))
    let old = SidebarPreview(text: "Done", at: now.addingTimeInterval(-500))
    #expect(SidebarPreview.working(said: said, since: now) == said, "at work, the last message of its turn")
    #expect(SidebarPreview.working(said: old, since: now) == .init(text: "Thinking", at: now), "the last turn's is over")

    func asks(_ kind: String, _ detail: String, prompt: AgentPrompt? = nil) -> String {
        AgentPermissionPrompt.Details(tool: "Bash", kind: kind, detail: detail, reason: "", prompt: prompt).summary
    }
    #expect(asks("run", "rm -rf old\nls") == "Wants to run rm -rf old")
    #expect(asks("edit", "/w/a.swift") == "Wants to edit a.swift")
    #expect(asks("other", "") == "Wants to use Bash")
    #expect(asks("other", "", prompt: .init(kind: "plan", choices: [])) == "Plan ready to review")
    let question = AgentPrompt.Question(id: "q", header: "", question: "Which one?", options: [], multiSelect: false)
    #expect(asks("other", "", prompt: .init(kind: "question", choices: [], questions: [question])) == "Which one?")
}

/// Under the pointer a folder offers a gear to its Settings before New Task, and a name gives way to the gear.
@MainActor @Test func aFolderOffersItsSettings() throws {
    _ = NSApplication.shared
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("a", created: "2026-01")])
    let project = try #require(entries.flatMap(\.descendants).first { $0.id.hasPrefix("project:") })
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    var opened: String?
    cell.onProjectSettings = { opened = $0 }
    // The folder icons are in the app's asset catalog, which the tests do not carry, so only the gear is checked.
    cell.configure(project)
    cell.setExpanded(true)
    func layOut() { cell.needsLayout = true; cell.layoutSubtreeIfNeeded() }
    let buttons = cell.subviews.compactMap { $0 as? SidebarAccessoryButton }
    let gear = try #require(buttons.first { $0.toolTip == "Project Settings" })
    let newTask = try #require(buttons.first { $0.toolTip == "New Task" })
    let chevron = try #require(cell.subviews.compactMap { $0 as? SidebarChevron }.first)
    layOut()
    #expect(gear.isHidden && newTask.isHidden && chevron.isHidden, "at rest the folder shows only its icon and name")
    cell.hovered = true
    layOut()
    let name = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == project.title })
    let natural = try #require(name.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 1_000, height: 100))).width
    #expect(name.frame.width >= natural, "a short name is not cut short")
    #expect(!gear.isHidden && !newTask.isHidden && gear.frame.maxX < newTask.frame.minX, "the gear stands before New Task")
    #expect(!chevron.isHidden && chevron.angle == 90 && chevron.frame.minX >= name.frame.maxX && chevron.frame.maxX < gear.frame.minX,
            "its chevron is just after its name, turned down while it is open")
    cell.setExpanded(nil)
    #expect(chevron.isHidden, "none with nothing to open")
    cell.setExpanded(true)
    // A long name gives way to the gear.
    let longProject = Project(id: "p1", name: String(repeating: "Long project name ", count: 6), repo: "o/r", color: nil, workspace: "/tmp")
    let long = try #require(SidebarEntry.make(projects: [longProject], sessions: [workspaceSession("a", created: "2026-01")])
        .flatMap(\.descendants).first { $0.id.hasPrefix("project:") })
    cell.configure(long)
    cell.setExpanded(true)
    layOut()
    let longTitle = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == long.title }).frame
    #expect(longTitle.maxX <= gear.frame.minX, "a long name ends before the gear")
    gear.performClick(nil)
    #expect(opened == sidebarProject.id)
    cell.hovered = false
}

/// An icon chosen for a project is drawn the same open or closed; only the folder opens.
@MainActor @Test func aChosenIconStaysAsItIsWhenItsFolderOpens() throws {
    _ = NSApplication.shared
    let iconed = Project(id: "p1", name: "Project", repo: "o/r", color: nil, workspace: "/tmp", icon: "hammer")
    let project = try #require(SidebarEntry.make(projects: [iconed], sessions: [workspaceSession("a", created: "2026-01")])
        .flatMap(\.descendants).first { $0.id.hasPrefix("project:") })
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    cell.configure(project)
    let icon = try #require(cell.subviews.compactMap { $0 as? NSImageView }.first { $0.image != nil })
    let expected = try #require(SidebarIcons.folderSymbol("hammer")?.tiffRepresentation)
    for expanded in [false, true] {
        cell.setExpanded(expanded)
        #expect(icon.image?.tiffRepresentation == expected, "the chosen icon is drawn while \(expanded ? "open" : "closed")")
    }
}

/// A closed folder shows no count of its sessions, which only VoiceOver is told.
@MainActor @Test func aClosedFolderShowsNoCount() throws {
    _ = NSApplication.shared
    let project = try #require(SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("a", created: "2026-01"), workspaceSession("b", created: "2026-02")])
        .flatMap(\.descendants).first { $0.id.hasPrefix("project:") })
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    cell.configure(project)
    func shown() -> [String] { cell.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden }.map(\.stringValue) }
    cell.setExpanded(false)
    cell.layoutSubtreeIfNeeded()
    #expect(shown() == [project.title])
    #expect(cell.accessibilityLabel() == "\(project.title), 2 sessions")
    cell.setExpanded(true)
    #expect(shown() == [project.title])
    #expect(cell.accessibilityLabel() == project.title)
}

/// The Pull Requests row says how many the page lists, and nothing when there are none.
@MainActor @Test func thePullRequestsRowCountsThem() throws {
    _ = NSApplication.shared
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    func shown(_ number: Int) throws -> NSTextField? {
        let row = try #require(SidebarEntry.make(projects: [], sessions: [], pullRequests: number).first { $0.id == "pull-requests" })
        cell.configure(row)
        cell.setExpanded(nil)
        cell.layoutSubtreeIfNeeded()
        return cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "\(number)" && !$0.isHidden }
    }
    let count = try #require(try shown(12))
    #expect(cell.icon.image === SidebarIcons.rowSymbol("pullRequests"))
    #expect(count.frame.maxX == cell.bounds.width, "at the row's trailing edge")
    #expect(cell.accessibilityLabel()?.hasSuffix(", 12") == true)
    let name = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "Pull Requests" })
    #expect(name.font == SidebarMetrics.navigationFont && cell.icon.contentTintColor == name.textColor, "its icon is its name's colour")
    #expect(try shown(0) == nil)
    #expect(cell.accessibilityLabel()?.contains("0") == false)
}

/// A session running an agent offers Fork Session, which names the session and asks nothing.
@MainActor @Test func onlyAnAgentsSessionOffersForkSession() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    let projects = [Project(id: "p1", name: "First", repo: "o/f", color: nil, workspace: "/tmp")]
    var child = workspaceSession("agent (2)", created: "2026-03"); child.forkedFrom = "agent"
    var agent = workspaceSession("agent", created: "2026-01"); agent.cli = "claude"
    let sessions = [agent, workspaceSession("shell", created: "2026-02"), child]
    // A fork is marked after its name; the rest are not.
    let marked = SidebarEntry.make(projects: projects, sessions: sessions).flatMap(\.descendants).filter(\.forked).map(\.id)
    #expect(marked == ["session:agent (2)"])
    var forked: [String] = []
    var value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions),
                             selection: .overview, onSelect: { _ in })
    value.agentCLIs = ["agent": "claude"]
    value.onForkSession = { forked.append($0) }
    var continued: [String] = []
    value.onContinueSession = { continued.append("\($0) in \($1)") }
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    func node(_ id: String) throws -> CocoaSidebar.Node {
        try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == id })
    }
    let titles = coordinator.menu(for: try node("session:agent"))?.items.map(\.title) ?? []
    #expect(Array(titles.suffix(5)) == ["Rename…", "Remove…", "", "Fork", "Continue in Codex"], "\(titles)")
    let fork = try #require(coordinator.menu(for: try node("session:agent"))?.items.first { $0.title == "Fork" })
    #expect(coordinator.menu(for: try node("session:shell"))?.items.contains { $0.title == "Fork" } == false)
    _ = (fork.target as? NSObject)?.perform(try #require(fork.action), with: fork)
    #expect(forked == ["agent"])
    // The agent it does not run, by its CLI; a shell has none to leave.
    let goOn = try #require(coordinator.menu(for: try node("session:agent"))?.items.first { $0.title == "Continue in Codex" })
    #expect(coordinator.menu(for: try node("session:shell"))?.items.contains { $0.title.hasPrefix("Continue in") } == false)
    _ = (goOn.target as? NSObject)?.perform(try #require(goOn.action), with: goOn)
    #expect(continued == ["agent in codex"])
    // Codex started by hand in its terminal: the session is still Claude's, and leaves it for Codex.
    value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions, status: ["agent": .init(live: true, cli: "codex")]),
                         selection: .overview, onSelect: { _ in })
    value.agentCLIs = ["agent": "claude"]
    coordinator.update(value)
    let offered = coordinator.menu(for: try node("session:agent"))?.items.map(\.title).filter { $0.hasPrefix("Continue in") }
    #expect(offered == ["Continue in Codex"])

    // A paired session uses the same menu, addressed by peer and task.
    agent.cli = "codex"
    let section = SidebarRemoteSection(peer: .init(id: "ab", name: "Mini", reach: .online),
                                       sessions: [agent, sessions[1]], states: ["agent": .init(cli: "claude")])
    value = CocoaSidebar(entries: SidebarEntry.make(projects: [], sessions: [], remote: [section]),
                         selection: .overview, onSelect: { _ in })
    value.onContinueSession = { continued.append("\($0) in \($1)") }
    coordinator.update(value)
    let paired = coordinator.menu(for: try node("remote-session:ab:agent"))?.items ?? []
    let handoff = try #require(paired.first { $0.title == "Continue in Claude" })
    #expect(!paired.contains { $0.title == "Continue in Codex" })
    _ = (handoff.target as? NSObject)?.perform(try #require(handoff.action), with: handoff)
    #expect(continued.last == "remote-session:ab:agent in claude")
    #expect(coordinator.menu(for: try node("remote-session:ab:shell"))?.items.contains { $0.title.hasPrefix("Continue in") } == false)
}

/// A stopped session offers Reattach Session, first among its session items; a live or busy one does not.
@MainActor @Test func onlyAStoppedSessionOffersReattachSession() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    let projects = [Project(id: "p1", name: "First", repo: "o/f", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("stopped", created: "2026-01"), workspaceSession("live", created: "2026-02"),
                    workspaceSession("busy", created: "2026-03")]
    let entries = SidebarEntry.make(projects: projects, sessions: sessions,
                                    status: ["live": SidebarSessionStatus(live: true), "busy": SidebarSessionStatus(busy: true)])
    var reattached: [String] = []
    var value = CocoaSidebar(entries: entries, selection: .overview, onSelect: { _ in })
    value.onReattachSession = { reattached.append($0) }
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    func node(_ id: String) throws -> CocoaSidebar.Node {
        try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == id })
    }
    let titles = coordinator.menu(for: try node("session:stopped"))?.items.map(\.title) ?? []
    #expect(Array(titles.suffix(4)) == ["Reattach", "Pin", "Rename…", "Remove…"], "\(titles)")
    #expect(coordinator.menu(for: try node("session:live"))?.items.contains { $0.title == "Reattach" } == false)
    #expect(coordinator.menu(for: try node("session:busy"))?.items.contains { $0.title == "Reattach" } == false)
    let reattach = try #require(coordinator.menu(for: try node("session:stopped"))?.items.first { $0.title == "Reattach" })
    _ = (reattach.target as? NSObject)?.perform(try #require(reattach.action), with: reattach)
    #expect(reattached == ["stopped"])
}

/// A click that leaves a session selected hands it the keyboard; a click on a project does not.
@MainActor @Test func clickingASessionRowFocusesItsSession() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    let projects = [Project(id: "p1", name: "First", repo: "o/f", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("agent", created: "2026-01")]
    var focused: [String] = []
    var value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions),
                             selection: .overview, onSelect: { _ in })
    value.onFocusSession = { focused.append($0) }
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    func node(_ id: String) throws -> CocoaSidebar.Node {
        try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == id })
    }
    coordinator.clicked(try node("project:p1"))
    coordinator.clicked(try node("session:agent"))
    #expect(focused == ["agent"])
}

/// Only a plain single click that left its row selected hands the session the keyboard.
@MainActor @Test func onlyAPlainClickOnTheSelectedRowChoosesIt() {
    func chooses(row: Int = 3, selected: Int = 3, clicks: Int = 1, flags: NSEvent.ModifierFlags = [], travel: CGFloat = 0) -> Bool {
        SidebarOutlineView.chooses(row: row, selectedRow: selected, clickCount: clicks, flags: flags, travel: travel)
    }
    #expect(chooses())
    #expect(chooses(travel: 3.9))
    #expect(!chooses(travel: 4), "a drag is a reorder")
    #expect(!chooses(flags: .control), "a control-click opens the menu")
    #expect(!chooses(clicks: 2), "a double-click's second press")
    #expect(!chooses(selected: 5), "a Command-click that deselected, or a refused selection")
    #expect(!chooses(row: -1, selected: -1), "a click below the rows")
}

/// A session's sign: waiting on a person outranks working, and working outranks a finished turn. Only the
/// working one moves, its arc going round: once it is in a window and shown, again after it leaves and
/// comes back, and never while Reduce Motion is on.
@MainActor @Test func aSessionDotShowsTheAgentsState() throws {
    let dot = SidebarStatusDot()
    dot.reducesMotion = { false }
    let shapes = try #require(dot.layer?.sublayers?.compactMap { $0 as? CAShapeLayer })
    let circle = try #require(shapes.first), arc = try #require(shapes.last)
    dot.set(SidebarSessionStatus(live: true, cli: "claude"))
    #expect(dot.state == .idle && dot.color == SidebarPalette.idle, "an idle session is pale grey, though its row hides it")
    dot.set(SidebarSessionStatus(cli: "claude"))
    #expect(dot.state == .stopped && dot.statusLabel == "Stopped", "drawn as an idle one, and read out as stopped")
    dot.set(SidebarSessionStatus(live: true, busy: true, cli: "unknown-cli"))
    #expect(dot.color != SidebarPalette.idle, "an agent with no colour of its own still differs from idle")
    dot.set(SidebarSessionStatus(live: true, done: true, cli: "claude"))
    #expect(dot.state == .done && arc.isHidden && circle.fillColor != nil, "a finished turn is a solid dot")
    dot.set(SidebarSessionStatus(live: true, busy: true, done: true, cli: "codex"))
    #expect(dot.state == .working(cli: "codex") && !arc.isHidden && circle.fillColor == nil, "one at work is a ring")
    #expect(!dot.isSpinning, "out of a window")
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [], backing: .buffered, defer: true)
    window.contentView?.addSubview(dot)
    #expect(dot.isSpinning, "working, in a window")
    dot.removeFromSuperview()
    window.contentView?.addSubview(dot)
    #expect(dot.isSpinning, "back in a window")
    dot.isHidden = true
    #expect(!dot.isSpinning)
    dot.isHidden = false
    #expect(dot.isSpinning, "shown again")
    var reduced = true
    dot.reducesMotion = { reduced }
    #expect(!dot.isSpinning && !arc.isHidden, "Reduce Motion on: the ring stays, and holds still")
    reduced = false
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    #expect(dot.isSpinning, "Reduce Motion turned off while working")
    dot.set(SidebarSessionStatus(live: true, busy: true, needsInput: true, cli: "claude"))
    #expect(dot.state == .needsInput && dot.statusLabel == "Needs input" && !dot.isSpinning && arc.isHidden, "waiting on a person it is a still dot")
}

/// A chat shows its sign while its agent works, and none at rest.
@MainActor @Test func aChatsDotComesAndGoesWithItsAgentsWork() throws {
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    let window = NSWindow(contentRect: cell.frame, styleMask: [], backing: .buffered, defer: true)
    window.contentView?.addSubview(cell)
    let dot = try #require(cell.subviews.compactMap { $0 as? SidebarStatusDot }.first)
    dot.reducesMotion = { false }
    let chat = { SidebarEntry(id: "chat", title: "Chat", symbol: "chat", role: .chat($0)) }
    cell.configure(chat(SidebarChatStatus(cli: "claude")))
    #expect(dot.isHidden)
    cell.configure(chat(SidebarChatStatus(working: true, cli: "claude")))
    #expect(!dot.isHidden && dot.isSpinning)
    cell.configure(chat(SidebarChatStatus(cli: "claude")))
    #expect(dot.isHidden && !dot.isSpinning)
}

/// Every row's icon covers about the same area, however its glyph is shaped, but none is wider than
/// the cap: the Pull Requests list, flat, does not stretch past the others to make up its area.
@MainActor @Test func rowSymbolsCoverTheSameArea() throws {
    func glyph(_ name: String) throws -> CGSize {
        let image = try #require(SidebarIcons.rowSymbol(name))
        return try #require(SidebarIcons.glyphSize(image))
    }
    let target = SidebarMetrics.glyphSide * SidebarMetrics.glyphSide
    for name in ["dashboard", "pullRequests", "automation", "hammer", "newSession"] {
        let covered = try glyph(name)
        #expect(abs(covered.width * covered.height - target) / target < 0.12, "\(name) covers \(covered), not about \(target)pt²")
    }
    for name in ["dashboard", "pullRequests", "automation", "hammer", "newSession"] {
        let width = try glyph(name).width
        #expect(width <= SidebarMetrics.glyphMaxWidth, "\(name) is \(width)pt wide")
    }
}

/// A project's page shows its folder selected in the sidebar, and a click on the folder still only opens or closes it.
@MainActor @Test func aProjectPageShowsItsFolderSelected() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    var chosen: [SidebarDestination] = []
    func sidebar(_ selection: SidebarDestination) -> CocoaSidebar {
        .init(entries: SidebarEntry.make(projects: [sidebarProject], sessions: []), selection: selection,
              onSelect: { chosen.append($0) })
    }
    let coordinator = CocoaSidebar.Coordinator(parent: sidebar(.project("p1")), preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(sidebar(.project("p1")))
    let rows = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }
    let folder = try #require(rows.first { $0.entry.destination == .project("p1") })
    #expect(outline.item(atRow: outline.selectedRow) as? CocoaSidebar.Node === folder, "its folder shows selected")
    chosen = []
    coordinator.reselected(folder)
    #expect(chosen.isEmpty, "a click on the folder does not leave its page")
    coordinator.update(sidebar(.overview))
    let projects = try #require(rows.first { $0.entry.destination == .overview })
    #expect(outline.item(atRow: outline.selectedRow) as? CocoaSidebar.Node === projects)
}

/// The icon picker's categories come from the system's tables in their own order, All first with
/// no list of its own, each category's symbols in the system's symbol order; with no tables there
/// are none.
@Test func symbolCategoriesReadTheSystemTables() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-glyphs-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    func write(_ value: Any, _ name: String) throws {
        try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
            .write(to: folder.appendingPathComponent(name))
    }
    #expect(SymbolCategories(resources: folder).categories.isEmpty)
    try write([["key": "all", "icon": "square.grid.2x2"], ["key": "objectsandtools", "icon": "folder"],
               ["key": "empty", "icon": "xmark"], ["key": "arrows", "icon": "arrow.forward"]], "categories.plist")
    try write(["hammer": ["objectsandtools"], "folder": ["objectsandtools"], "arrow.up": ["arrows"]], "symbol_categories.plist")
    try write(["folder", "hammer", "arrow.up"], "symbol_order.plist")
    let read = SymbolCategories(resources: folder).categories
    #expect(read.map(\.id) == ["all", "objectsandtools", "arrows"])
    #expect(read[0].symbols == nil)
    #expect(read[1].symbols == ["folder", "hammer"])
    #expect(read[1].title == "Objects & Tools")
}

/// A folder closed stays closed at the next launch, and one opened again is forgotten.
@MainActor @Test func aClosedFolderStaysClosedAcrossLaunches() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    preferences.set(["project:p1"], forKey: "sidebar.collapsed")
    let sessions = [workspaceSession("a", created: "2026-01")]
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions),
                             selection: .overview, onSelect: { _ in })
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    let folder = try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == "project:p1" })
    #expect(!outline.isItemExpanded(folder))
    outline.expandItem(folder)
    #expect(preferences.stringArray(forKey: "sidebar.collapsed") == [])
}

private typealias WindowCapture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

/// A hovered row shows its buttons and no plate, and the selected row its plate, in both appearances.
/// Drawn in a real source list on screen and read back composited: an offscreen render shows only the
/// plate's vibrancy mask.
@MainActor @Test func aHoveredRowShowsItsButtonsAndNoPlate() async throws {
    _ = NSApplication.shared
    let capture = unsafeBitCast(try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: WindowCapture.self)
    for dark in [false, true] {
        let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: []), selection: .overview,
                                 onSelect: { _ in })
        let coordinator = CocoaSidebar.Coordinator(parent: value)
        let outline = SidebarOutlineView()
        SidebarList.configure(outline)
        outline.floatsGroupRows = false; outline.indentationPerLevel = 0
        outline.dataSource = coordinator; outline.delegate = coordinator
        let scroll = SidebarList.scrollView(outline)
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 260, height: 300))
        effect.material = .sidebar; effect.blendingMode = .withinWindow; effect.state = .active
        scroll.frame = effect.bounds; effect.addSubview(scroll)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 260, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = effect
        window.showInSight()
        defer { window.close() }
        coordinator.outline = outline
        coordinator.update(value)
        effect.layoutSubtreeIfNeeded()
        func index(_ id: String) throws -> Int {
            try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? CocoaSidebar.Node)?.entry.id == id })
        }
        let row = try #require(outline.rowView(atRow: try index("automation"), makeIfNecessary: true) as? SidebarRowView)
        // As the list hovers the row under the pointer (`syncHover`); the real pointer is elsewhere.
        row.setPointed(true)
        window.displayIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        func picture() throws -> NSBitmapImageRep { NSBitmapImageRep(cgImage: try #require(capture(.null, 1 << 3, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue())) }
        var bitmap = try picture()
        let scale = CGFloat(bitmap.pixelsWide) / 260
        // Inside the plate, past the title: the plate's own colour.
        func luminance(_ id: String) throws -> CGFloat {
            let rect = outline.convert(outline.rect(ofRow: try index(id)), to: nil)
            let color = try #require(bitmap.colorAt(x: Int(240 * scale), y: bitmap.pixelsHigh - Int(rect.midY * scale))?.usingColorSpace(.sRGB))
            return color.greenComponent
        }
        // Drawn once the selection shows, which on a busy machine is later.
        for _ in 0..<50 where abs(try luminance("overview") - luminance("project:p1")) <= 0.015 {
            try await Task.sleep(for: .milliseconds(100))
            bitmap = try picture()
        }
        let rest = try luminance("project:p1"), selected = try luminance("overview"), hovered = try luminance("automation")
        // The plate stops short of its row's edge: the row's last line of pixels is the sidebar's.
        let shown = try #require(outline.rowView(atRow: try index("overview"), makeIfNecessary: false))
        let edge = shown.convert(shown.bounds, to: nil).minY
        let between = try #require(bitmap.colorAt(x: Int(240 * scale), y: bitmap.pixelsHigh - Int((edge * scale).rounded()) - 1)?.usingColorSpace(.sRGB))
        #expect(abs(between.greenComponent - rest) < 0.004, "dark=\(dark): a gap under the plate: \(between.greenComponent) against \(rest)")
        #expect(abs(selected - rest) > 0.015, "dark=\(dark): the selection shows: \(selected) against \(rest)")
        #expect(abs(hovered - rest) < 0.004, "dark=\(dark): no plate under the pointer: \(hovered) against \(rest)")

        let project = try #require(outline.rowView(atRow: try index("project:p1"), makeIfNecessary: true) as? SidebarRowView)
        let cell = try #require(project.view(atColumn: 0) as? SidebarCellView)
        func buttons() -> Int { cell.subviews.count { $0 is SidebarAccessoryButton && !$0.isHidden } }
        #expect(buttons() == 0)
        project.setPointed(true)
        #expect(buttons() == 2, "Settings and New Task")
    }
}

/// The source list's own selection view stays hidden through every selection change and reload, so
/// no row ever shows two plates.
@MainActor @Test func theListsOwnSelectionStaysHiddenAcrossSelectionsAndReloads() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    func sidebar(_ sessions: [WorkspaceSession], _ selection: SidebarDestination) -> CocoaSidebar {
        .init(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions), selection: selection,
              onSelect: { _ in })
    }
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("b", created: "2026-02")]
    let coordinator = CocoaSidebar.Coordinator(parent: sidebar(sessions, .overview), preferences: preferences)
    let outline = SidebarOutlineView()
    SidebarList.configure(outline)
    outline.floatsGroupRows = false; outline.indentationPerLevel = 0
    outline.dataSource = coordinator; outline.delegate = coordinator
    let scroll = SidebarList.scrollView(outline)
    scroll.frame = NSRect(x: 0, y: 0, width: 260, height: 400)
    let window = NSWindow(contentRect: scroll.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = scroll
    window.showAside()
    defer { window.close() }
    coordinator.outline = outline
    var shown = 0
    func check(_ step: String) {
        window.displayIfNeeded()
        outline.enumerateAvailableRowViews { row, _ in
            for view in row.subviews where view is NSVisualEffectView {
                shown += 1
                #expect(view.isHidden, "\(step): row \(row) shows the list's selection")
            }
        }
    }
    for (step, destination) in [("first", SidebarDestination.overview), ("another", .session("a")), ("back", .overview),
                                ("sibling", .session("b")), ("automation", .automation)] {
        coordinator.update(sidebar(sessions, destination))
        check(step)
    }
    // A reload makes new rows and reuses old ones.
    coordinator.update(sidebar([sessions[1]], .session("b")))
    check("reload")
    coordinator.update(sidebar(sessions, .session("a")))
    check("reload back")
    // A deselect and a select made directly on the table, as a click does.
    outline.deselectAll(nil); check("deselect")
    outline.selectRowIndexes([1], byExtendingSelection: false); check("select")
    #expect(shown > 0, "the list added its selection view at all")
}

/// Dashboard and Automation stay put: their list is as tall as its two rows and never
/// scrolls, and the list under it takes the rest of the column and scrolls what does not fit.
@MainActor @Test func theTopRowsStayPutWhileTheRestScrolls() async throws {
    let sessions = (0..<40).map { workspaceSession("s\($0)", created: "2026-\($0)") }
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: sessions)
    let top = Array(entries.prefix { SidebarView.fixedIDs.contains($0.id) })
    #expect(top.map(\.id) == ["overview", "pull-requests", "automation"])
    var scrolled: [Bool] = []
    let upper = SidebarRows(CocoaSidebar(entries: top, selection: .overview, onSelect: { _ in }, fixed: true))
    let lower = SidebarRows(CocoaSidebar(entries: Array(entries.dropFirst(top.count)), selection: .overview,
                                         onSelect: { _ in }, onScrolled: { scrolled.append($0) }))
    let host = NSStackView(views: [upper.scroll, lower.scroll])
    host.orientation = .vertical
    host.spacing = 0
    upper.scroll.setContentHuggingPriority(.required, for: .vertical)
    for list in [upper.scroll, lower.scroll] { list.widthAnchor.constraint(equalTo: host.widthAnchor).isActive = true }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    func scrolls(_ view: NSView) -> [NSScrollView] { (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls) }
    let lists = scrolls(host).sorted { $0.convert($0.bounds, to: nil).maxY > $1.convert($1.bounds, to: nil).maxY }
    try #require(lists.count == 2)
    let (fixed, rest) = (lists[0], lists[1])
    let fixedOutline = try #require(fixed.documentView as? NSOutlineView)
    #expect(fixedOutline.numberOfRows == 3)
    let rowsHeight = fixedOutline.rect(ofRow: 2).maxY
    #expect(abs(fixed.frame.height - rowsHeight) <= 1, "the top list is its rows' height: \(fixed.frame.height) vs \(rowsHeight)")
    // Held at its top: asked to show its last row, or to scroll, it does not move.
    fixedOutline.scrollRowToVisible(2)
    fixed.contentView.scroll(to: NSPoint(x: 0, y: 10))
    #expect(fixed.contentView is SidebarFixedClipView)
    #expect(fixed.contentView.bounds.origin == .zero, "the fixed rows never move: \(fixed.contentView.bounds)")
    // Every row, the last one's plate included, is inside what the list shows.
    let shown = fixed.contentView.bounds
    #expect((0..<3).allSatisfy { shown.contains(fixedOutline.rect(ofRow: $0)) }, "rows \((0..<3).map { fixedOutline.rect(ofRow: $0) }) in \(shown)")
    #expect(!fixed.hasVerticalScroller && fixed.verticalScrollElasticity == .none)
    #expect(abs(fixed.frame.height + rest.frame.height - host.frame.height) <= 1, "the rest takes the column")
    let restOutline = try #require(rest.documentView as? NSOutlineView)
    #expect(restOutline.frame.height > rest.frame.height, "the rest is taller than its room, so it scrolls")
    #expect(restOutline.identifier?.rawValue == "workspace-sidebar" && fixedOutline.identifier?.rawValue == "workspace-sidebar-top")
    // The fade under the fixed rows follows the list leaving its top and coming back, told once each way.
    try await Task.sleep(for: .milliseconds(50))
    #expect(scrolled == [false], "a new list says it is at its top")
    rest.contentView.scroll(to: NSPoint(x: 0, y: 80))
    try await Task.sleep(for: .milliseconds(50))
    rest.contentView.scroll(to: NSPoint(x: 0, y: 120))
    try await Task.sleep(for: .milliseconds(50))
    rest.contentView.scroll(to: NSPoint(x: 0, y: 0))
    try await Task.sleep(for: .milliseconds(50))
    #expect(scrolled == [false, true, false])

    // The arrow keys go on from one list into the other: down past Automation, up past the list's first row.
    window.moveAside(); window.makeKeyAndOrderFront(nil)
    func arrow(_ code: UInt16, in outline: NSOutlineView) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                     context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!
        outline.keyDown(with: event)
    }
    fixedOutline.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
    arrow(125, in: fixedOutline)
    #expect(window.firstResponder === restOutline && restOutline.selectedRow >= 0, "down past Automation")
    let first = try #require((restOutline as? SidebarOutlineView)?.selectable(from: -1, step: 1))
    #expect(restOutline.selectedRow == first)
    arrow(126, in: restOutline)
    #expect(window.firstResponder === fixedOutline && fixedOutline.selectedRow == 2, "up past the list's first row")
}

@MainActor @Test func aClosedSectionShowsItsHeadingAloneAndStaysClosed() throws {
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("orphan", created: "2026-02", project: "deleted")]
    let chat = ChatThreadShell(id: "c1", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    let open = SidebarEntry.make(projects: projects, sessions: sessions, chats: [chat])
    #expect(open.map(\.id) == ["overview", "pull-requests", "automation", "label:projects", "project:p1", "project:p2", SidebarEntry.chatsID, "label:sessions", "session:orphan"])
    #expect(open.filter(\.isHeading).allSatisfy { $0.disclosure == true })
    // Each closed heading stays, closed, and its rows go; the other sections are untouched.
    var closed = SidebarOrder()
    closed.hiddenSections = ["label:projects"]
    let entries = SidebarEntry.make(projects: projects, sessions: sessions, order: closed, chats: [chat])
    #expect(entries.map(\.id) == ["overview", "pull-requests", "automation", "label:projects", "label:sessions", "session:orphan"], "the chats fold with Tasks")
    #expect(entries.first { $0.id == "label:projects" }?.disclosure == false)
    // Kept across launches.
    let preferences = TestDefaults.store("cascade-sidebar-test")
    UserDefaultsSidebarOrderStore(preferences: preferences).save(closed)
    #expect(UserDefaultsSidebarOrderStore(preferences: preferences).load().hiddenSections == closed.hiddenSections)
}

@MainActor @Test func closingASectionSlidesItsRowsOutAndKeepsTheRest() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let chat = ChatThreadShell(id: "c1", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    func entries(_ hidden: Set<String>) -> [SidebarEntry] {
        var order = SidebarOrder(); order.hiddenSections = hidden
        return SidebarEntry.make(projects: projects, sessions: [], order: order, chats: [chat])
    }
    var toggled: [String] = []
    func sidebar(_ rows: [SidebarEntry]) -> CocoaSidebar {
        var value = CocoaSidebar(entries: rows, selection: .overview, onSelect: { _ in })
        value.onToggleSection = { toggled.append($0) }
        return value
    }
    let value = sidebar(entries([]))
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    func ids() -> [String] { (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? CocoaSidebar.Node)?.entry.id } }
    let heading = try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == SidebarEntry.projectsID })
    // A click on the heading asks for its section to close.
    coordinator.reselected(heading)
    #expect(toggled == [SidebarEntry.projectsID])
    coordinator.update(sidebar(entries([SidebarEntry.projectsID])))
    #expect(ids() == entries([SidebarEntry.projectsID]).map(\.id))
    // The heading is the same row, told it is closed; open again, the projects come back after it.
    let same = try #require(outline.item(atRow: outline.row(forItem: heading)) as? CocoaSidebar.Node)
    #expect(same === heading && heading.entry.disclosure == false)
    coordinator.update(sidebar(entries([])))
    #expect(ids() == entries([]).flatMap(\.descendants).map(\.id) && heading.entry.disclosure == true)
}

/// Tasks lists the projects, then the chats in a folder of their own, which opens and closes as a project's does.
@MainActor @Test func theChatsAreAFolderInTasks() throws {
    // With nothing yet, Tasks stands alone with its "+"; the chats' folder waits for a chat.
    let entries = SidebarEntry.make(projects: [], sessions: [])
    #expect(entries.map(\.id) == ["overview", "pull-requests", "automation", SidebarEntry.projectsID])
    #expect(entries.last?.title == "Projects" && entries.filter(\.offersAdd).map(\.id) == [SidebarEntry.projectsID])
    let chat = ChatThreadShell(id: "c1", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    let folder = try #require(SidebarEntry.make(projects: [sidebarProject], sessions: [], chats: [chat]).last)
    #expect(folder.id == SidebarEntry.chatsID && folder.symbol == "chat" && folder.children.map(\.id) == ["chat:c1"])
    #expect(folder.folds && folder.hoverable && folder.projectID == nil)

    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    var started = 0
    cell.onNewChat = { started += 1 }
    cell.configure(folder)
    cell.setExpanded(true)
    let buttons = cell.subviews.compactMap { $0 as? SidebarAccessoryButton }
    #expect(buttons.allSatisfy { $0.isHidden })
    cell.hovered = true
    let shown = buttons.filter { !$0.isHidden }
    #expect(shown.map(\.toolTip) == ["New Chat"], "no Settings: it is no project")
    shown.first?.performClick(nil)
    #expect(started == 1)
}

/// A filter does not keep Tasks' menu button on show: it waits for the pointer, and is in the accent colour there.
@MainActor @Test func aFilteredHeadingShowsItsButtonsOnlyUnderThePointer() throws {
    var order = SidebarOrder()
    order.list.cli = "codex"
    let heading = try #require(SidebarEntry.make(projects: [sidebarProject], sessions: [], order: order).first { $0.id == SidebarEntry.projectsID })
    #expect(heading.filtering)
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    cell.configure(heading)
    let buttons = cell.subviews.compactMap { $0 as? SidebarAccessoryButton }
    #expect(buttons.count == 2 && buttons.allSatisfy { $0.isHidden })
    cell.pointed = true
    #expect(buttons.allSatisfy { !$0.isHidden } && buttons.contains { $0.restTint == .controlAccentColor })
    cell.pointed = false
    #expect(buttons.allSatisfy { $0.isHidden })
}

@MainActor @Test func aSelectionInAClosedSectionStillCountsAsListed() {
    let projects = [sidebarProject]
    let sessions = [workspaceSession("a", created: "2026-01")]
    // In a closed section, or filtered out, neither row is drawn, but both are still there to show.
    #expect(AppViewModel.inventoryLists(.project("p1"), projects: projects, sessions: sessions))
    #expect(AppViewModel.inventoryLists(.session("a"), projects: projects, sessions: sessions))
    #expect(!AppViewModel.inventoryLists(.session("gone"), projects: projects, sessions: sessions))
    #expect(!AppViewModel.inventoryLists(.project("gone"), projects: projects, sessions: sessions))
    #expect(AppViewModel.inventoryLists(.automation, projects: [], sessions: []))
}

/// Under the pointer a paired Mac's project has New Task, as this Mac's has, but no Settings; its chats' folder has neither.
@MainActor @Test func aPairedMacsProjectHasNewTaskUnderThePointer() throws {
    func cell(_ entry: SidebarEntry) -> SidebarCellView {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
        cell.configure(entry)
        cell.setExpanded(true)
        return cell
    }
    func buttons(_ cell: SidebarCellView) -> [SidebarAccessoryButton] {
        cell.layoutSubtreeIfNeeded()
        return cell.subviews.compactMap { $0 as? SidebarAccessoryButton }.filter { !$0.isHidden }
    }
    let here = cell(.init(id: "project:p", title: "Same", symbol: ProjectDraft.defaultIcon, destination: .project("p"), role: .project))
    let there = cell(.init(id: "remote-project:ab:p", title: "Same", symbol: ProjectDraft.defaultIcon, role: .project))
    let chats = cell(.init(id: "remote-chats:ab", title: "Chats", symbol: "chat", role: .project))
    #expect(buttons(there).isEmpty)
    for each in [here, there, chats] { each.hovered = true }
    let add = try #require(buttons(there).first)
    #expect(buttons(there).count == 1 && buttons(here).count == 2 && buttons(chats).isEmpty)
    #expect(buttons(here).contains { $0.frame == add.frame && $0.toolTip == add.toolTip })
    var asked = 0
    there.onNewRemoteTask = { asked += 1 }
    there.onNewTask = { _ in Issue.record("not this Mac's") }
    add.performClick(nil)
    let action = try #require(there.accessibilityCustomActions()?.first { $0.name == add.toolTip })
    #expect(action.handler?() == true && asked == 2)
}

/// A paired Mac's folders, sessions and chats are drawn as this Mac's are: the same sizes, places and colours.
@MainActor @Test func aPairedMacsRowsAreDrawnAsThisMacsAre() {
    let working = SidebarSessionStatus(live: true, busy: true, cli: "claude")
    func pictures(_ entry: SidebarEntry, nested: Bool) -> [String] {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
        cell.nested = nested
        cell.configure(entry)
        cell.setExpanded(entry.role == .project ? true : nil)
        cell.layoutSubtreeIfNeeded()
        return cell.subviews.filter { !$0.isHidden }.map { view in
            let tint = (view as? NSImageView)?.contentTintColor ?? (view as? NSTextField)?.textColor
            return "\(type(of: view)) \(view.frame) \(String(describing: tint)) \(String(describing: (view as? NSTextField)?.font))"
        }
    }
    let pairs: [(here: SidebarEntry, there: SidebarEntry, nested: Bool)] = [
        (.init(id: "project:p", title: "Same", symbol: ProjectDraft.defaultIcon, destination: .project("p"), role: .project),
         .init(id: "remote-project:ab:p", title: "Same", symbol: ProjectDraft.defaultIcon, role: .project), false),
        (.init(id: SidebarEntry.chatsID, title: "Chats", symbol: "chat", role: .project),
         .init(id: "remote-chats:ab", title: "Chats", symbol: "chat", role: .project), false),
        (.init(id: "session:s", title: "Same", symbol: "", destination: .session("s"), role: .session(working)),
         .init(id: "remote-session:ab:s", title: "Same", symbol: "", destination: .remoteSession(peer: "ab", session: "s"), role: .session(working)), true),
        (.init(id: "chat:c", title: "Same", symbol: "chat", destination: .chat("c"), role: .chat(.init(working: true, cli: "codex"))),
         .init(id: "remote-chat:ab:c", title: "Same", symbol: "chat", destination: .remoteChat(peer: "ab", thread: "c"), role: .chat(.init(working: true, cli: "codex"))), true),
    ]
    for pair in pairs {
        let here = pictures(pair.here, nested: pair.nested)
        #expect(here.count >= 2 && here == pictures(pair.there, nested: pair.nested), "\(pair.there.id)")
    }
}
