import AppKit
import SwiftUI
import Testing

private let sidebarProject = Project(id: "p1", name: "Project", repo: "o/r", color: nil, workspace: "/tmp")
private func workspaceSession(_ id: String, created: String?, pinned: Bool = false, project: String = "p1", url: String = "") -> WorkspaceSession {
    .init(id: id, projectId: project, workspace: "/tmp", worktree: "/tmp/\(id)", title: id,
          branch: id, url: url, createdAt: created, pinned: pinned)
}

@Test func sidebarPinsLeaveProjectsAndOrphans() {
    let sessions = [workspaceSession("new", created: "2026-02", pinned: true, url: "https://example.com/task"),
                    workspaceSession("old", created: nil),
                    workspaceSession("orphan", created: "2026-01", project: "deleted"),
                    workspaceSession("pinned-orphan", created: "2026-03", pinned: true, project: "deleted")]
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: sessions)
    // Sidebar order: Dashboard, Pinned, Projects (sessions nested), Sessions (orphans); no chat, no Chats.
    #expect(entries.map(\.id) == ["overview", "pull-requests", "automation", "label:pinned", "pin:new", "pin:pinned-orphan", "label:projects", "project:p1",
                                   "label:sessions", "session:orphan"])
    let project = entries.first { $0.id == "project:p1" }
    #expect(project?.children.map(\.id) == ["session:old"])
    for session in sessions {
        #expect(entries.flatMap(\.descendants).filter { $0.destination == .session(session.id) }.count == 1)
    }
    #expect(entries.filter { $0.role == .label }.allSatisfy { $0.destination == nil && $0.children.isEmpty })
    #expect(Set(entries.flatMap(\.descendants).map(\.id)).count == entries.flatMap(\.descendants).count)
    let unpinned = sessions.map { session in var value = session; value.pinned = false; return value }
    let restored = SidebarEntry.make(projects: [sidebarProject], sessions: unpinned)
    #expect(!restored.contains { $0.id == "label:pinned" })
    #expect(restored.first { $0.id == "project:p1" }?.children.map(\.id) == ["session:old", "session:new"])
    #expect(restored.contains { $0.id == "session:pinned-orphan" })
}

/// While voice control listens each session's key shows with no ⌘ held, and goes when it stops.
@MainActor @Test func sessionKeysStayWhileVoiceControlListens() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    func sidebar(listens: Bool) -> CocoaSidebar {
        .init(entries: SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("first", created: "2026-01")]),
              selection: .overview, pinnedIDs: [], sessionShortcuts: ["first": "⌘1"], keepsSessionShortcuts: listens,
              onSelect: { _ in }, onTogglePin: { _ in })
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
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    var selected: SidebarDestination = .overview
    func sidebar(_ sessions: [WorkspaceSession], selection: SidebarDestination) -> CocoaSidebar {
        .init(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions),
              selection: selection, pinnedIDs: Set(sessions.filter(\.pinned).map(\.id)),
              onSelect: { selected = $0 }, onTogglePin: { _ in })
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
    var pinned = first; pinned.pinned = true
    coordinator.update(sidebar([pinned, second], selection: selected))
    let pin = try node("pin:first")
    #expect(outline.item(atRow: outline.selectedRow) as? CocoaSidebar.Node === pin)
    let project = try node("project:p1")
    #expect(project.children.map(\.entry.id) == ["session:second"])
    outline.collapseItem(project)
    coordinator.update(sidebar([first, second], selection: selected))
    #expect(outline.isItemExpanded(project))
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
    #expect(rows.first { $0.id == "session:busy" }?.role == .session(.init(live: true, busy: true, cli: "claude"), pinned: false))
    #expect(rows.first { $0.id == "session:stopped" }?.role == .session(.init(), pinned: false))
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
    let suite = "cascade-sidebar-heading-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("pinned", created: nil, pinned: true)]),
                             selection: .overview, pinnedIDs: ["pinned"], onSelect: { _ in }, onTogglePin: { _ in })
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

/// One column of icons and one of names: a session, pinned or under its project, has its name under the
/// project's, and its dot at the trailing edge, in line with every other.
@MainActor @Test func aSessionsNameLinesUpWithItsProjectsAndItsDotEndsTheRow() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-pinned-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("pinned", created: nil, pinned: true),
                                                                                               workspaceSession("nested", created: nil)],
                                                                 status: ["pinned": .init(live: true, done: true), "nested": .init(live: true, done: true)]),
                             selection: .overview, pinnedIDs: ["pinned"], onSelect: { _ in }, onTogglePin: { _ in })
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
    let pinned = try #require(titleX["pin:pinned"])
    let project = try #require(titleX["project:p1"]), nested = try #require(titleX["session:nested"])
    #expect(pinned == project, "a pinned session's name where a project's is")
    #expect(nested == project, "and so is a nested one's")
    let pinnedDot = try #require(dotX["pin:pinned"]), nestedDot = try #require(dotX["session:nested"])
    #expect(pinnedDot == nestedDot && nestedDot < rowEnd && nestedDot > rowEnd - 18, "the dots in one line at the rows' end")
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
    // Pinned mirrors span projects and keep an order of their own, whatever was dragged inside one.
    let everyPinned = sessions.map { session in var pinned = session; pinned.pinned = true; return pinned }
    func pins(_ order: SidebarOrder) -> [String] {
        SidebarEntry.make(projects: projects, sessions: everyPinned, order: order).filter { $0.id.hasPrefix("pin:") }.map(\.id)
    }
    #expect(pins(.init(sessions: dragged)) == ["pin:a", "pin:x", "pin:b", "pin:c"])
    #expect(pins(.init(sessions: dragged, pinned: ["c", "a"])) == ["pin:c", "pin:a", "pin:x", "pin:b"])
    // Unpinning forgets the place; pinning again joins the end.
    let arranged = SidebarOrder(pinned: ["c", "a", "x", "b"])
    let unpinned = arranged.pinning("c", pinned: false, shown: arranged.pinned)
    #expect(unpinned.pinned == ["a", "x", "b"])
    #expect(unpinned.pinning("c", pinned: true, shown: unpinned.pinned).pinned == ["a", "x", "b", "c"])
    #expect(SidebarOrder().pinning("b", pinned: true, shown: ["a", "x"]).pinned == ["a", "x", "b"])

    // It survives a relaunch through the app's own preferences.
    let suite = "cascade-sidebar-order-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    #expect(UserDefaultsSidebarOrderStore(preferences: preferences).load() == SidebarOrder())
    UserDefaultsSidebarOrderStore(preferences: preferences).save(.init(projects: ["p2"], sessions: dragged, pinned: ["x"]))
    #expect(UserDefaultsSidebarOrderStore(preferences: preferences).load() == .init(projects: ["p2"], sessions: dragged, pinned: ["x"]))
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
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp"),
                    Project(id: "p3", name: "Third", repo: "o/t", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("b", created: "2026-02"),
                    workspaceSession("c", created: "2026-03"), workspaceSession("x", created: "2026-04", project: "p2"),
                    workspaceSession("pa", created: "2026-01", pinned: true),
                    workspaceSession("px", created: "2026-04", pinned: true, project: "p2"),
                    workspaceSession("orphan", created: "2026-05", project: "deleted")]
    var moves: [String] = []
    var value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions),
                             selection: .overview, pinnedIDs: ["pa", "px"], onSelect: { _ in }, onTogglePin: { _ in })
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
    #expect(coordinator.outlineView(outline, pasteboardWriterForItem: try node("pin:pa")) != nil)
    #expect(!drop("pin:pa", on: nil, at: try root("project:p2")))
    #expect(!drop("pin:pa", on: try node("project:p1"), at: 0))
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
                         selection: .overview, pinnedIDs: ["pa", "px"], onSelect: { _ in }, onTogglePin: { _ in })
    value.onMoveProject = { moves.append("project \($0) before \($1 ?? "end")") }
    value.onMoveSession = { moves.append("session \($0) before \($1 ?? "end")") }
    value.onMovePinned = { moves.append("pinned \($0) before \($1 ?? "end")") }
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
    // Pinned sessions reorder independently of the unpinned project sessions.
    #expect(drop("pin:pa", on: try node("pin:px"), at: -1))
    #expect(drop("pin:pa", on: nil, at: try root("pin:px")))
    #expect(moves == ["project p3 before p1", "project p1 before p2", "project p1 before p3",
                      "session a before b", "session b before c", "session b before end",
                      "pinned pa before end", "pinned pa before px"])
    #expect(try node("project:p1").children.map(\.entry.id) == ["session:c", "session:a", "session:b"])
    #expect(rows().sorted() == before.sorted())
}

/// A row that moved out from under a still pointer, or whose exit a menu or a drag swallowed,
/// kept its hover buttons beside the row the pointer went to. The list decides: one row, never a heading.
@MainActor @Test func onlyTheRowUnderThePointerIsHovered() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("b", created: "2026-02")]
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions),
                             selection: .overview, pinnedIDs: [], onSelect: { _ in }, onTogglePin: { _ in })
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
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("pa", created: "2026-02", pinned: true),
                    workspaceSession("orphan", created: "2026-05", project: "deleted")]
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions),
                             selection: .overview, pinnedIDs: ["pa"], onSelect: { _ in }, onTogglePin: { _ in })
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

    for id in ["overview", "pull-requests", "automation", "label:pinned", "label:projects", "session:orphan"] {
        #expect(try !canDrag(id), "\(id)")
    }
    for id in ["pin:pa", "project:p1", "session:a"] { #expect(try canDrag(id), "\(id)") }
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

/// A session has no icon: its name starts under its project's, and its status dot ends the row, under
/// the pointer too. While ⌘ is held the key that selects the session takes the dot's place, with no
/// plate; the name does not move.
@MainActor @Test func aSessionEndsWithItsStatusDot() throws {
    _ = NSApplication.shared
    let entries = SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("a", created: "2026-01")],
                                    status: ["a": SidebarSessionStatus(live: true, cli: "claude")])
    let project = try #require(entries.flatMap(\.descendants).first { $0.id.hasPrefix("project:") })
    let idle = try #require(entries.flatMap(\.descendants).first { $0.id == "session:a" })
    var working = idle
    working.role = .session(SidebarSessionStatus(live: true, busy: true, cli: "claude"), pinned: false)
    let folder = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    folder.configure(project)
    folder.needsLayout = true; folder.layoutSubtreeIfNeeded()
    let folderTitle = try #require(folder.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == project.title }).frame
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    func label(_ text: String) -> NSTextField? {
        cell.needsLayout = true; cell.layoutSubtreeIfNeeded()
        return cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == text && !$0.isHidden }
    }
    // An icon is the sidebar's grey, and its title's colour once its row is selected.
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
    let dot = try #require(cell.subviews.compactMap { $0 as? SidebarStatusDot }.first)
    cell.configure(idle)
    #expect(cell.accessibilityLabel() == "\(idle.title), Idle", "the row reads its status after its title")
    let quietTitle = try #require(label(idle.title)).frame
    #expect(cell.icon.isHidden, "a session has no icon")
    var stopped = idle
    stopped.role = .session(.init(cli: "claude"), pinned: false)
    cell.configure(stopped)
    #expect(label(stopped.title)?.textColor == .labelColor && cell.alphaValue == 1, "a stopped session's name is not greyed, as if disabled")
    cell.configure(idle)
    #expect(dot.isHidden, "an idle session has nothing to say")
    cell.configure(idle, shortcut: "⌘1", besideStatus: true)
    let quietKey = try #require(label("⌘1")).frame
    var done = idle
    done.role = .session(.init(live: true, done: true, cli: "claude"), pinned: false)
    cell.configure(done)
    #expect(!dot.isHidden && dot.state == .done, "a finished one shows its dot until it is looked at")
    let title = try #require(label(done.title)).frame
    #expect(quietTitle.origin == title.origin && quietTitle.maxX > title.maxX, "a name has the dot's room while there is none, and does not move")
    let font = try #require(label(idle.title)?.font)
    let middle = title.minY + font.ascender - (font.capHeight + font.xHeight) / 4
    #expect(abs(dot.frame.midY - middle) <= 0.5, "the dot is on the letters' middle, not the label frame's")
    #expect(title.maxX < dot.frame.minX && dot.frame.maxX <= cell.bounds.width, "the dot ends the row, clear of the name")
    #expect(title.minX == folderTitle.minX, "the name is under the project's")

    cell.configure(working)
    _ = label(working.title)
    #expect(!dot.isHidden && dot.state == .working(cli: "claude"))
    #expect(label("⌘1") == nil)
    let buttons = cell.subviews.compactMap { $0 as? SidebarAccessoryButton }
    cell.hovered = true
    let hoveredTitle = try #require(label(working.title)).frame
    #expect(!dot.isHidden && buttons.allSatisfy(\.isHidden), "the pointer brings no button, and the dot stays")
    #expect(hoveredTitle == title, "the name keeps its place and width")
    cell.hovered = false
    cell.configure(working, shortcut: "⌘1")
    let hint = try #require(label("⌘1"))
    let hinted = try #require(label(working.title)).frame
    #expect(hinted.minX == title.minX && hinted.minY == title.minY, "the name does not move")
    #expect(hint.frame.minX > hinted.maxX && abs(hint.frame.maxX - cell.bounds.width) <= 0.5, "the hint ends where the slot does, clear of the name")
    #expect(!hint.drawsBackground && hint.layer?.backgroundColor == nil)
    #expect(dot.isHidden, "with ⌘ held the key takes the dot's place")
    cell.hovered = true
    #expect(dot.isHidden && buttons.allSatisfy(\.isHidden), "under the pointer too")
    cell.hovered = false
    // Voice control's stays for as long as it listens, so the status is still shown, after it.
    cell.configure(working, shortcut: "⌘1", besideStatus: true)
    let spoken = try #require(label("⌘1")).frame
    #expect(!dot.isHidden && spoken.maxX < dot.frame.minX)
    #expect(spoken == quietKey, "the keys stand in one line, whether a row shows its status or not")
    #expect(try #require(label(working.title)).frame.maxX < spoken.minX, "the name ends before the key")
    cell.configure(working)
    #expect(label("⌘1") == nil && !dot.isHidden)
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
    layOut()
    #expect(gear.isHidden && newTask.isHidden, "at rest the folder shows only its icon and name")
    cell.hovered = true
    layOut()
    let name = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == project.title })
    let natural = try #require(name.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: 1_000, height: 100))).width
    #expect(name.frame.width >= natural, "a short name is not cut short")
    #expect(!gear.isHidden && !newTask.isHidden && gear.frame.maxX < newTask.frame.minX, "the gear stands before New Task")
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
    let expected = try #require(SidebarIcons.rowSymbol("hammer")?.tiffRepresentation)
    for expanded in [false, true] {
        cell.setExpanded(expanded)
        #expect(icon.image?.tiffRepresentation == expected, "the chosen icon is drawn while \(expanded ? "open" : "closed")")
    }
}

/// A closed folder shows how many sessions it holds; an open one, or one under the pointer, does not.
@MainActor @Test func aClosedFolderCountsItsSessions() throws {
    _ = NSApplication.shared
    let project = try #require(SidebarEntry.make(projects: [sidebarProject], sessions: [workspaceSession("a", created: "2026-01"), workspaceSession("b", created: "2026-02")])
        .flatMap(\.descendants).first { $0.id.hasPrefix("project:") })
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    cell.configure(project)
    func shown() -> NSTextField? { cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "2" && !$0.isHidden } }
    cell.setExpanded(false)
    cell.layoutSubtreeIfNeeded()
    let count = try #require(shown(), "a closed folder counts its sessions")
    let name = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == project.title })
    #expect(name.frame.maxX <= count.frame.minX, "the name ends before the count")
    #expect(cell.accessibilityLabel() == "\(project.title), 2 sessions", "VoiceOver hears the count")
    cell.hovered = true
    #expect(shown() == nil, "the count gives way to the folder's buttons")
    cell.hovered = false
    cell.setExpanded(true)
    #expect(shown() == nil, "an open folder shows its sessions instead")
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
    #expect(count.frame.maxX == cell.bounds.width, "in line with the closed folders' counts")
    #expect(cell.accessibilityLabel()?.hasSuffix(", 12") == true)
    #expect(try shown(0) == nil)
    #expect(cell.accessibilityLabel()?.contains("0") == false)
}

/// A session running an agent offers Fork Session, which names the session and asks nothing.
@MainActor @Test func onlyAnAgentsSessionOffersForkSession() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let projects = [Project(id: "p1", name: "First", repo: "o/f", color: nil, workspace: "/tmp")]
    var child = workspaceSession("agent (2)", created: "2026-03"); child.forkedFrom = "agent"
    let sessions = [workspaceSession("agent", created: "2026-01"), workspaceSession("shell", created: "2026-02"), child]
    // A fork is marked after its name; the rest are not.
    let marked = SidebarEntry.make(projects: projects, sessions: sessions).flatMap(\.descendants).filter(\.forked).map(\.id)
    #expect(marked == ["session:agent (2)"])
    var forked: [String] = []
    var value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions),
                             selection: .overview, pinnedIDs: [], onSelect: { _ in }, onTogglePin: { _ in })
    value.forkableIDs = ["agent"]
    value.onForkSession = { forked.append($0) }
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
    #expect(Array(titles.suffix(5)) == ["Rename…", "Pin", "Remove…", "", "Fork"], "\(titles)")
    let fork = try #require(coordinator.menu(for: try node("session:agent"))?.items.first { $0.title == "Fork" })
    #expect(coordinator.menu(for: try node("session:shell"))?.items.contains { $0.title == "Fork" } == false)
    _ = (fork.target as? NSObject)?.perform(try #require(fork.action), with: fork)
    #expect(forked == ["agent"])
}

/// A stopped session offers Reattach Session, first among its session items; a live or busy one does not.
@MainActor @Test func onlyAStoppedSessionOffersReattachSession() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let projects = [Project(id: "p1", name: "First", repo: "o/f", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("stopped", created: "2026-01"), workspaceSession("live", created: "2026-02"),
                    workspaceSession("busy", created: "2026-03")]
    let entries = SidebarEntry.make(projects: projects, sessions: sessions,
                                    status: ["live": SidebarSessionStatus(live: true), "busy": SidebarSessionStatus(busy: true)])
    var reattached: [String] = []
    var value = CocoaSidebar(entries: entries, selection: .overview, pinnedIDs: [], onSelect: { _ in }, onTogglePin: { _ in })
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
    #expect(Array(titles.suffix(4)) == ["Reattach", "Rename…", "Pin", "Remove…"], "\(titles)")
    #expect(coordinator.menu(for: try node("session:live"))?.items.contains { $0.title == "Reattach" } == false)
    #expect(coordinator.menu(for: try node("session:busy"))?.items.contains { $0.title == "Reattach" } == false)
    let reattach = try #require(coordinator.menu(for: try node("session:stopped"))?.items.first { $0.title == "Reattach" })
    _ = (reattach.target as? NSObject)?.perform(try #require(reattach.action), with: reattach)
    #expect(reattached == ["stopped"])
}

/// A click that leaves a session selected hands it the keyboard; a click on a project does not.
@MainActor @Test func clickingASessionRowFocusesItsSession() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let projects = [Project(id: "p1", name: "First", repo: "o/f", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("agent", created: "2026-01")]
    var focused: [String] = []
    var value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions),
                             selection: .overview, pinnedIDs: [], onSelect: { _ in }, onTogglePin: { _ in })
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

/// A session's dot: waiting on a person outranks working, working outranks a finished turn, and only
/// those two have eyes and move — once the dot is in a window and shown, again after it leaves and
/// comes back, and never while Reduce Motion is on. At rest it is a plain circle.
@MainActor @Test func aSessionDotShowsTheAgentsState() {
    let dot = SidebarStatusDot()
    dot.reducesMotion = { false }
    let moving = { dot.isMoving }
    dot.set(SidebarSessionStatus(live: true, cli: "claude"))
    #expect(dot.state == .idle)
    #expect(dot.color == SidebarPalette.idle, "an idle session is pale grey, though its row hides it")
    #expect(!dot.isAlive, "with no eyes")
    dot.set(SidebarSessionStatus(cli: "claude"))
    #expect(dot.state == .stopped && dot.statusLabel == "Stopped", "drawn as an idle one, and read out as stopped")
    #expect(dot.color == SidebarPalette.idle)
    dot.set(SidebarSessionStatus(live: true, busy: true, cli: "unknown-cli"))
    #expect(dot.color != SidebarPalette.idle, "an agent with no colour of its own still differs from idle")
    dot.set(SidebarSessionStatus(live: true, done: true, cli: "claude"))
    #expect(dot.state == .done && !dot.isAlive, "a finished turn ends as a plain circle")
    dot.set(SidebarSessionStatus(live: true, busy: true, done: true, cli: "codex"))
    #expect(dot.state == .working(cli: "codex"))
    #expect(!moving(), "out of a window")
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 40, height: 40), styleMask: [], backing: .buffered, defer: true)
    window.contentView?.addSubview(dot)
    #expect(moving(), "working, in a window")
    dot.removeFromSuperview()
    window.contentView?.addSubview(dot)
    #expect(moving(), "back in a window")
    dot.isHidden = true
    #expect(!moving(), "hidden behind the ⌘ key")
    dot.isHidden = false
    #expect(moving(), "shown again")
    var reduced = true
    dot.reducesMotion = { reduced }
    #expect(!moving(), "Reduce Motion on")
    let outline = { (dot.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)?.path }
    let working = outline()
    dot.set(SidebarSessionStatus(live: true, needsInput: true, cli: "codex"))
    #expect(outline() != working, "held still, working is told from waiting by its shape too")
    dot.set(SidebarSessionStatus(live: true, busy: true, cli: "codex"))
    reduced = false
    NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    #expect(moving(), "Reduce Motion turned off while working")
    dot.set(SidebarSessionStatus(live: true, busy: true, needsInput: true, cli: "claude"))
    #expect(dot.state == .needsInput && dot.statusLabel == "Needs input")
    #expect(moving() && dot.isAlive, "waiting on a person it hops")
    dot.set(SidebarSessionStatus(live: true, done: true, cli: "claude"), animated: true)
    #expect(!moving() && !dot.isAlive, "then the eyes close and it holds still")
}

/// A chat at rest shows no dot, so the one that comes with its agent's work starts from the beginning,
/// not somewhere along its movements.
@MainActor @Test func aChatsDotStartsFromTheBeginningAsItsAgentStarts() async throws {
    let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 240, height: SidebarMetrics.rowHeight))
    let window = NSWindow(contentRect: cell.frame, styleMask: [], backing: .buffered, defer: true)
    window.contentView?.addSubview(cell)
    let dot = try #require(cell.subviews.compactMap { $0 as? SidebarStatusDot }.first)
    dot.reducesMotion = { false }
    let chat = { SidebarEntry(id: "chat", title: "Chat", symbol: "chat", role: .chat($0)) }
    cell.configure(chat(SidebarChatStatus(cli: "claude")))
    #expect(dot.isHidden)
    cell.configure(chat(SidebarChatStatus(working: true, cli: "claude")))
    #expect(!dot.isHidden)
    let box = try #require(dot.layer?.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
    let act = try #require(box.animation(forKey: "act"))
    #expect(act.beginTime > box.convertTime(CACurrentMediaTime(), from: nil), "it has yet to begin")
    #expect(box.animation(forKey: "fillColor") == nil, "in its agent's colour at once, not turning from grey")

    // It fades away when the work is done, stays when more begins meanwhile, and is gone at once from another row.
    let colour = box.fillColor
    cell.configure(chat(SidebarChatStatus(cli: "claude")))
    #expect(!dot.isMoving && dot.isLeaving && !dot.isHidden && box.fillColor == colour)
    cell.configure(chat(SidebarChatStatus(working: true, cli: "claude")))
    #expect(!dot.isLeaving && !dot.isHidden && dot.isMoving && box.animation(forKey: "leave") == nil)
    cell.configure(chat(SidebarChatStatus(cli: "claude")))
    cell.configure(SidebarEntry(id: "other", title: "Other", symbol: "chat", role: .chat(SidebarChatStatus(cli: "claude"))))
    #expect(dot.isHidden && !dot.isLeaving)
    cell.configure(chat(SidebarChatStatus(working: true, cli: "claude")))
    cell.configure(chat(SidebarChatStatus(cli: "claude")))
    for _ in 0..<100 where !dot.isHidden { try await Task.sleep(for: .milliseconds(50)) }
    #expect(dot.isHidden && !dot.isLeaving)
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
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    var chosen: [SidebarDestination] = []
    func sidebar(_ selection: SidebarDestination) -> CocoaSidebar {
        .init(entries: SidebarEntry.make(projects: [sidebarProject], sessions: []), selection: selection, pinnedIDs: [],
              onSelect: { chosen.append($0) }, onTogglePin: { _ in })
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

@Test func aPinnedProjectMovesToPinnedWithItsSessionsInOneOrderWithPinnedSessions() {
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("pa", created: "2026-02", pinned: true),
                    workspaceSession("x", created: "2026-03", project: "p2")]
    let pinned = SidebarEntry.make(projects: projects, sessions: sessions, order: .init(pinnedProjects: ["p1"]))
    // Pinned sessions first, then pinned projects, until dragged; the project leaves Projects.
    #expect(pinned.map(\.id) == ["overview", "pull-requests", "automation", "label:pinned", "pin:pa", "pin:p1",
                                 "label:projects", "project:p2"])
    let folder = pinned.first { $0.id == "pin:p1" }
    #expect(folder?.destination == .project("p1") && folder?.role == .project)
    #expect(folder?.children.map(\.id) == ["session:a"])
    // A dragged order mixes them.
    let arranged = SidebarEntry.make(projects: projects, sessions: sessions, order: .init(pinned: ["p1", "pa"], pinnedProjects: ["p1"]))
    #expect(arranged.map(\.id).filter { $0.hasPrefix("pin:") } == ["pin:p1", "pin:pa"])
    // A project alone is enough for the heading; a pin of a project that is gone shows nothing.
    #expect(SidebarEntry.make(projects: projects, sessions: [], order: .init(pinnedProjects: ["p2"])).map(\.id)
        .contains("label:pinned"))
    #expect(!SidebarEntry.make(projects: projects, sessions: [], order: .init(pinnedProjects: ["gone"])).map(\.id)
        .contains("label:pinned"))
}

@MainActor @Test func aPinnedProjectTradesPlacesWithPinnedSessionsAndOffersUnpin() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("a", created: "2026-01"), workspaceSession("b", created: "2026-02"),
                    workspaceSession("pa", created: "2026-03", pinned: true)]
    var moves: [String] = [], toggled: [String] = []
    var value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: sessions, order: .init(pinnedProjects: ["p1"])),
                             selection: .overview, pinnedIDs: ["pa", "p1"], onSelect: { _ in }, onTogglePin: { toggled.append($0) })
    value.onMovePinned = { moves.append("pinned \($0) before \($1 ?? "end")") }
    value.onMoveSession = { moves.append("session \($0) before \($1 ?? "end")") }
    value.onMoveProject = { moves.append("project \($0) before \($1 ?? "end")") }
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
    func root(_ id: String) throws -> Int { outline.childIndex(forItem: try node(id)) }
    func drop(_ placement: String, on item: CocoaSidebar.Node?, at index: Int) -> Bool {
        let info = SidebarDropInfo(placement: placement)
        defer { info.draggingPasteboard.releaseGlobally() }
        guard coordinator.outlineView(outline, validateDrop: info, proposedItem: item, proposedChildIndex: index) == .move else { return false }
        return coordinator.outlineView(outline, acceptDrop: info, item: item, childIndex: index)
    }

    // The pinned project stays in Pinned; it does not join Projects.
    #expect(!drop("pin:p1", on: nil, at: try root("project:p2") + 1))
    #expect(drop("pin:p1", on: nil, at: try root("pin:pa")))
    #expect(drop("pin:pa", on: nil, at: try root("pin:p1")))
    // Its sessions still move within it.
    #expect(drop("session:b", on: try node("pin:p1"), at: 0))
    #expect(moves == ["pinned p1 before pa", "pinned pa before p1", "session b before a"])

    let menu = try #require(coordinator.menu(for: try node("pin:p1")))
    let unpin = try #require(menu.items.first { $0.title == "Unpin" })
    _ = (unpin.target as AnyObject?)?.perform(unpin.action, with: unpin)
    #expect(toggled == ["p1"])
    #expect(try #require(coordinator.menu(for: try node("project:p2"))).items.contains { $0.title == "Pin" })
}

@Test func pinningAProjectKeepsBothListsAndDeletingItForgetsIt() {
    let pinned = SidebarOrder(projects: ["p2", "p1"]).pinning("p1", pinned: true, shown: ["s"], project: true)
    #expect(pinned.pinned == ["s", "p1"] && pinned.pinnedProjects == ["p1"])
    let unpinned = pinned.pinning("p1", pinned: false, shown: pinned.pinned, project: true)
    #expect(unpinned.pinned == ["s"] && unpinned.pinnedProjects.isEmpty)
    // A session's pin is the backend's: its order changes, the projects' set does not.
    #expect(pinned.pinning("s", pinned: false, shown: pinned.pinned).pinnedProjects == ["p1"])
    let deleted = pinned.removing(project: "p1")
    #expect(deleted.pinned == ["s"] && deleted.pinnedProjects.isEmpty && deleted.projects == ["p2"])
}

@Test func withEveryProjectPinnedTheProjectsHeadingGoes() {
    let ids = SidebarEntry.make(projects: [sidebarProject], sessions: [], order: .init(pinnedProjects: ["p1"])).map(\.id)
    #expect(ids.contains("pin:p1") && !ids.contains("label:projects"))
    // With no project at all the heading stays.
    #expect(SidebarEntry.make(projects: [], sessions: []).map(\.id).contains("label:projects"))
}

/// A folder closed under Projects is closed in Pinned too: the state is the project's, not its row's.
@MainActor @Test func aPinnedFolderKeepsItsProjectsCollapsedState() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    preferences.set(["project:p1"], forKey: "sidebar.collapsed")
    let sessions = [workspaceSession("a", created: "2026-01")]
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions, order: .init(pinnedProjects: ["p1"])),
                             selection: .overview, pinnedIDs: ["p1"], onSelect: { _ in }, onTogglePin: { _ in })
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    let folder = try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == "pin:p1" })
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
                                 pinnedIDs: [], onSelect: { _ in }, onTogglePin: { _ in })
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
        window.orderFrontRegardless()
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
        let bitmap = NSBitmapImageRep(cgImage: try #require(capture(.null, 1 << 3, UInt32(window.windowNumber), 1 | 8)?.takeRetainedValue()))
        let scale = CGFloat(bitmap.pixelsWide) / 260
        // Inside the plate, past the title: the plate's own colour.
        func luminance(_ id: String) throws -> CGFloat {
            let rect = outline.convert(outline.rect(ofRow: try index(id)), to: nil)
            let color = try #require(bitmap.colorAt(x: Int(240 * scale), y: bitmap.pixelsHigh - Int(rect.midY * scale))?.usingColorSpace(.sRGB))
            return color.greenComponent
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
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    func sidebar(_ sessions: [WorkspaceSession], _ selection: SidebarDestination) -> CocoaSidebar {
        .init(entries: SidebarEntry.make(projects: [sidebarProject], sessions: sessions), selection: selection, pinnedIDs: [],
              onSelect: { _ in }, onTogglePin: { _ in })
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
    window.orderFrontRegardless()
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
    let host = NSHostingView(rootView: VStack(spacing: 0) {
        CocoaSidebar(entries: top, selection: .overview, pinnedIDs: [], onSelect: { _ in }, onTogglePin: { _ in }, fixed: true)
            .fixedSize(horizontal: false, vertical: true)
        CocoaSidebar(entries: Array(entries.dropFirst(top.count)), selection: .overview, pinnedIDs: [],
                     onSelect: { _ in }, onTogglePin: { _ in }, onScrolled: { scrolled.append($0) })
    })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    host.frame = window.contentLayoutRect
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
    // The divider under the fixed rows follows the list leaving its top and coming back, told once each way.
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
    window.makeKeyAndOrderFront(nil)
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

@Test func archivedProjectsWaitClosedUnderTheirHeadingLastOfAll() {
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("a", created: "2026-01")]
    let chat = ChatThreadShell(id: "c1", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    let closed = SidebarEntry.make(projects: projects, sessions: sessions, order: .init(archivedProjects: ["p1"]), chats: [chat])
    // Out of Projects, after the chats, closed: the heading alone, saying how many it holds.
    #expect(closed.map(\.id) == ["overview", "pull-requests", "automation", "label:projects", "project:p2",
                                 SidebarEntry.chatsID, "chat:c1", SidebarEntry.archivedID])
    let heading = closed.last
    #expect(heading?.disclosure == false && heading?.detail == "1" && heading?.isHeading == true)
    // Open, each folder follows with its sessions.
    let open = SidebarEntry.make(projects: projects, sessions: sessions, order: .init(archivedProjects: ["p1"], showsArchived: true))
    #expect(open.suffix(2).map(\.id) == [SidebarEntry.archivedID, "archived:p1"])
    #expect(open.last?.children.map(\.id) == ["session:a"] && open.last?.archived == true)
    // With nothing archived there is no heading; an archived pin is no pin.
    #expect(!SidebarEntry.make(projects: projects, sessions: []).map(\.id).contains(SidebarEntry.archivedID))
    let both = SidebarEntry.make(projects: projects, sessions: [], order: .init(pinnedProjects: ["p1"], archivedProjects: ["p1"]))
    #expect(!both.map(\.id).contains("pin:p1"))
}

@MainActor @Test func aClosedSectionShowsItsHeadingAloneAndStaysClosed() throws {
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let sessions = [workspaceSession("a", created: "2026-01")]
    let chat = ChatThreadShell(id: "c1", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    let order = SidebarOrder(pinnedProjects: ["p2"])
    let open = SidebarEntry.make(projects: projects, sessions: sessions, order: order, chats: [chat])
    #expect(open.map(\.id) == ["overview", "pull-requests", "automation", "label:pinned", "pin:p2", "label:projects", "project:p1",
                               SidebarEntry.chatsID, "chat:c1"])
    #expect(open.filter(\.isHeading).allSatisfy { $0.disclosure == true })
    // Each closed heading stays, closed, and its rows go; the other sections are untouched.
    var closed = order
    closed.hiddenSections = ["label:projects", SidebarEntry.chatsID]
    let entries = SidebarEntry.make(projects: projects, sessions: sessions, order: closed, chats: [chat])
    #expect(entries.map(\.id) == ["overview", "pull-requests", "automation", "label:pinned", "pin:p2", "label:projects", SidebarEntry.chatsID])
    #expect(entries.first { $0.id == "label:projects" }?.disclosure == false)
    // Kept across launches.
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    UserDefaultsSidebarOrderStore(preferences: preferences).save(closed)
    #expect(UserDefaultsSidebarOrderStore(preferences: preferences).load().hiddenSections == closed.hiddenSections)
}

@Test func archivingUnpinsAndPinningOrDeletingUnarchives() {
    let pinned = SidebarOrder(projects: ["p1"]).pinning("p1", pinned: true, shown: [], project: true)
    let archived = pinned.archiving("p1", archived: true)
    #expect(archived.archivedProjects == ["p1"] && archived.pinnedProjects.isEmpty && archived.pinned.isEmpty)
    #expect(archived.archiving("p1", archived: false).archivedProjects.isEmpty)
    #expect(archived.pinning("p1", pinned: true, shown: [], project: true).archivedProjects.isEmpty)
    #expect(archived.removing(project: "p1").archivedProjects.isEmpty)
}

@MainActor @Test func anArchivedFolderOffersUnarchiveNotPinAndStaysPut() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    var archives: [String] = [], shown = 0
    var value = CocoaSidebar(entries: SidebarEntry.make(projects: projects, sessions: [],
                                                        order: .init(archivedProjects: ["p1"], showsArchived: true)),
                             selection: .overview, pinnedIDs: [], onSelect: { _ in }, onTogglePin: { _ in })
    value.onToggleArchive = { archives.append($0) }
    value.onToggleSection = { _ in shown += 1 }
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
    func press(_ title: String, on id: String) throws {
        let menu = try #require(coordinator.menu(for: try node(id)))
        let item = try #require(menu.items.first { $0.title == title })
        _ = (item.target as AnyObject?)?.perform(item.action, with: item)
    }
    let titles = try #require(coordinator.menu(for: try node("archived:p1"))).items.map(\.title)
    #expect(titles.contains("Unarchive") && !titles.contains("Pin") && !titles.contains("Archive"))
    try press("Unarchive", on: "archived:p1")
    try press("Archive", on: "project:p2")
    #expect(archives == ["p1", "p2"])
    let archived = try node("archived:p1"), kept = try node("project:p2")
    #expect(!coordinator.canDrag(archived) && coordinator.canDrag(kept))
    coordinator.reselected(try node(SidebarEntry.archivedID))
    #expect(shown == 1)
}

@MainActor @Test func closingASectionSlidesItsRowsOutAndKeepsTheRest() throws {
    _ = NSApplication.shared
    let suite = "cascade-sidebar-test-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let projects = [sidebarProject, Project(id: "p2", name: "Second", repo: "o/s", color: nil, workspace: "/tmp")]
    let chat = ChatThreadShell(id: "c1", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    func entries(_ hidden: Set<String>) -> [SidebarEntry] {
        var order = SidebarOrder(); order.hiddenSections = hidden
        return SidebarEntry.make(projects: projects, sessions: [], order: order, chats: [chat])
    }
    var toggled: [String] = []
    func sidebar(_ rows: [SidebarEntry]) -> CocoaSidebar {
        var value = CocoaSidebar(entries: rows, selection: .overview, pinnedIDs: [], onSelect: { _ in }, onTogglePin: { _ in })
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
    #expect(ids() == entries([]).map(\.id) && heading.entry.disclosure == true)
}

@MainActor @Test func projectsAndChatsOfferAddUnderThePointer() {
    // With nothing yet, Projects stands alone with its "+"; Chats waits for a chat.
    let entries = SidebarEntry.make(projects: [], sessions: [])
    #expect(entries.map(\.id) == ["overview", "pull-requests", "automation", SidebarEntry.projectsID])
    #expect(entries.filter(\.offersAdd).map(\.id) == [SidebarEntry.projectsID])
    // A chat brings Chats, with its "+" too.
    let chat = ChatThreadShell(id: "c1", projectId: ChatProject.standalone, title: "Chat", workingDirectory: "/tmp")
    let withChat = SidebarEntry.make(projects: [], sessions: [], chats: [chat])
    #expect(withChat.filter(\.offersAdd).map(\.id) == [SidebarEntry.projectsID, SidebarEntry.chatsID])
}

@MainActor @Test func aSelectionInAClosedArchivedProjectStillCountsAsListed() {
    let projects = [sidebarProject]
    let sessions = [workspaceSession("a", created: "2026-01")]
    // Archived and closed, neither row is drawn, but both are still there to show.
    #expect(AppViewModel.inventoryLists(.project("p1"), projects: projects, sessions: sessions))
    #expect(AppViewModel.inventoryLists(.session("a"), projects: projects, sessions: sessions))
    #expect(!AppViewModel.inventoryLists(.session("gone"), projects: projects, sessions: sessions))
    #expect(!AppViewModel.inventoryLists(.project("gone"), projects: projects, sessions: sessions))
    #expect(AppViewModel.inventoryLists(.automation, projects: [], sessions: []))
    #expect(SidebarEntry.make(projects: projects, sessions: sessions, order: .init(archivedProjects: ["p1"])).last?.hoverable == false,
            "the Archived heading opens on a click but has nothing to show under the pointer")
}
