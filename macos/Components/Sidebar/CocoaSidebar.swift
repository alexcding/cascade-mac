import AppKit
import SwiftUI

// AppKit owns row reuse, keyboard navigation, selection, and menus. SwiftUI only supplies
// snapshots and receives semantic selection/actions. The look is the system's: a source list
// over the sidebar material, with its selection, its section headers and its label colours.
// What is ours sits inside that: no disclosure triangles (a click on a project folder collapses
// or expands it, and never selects it; it shows selected while its page, or the New Task its row
// opened, is on screen), sessions nested under their project, a folder's icon drawn open while open and its hover Settings and New Task, and the session status dot.
struct CocoaSidebar: NSViewRepresentable {
    let entries: [SidebarEntry]
    let selection: SidebarDestination
    let pinnedIDs: Set<String>
    /// The sessions whose menu offers Fork Session.
    var forkableIDs: Set<String> = []
    /// Shown in place of each session's status, at its trailing edge, while ⌘ alone is held, then gone once it is let go.
    var sessionShortcuts: [String: String] = [:]
    /// Shows them without ⌘ held, while voice control listens: the number is a name to say. They
    /// then stand before the status rather than in its place.
    var keepsSessionShortcuts = false
    let onSelect: (SidebarDestination) -> Void
    let onTogglePin: (String) -> Void
    /// A project's Archive or Unarchive.
    var onToggleArchive: (String) -> Void = { _ in }
    /// A heading clicked: its section shown or hidden, by the heading's id.
    var onToggleSection: (String) -> Void = { _ in }
    /// The Projects heading's hover "+".
    var onNewProject: () -> Void = {}
    /// The Chats heading's hover "+".
    var onNewChat: () -> Void = {}
    /// A project row's hover New Task, at the trailing edge.
    var onNewTask: (String) -> Void = { _ in }
    var onNewRemoteTask: (String, RemoteNewTask) -> Void = { _, _ in }
    var onMoveProject: (String, String?) -> Void = { _, _ in }
    var onMoveSession: (String, String?) -> Void = { _, _ in }
    var onMovePinned: (String, String?) -> Void = { _, _ in }
    var onRemoveSession: (String) -> Void = { _ in }
    var onRenameSession: (String, String) -> Void = { _, _ in }
    /// The Rename prompt's Generate: a name for the session by its agent's CLI, or nil where none
    /// can be asked (a paired Mac's session).
    var onSuggestSessionName: ((String) async throws -> String)?
    var onForkSession: (String) -> Void = { _ in }
    var onReattachSession: (String) -> Void = { _ in }
    /// A session clicked in the sidebar hands the keyboard to its agent; the arrow keys leave it here.
    var onFocusSession: (String) -> Void = { _ in }
    var gitClientLabel: String?
    var onOpenGitClient: (String) -> Void = { _ in }
    var onRenameChat: (String, String) -> Void = { _, _ in }
    /// Called once the deletion was confirmed.
    var onDeleteChat: (String) -> Void = { _ in }
    /// The rows that stay put at the top of the column (New Task, Projects, Automation): their list
    /// does not scroll, and is as tall as its rows, so the list under it scrolls on its own.
    var fixed = false
    /// Whether the list is scrolled away from its top, told when that changes: the column draws a
    /// divider under the fixed rows while their neighbour's rows pass beneath them.
    var onScrolled: (Bool) -> Void = { _ in }
    static let dragType = NSPasteboard.PasteboardType("com.cascade.sidebar-row")

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = SidebarOutlineView()
        let identifier = fixed ? SidebarOutlineView.fixedID : SidebarOutlineView.listID
        outline.identifier = .init(identifier)
        outline.setAccessibilityIdentifier(identifier)
        outline.setAccessibilityLabel(fixed ? String(localized: "Workspace sidebar shortcuts") : String(localized: "Workspace sidebar"))
        outline.outlineTableColumn = SidebarList.configure(outline)
        outline.floatsGroupRows = false
        // Nesting is laid out by the cell, so a session's name lines up under its project's.
        outline.indentationPerLevel = 0
        outline.indentationMarkerFollowsCell = false
        outline.allowsEmptySelection = true
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.registerForDraggedTypes([Self.dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.draggingDestinationFeedbackStyle = .gap
        outline.contextMenu = { [weak coordinator = context.coordinator] item in coordinator?.menu(for: item) }
        outline.onReselect = { [weak coordinator = context.coordinator] item in coordinator?.reselected(item) }
        outline.onClick = { [weak coordinator = context.coordinator] item in coordinator?.clicked(item) }
        outline.canDrag = { [weak coordinator = context.coordinator] item in coordinator?.canDrag(item) ?? false }
        let scroll = fixed ? SidebarFixedScrollView() : NSScrollView()
        if fixed { scroll.contentView = SidebarFixedClipView() }
        SidebarList.setUp(scroll, table: outline)
        if let scroll = scroll as? SidebarFixedScrollView {
            scroll.hasVerticalScroller = false
            scroll.verticalScrollElasticity = .none
            scroll.contentInsets = NSEdgeInsets()
            scroll.watchRows()
        } else {
            context.coordinator.watchScrolling(scroll)
        }
        context.coordinator.outline = outline
        context.coordinator.update(self)
        return scroll
    }


    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.update(self)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.stopShortcutHints()
    }

    @MainActor final class Node: NSObject {
        var entry: SidebarEntry
        var children: [Node] = []
        init(_ entry: SidebarEntry) { self.entry = entry }
    }

    @MainActor final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var parent: CocoaSidebar
        weak var outline: NSOutlineView?
        private var roots: [Node] = []
        private var nodes: [String: Node] = [:]
        /// Each nested row's folder, so a drag — which asks on every mouse move — never searches for it.
        private var homes: [ObjectIdentifier: Node] = [:]
        private var snapshot: [SidebarEntry] = []
        private var updating = false
        private var selectedPlacement: String?
        private var collapsed: Set<String>
        private let preferences: UserDefaults
        private var flagsMonitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var scrollObserver: NSObjectProtocol?
        private var scrolled = false
        private var holdingCommand = false { didSet { if oldValue != holdingCommand { refreshVisibleCells() } } }

        init(parent: CocoaSidebar, preferences: UserDefaults = .standard) {
            self.parent = parent
            self.preferences = preferences
            collapsed = Set(preferences.stringArray(forKey: "sidebar.collapsed") ?? [])
            super.init()
            // ⌘ alone, in this sidebar's window. Any other modifier with it is a different shortcut,
            // and a window that loses the keyboard never hears ⌘ let go.
            flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, let window = self.outline?.window else { return }
                    self.holdingCommand = event.window === window
                        && event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.capsLock) == .command
                }
                return event
            }
            resignObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
                let resigned = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let window = self.outline?.window, resigned == ObjectIdentifier(window) else { return }
                    self.holdingCommand = false
                }
            }
        }

        func stopShortcutHints() {
            if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
            flagsMonitor = nil
            if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
            resignObserver = nil
            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
            scrollObserver = nil
        }

        /// Tells `onScrolled` when the list leaves its top or comes back to it, and once at the start,
        /// so a list made anew says where it is. Told after the event, never inside a view update:
        /// an update that reloads or restores the scroll position moves the clip too.
        func watchScrolling(_ scroll: NSScrollView) {
            let clip = scroll.contentView
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self, weak clip] _ in
                MainActor.assumeIsolated {
                    guard let self, let clip else { return }
                    let now = clip.bounds.minY > -clip.contentInsets.top + 0.5
                    guard now != self.scrolled else { return }
                    self.scrolled = now
                    self.report(now)
                }
            }
            report(false)
        }

        private func report(_ scrolled: Bool) {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scrolled == scrolled else { return }
                self.parent.onScrolled(scrolled)
            }
        }

        func update(_ value: CocoaSidebar) {
            let changedSelection = parent.selection != value.selection
            let hints = shownShortcuts
            parent = value
            defer { if hints != shownShortcuts { refreshVisibleCells() } }
            guard let outline else { return }
            updating = true
            defer { updating = false }
            if snapshot != value.entries {
                if Self.shape(snapshot) == Self.shape(value.entries) {
                    // Same rows, new state (a busy edge, a title, a pin): update in place, so the
                    // hover state survives and nothing reloads under the pointer.
                    func apply(_ entry: SidebarEntry) {
                        if let node = nodes[entry.id], node.entry != entry {
                            node.entry = entry
                            let row = outline.row(forItem: node)
                            if row >= 0 { configureCell(atRow: row, node: node) }
                        }
                        entry.children.forEach(apply)
                    }
                    value.entries.forEach(apply)
                    snapshot = value.entries
                } else if animateRun(to: value.entries) {
                    // One run of rows came or went (a section opened or closed): slid in or out.
                } else {
                    let scrollPosition = outline.enclosingScrollView?.contentView.bounds.origin
                    var retained: [String: Node] = [:]
                    func reconcile(_ entry: SidebarEntry) -> Node {
                        let node = nodes[entry.id] ?? Node(entry)
                        node.entry = entry
                        node.children = entry.children.map(reconcile)
                        retained[entry.id] = node
                        return node
                    }
                    roots = value.entries.map(reconcile)
                    nodes = retained
                    homes = Dictionary(roots.flatMap { folder in folder.children.map { (ObjectIdentifier($0), folder) } },
                                       uniquingKeysWith: { first, _ in first })
                    snapshot = value.entries
                    outline.reloadData()
                    (outline.enclosingScrollView as? SidebarFixedScrollView)?.rowsChanged()
                    for node in roots where !node.children.isEmpty && !collapsed.contains(Self.collapseKey(node.entry)) {
                        outline.expandItem(node)
                    }
                    if let scrollPosition { outline.enclosingScrollView?.contentView.scroll(to: scrollPosition) }
                }
            }
            // A project's row shows selected while its page, or the New Task it opened, is on screen;
            // a click on it still only collapses or expands it.
            let placed = selectedPlacement.flatMap { nodes[$0] }
            let selected = placed?.entry.destination == value.selection
                ? placed : roots.flatMap(flatten).first { $0.entry.destination == value.selection }
            guard let selected else { outline.deselectAll(nil); return }
            let changedPlacement = selectedPlacement != selected.entry.id
            selectedPlacement = selected.entry.id
            if changedSelection || changedPlacement {
                // A newly unpinned child may not be known to the outline while its
                // folder is collapsed. Use the snapshot's parent map to reveal it.
                if let folder = homes[ObjectIdentifier(selected)] { outline.expandItem(folder) }
            }
            let row = outline.row(forItem: selected)
            if row >= 0 {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if changedSelection || changedPlacement { outline.scrollRowToVisible(row) }
            } else { outline.deselectAll(nil) }
        }

        private struct Shape: Equatable { let id: String; let children: [Shape] }
        /// Inserts or removes, animated, the one run of top-level rows that differs, when that is all
        /// that changed: a section heading opened or closed. Every other row keeps its node and is
        /// configured again in place. False, and nothing done, for any other change.
        private func animateRun(to entries: [SidebarEntry]) -> Bool {
            guard let outline else { return false }
            let old = snapshot, new = entries
            guard old.count != new.count else { return false }
            let removing = old.count > new.count
            var prefix = 0
            while prefix < min(old.count, new.count), old[prefix].id == new[prefix].id { prefix += 1 }
            var suffix = 0
            while suffix < min(old.count, new.count) - prefix,
                  old[old.count - 1 - suffix].id == new[new.count - 1 - suffix].id { suffix += 1 }
            guard prefix + suffix == min(old.count, new.count) else { return false }
            // Only the rows right under a heading that was just opened or closed: rows that come or
            // go for any other reason (a project added, the first chat) are placed at once.
            guard prefix > 0, let was = old[prefix - 1].disclosure, let now = new[prefix - 1].disclosure,
                  was != now, now == !removing else { return false }
            let kept = Array(new.prefix(prefix)) + Array(new.suffix(suffix))
            let keptBefore = Array(old.prefix(prefix)) + Array(old.suffix(suffix))
            guard Self.shape(kept) == Self.shape(keptBefore) else { return false }
            let run = removing ? prefix..<(old.count - suffix) : prefix..<(new.count - suffix)
            func forget(_ node: Node) { nodes[node.entry.id] = nil; node.children.forEach(forget) }
            func make(_ entry: SidebarEntry) -> Node {
                let node = Node(entry)
                node.children = entry.children.map(make)
                nodes[entry.id] = node
                return node
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.2
                if removing {
                    roots[run].forEach(forget)
                    roots.removeSubrange(run)
                    outline.removeItems(at: IndexSet(integersIn: run), inParent: nil, withAnimation: [.effectFade, .slideUp])
                } else {
                    roots.insert(contentsOf: new[run].map(make), at: run.lowerBound)
                    outline.insertItems(at: IndexSet(integersIn: run), inParent: nil, withAnimation: [.effectFade, .slideDown])
                    for node in roots[run] where !node.children.isEmpty && !collapsed.contains(Self.collapseKey(node.entry)) {
                        outline.expandItem(node)
                    }
                }
            }
            snapshot = new
            homes = Dictionary(roots.flatMap { folder in folder.children.map { (ObjectIdentifier($0), folder) } },
                               uniquingKeysWith: { first, _ in first })
            // The rows that stayed take their new state: the heading's chevron turns.
            func apply(_ entry: SidebarEntry) {
                if let node = nodes[entry.id], node.entry != entry {
                    node.entry = entry
                    let row = outline.row(forItem: node)
                    if row >= 0 { configureCell(atRow: row, node: node) }
                }
                entry.children.forEach(apply)
            }
            kept.forEach(apply)
            (outline.enclosingScrollView as? SidebarFixedScrollView)?.rowsChanged()
            return true
        }

        private static func shape(_ entries: [SidebarEntry]) -> [Shape] {
            entries.map { Shape(id: $0.id, children: shape($0.children)) }
        }

        private func flatten(_ node: Node) -> [Node] { [node] + node.children.flatMap(flatten) }
        private func children(_ item: Any?) -> [Node] { (item as? Node)?.children ?? roots }
        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? Node)?.children.isEmpty == false }
        /// A click on a project folder only collapses or expands it, and never selects it. Its page opens from
        /// its gear, its menu or its name on Projects, and its row shows selected while that page is open.
        func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
            guard let entry = (item as? Node)?.entry else { return false }
            return entry.destination != nil && entry.projectID == nil
        }
        /// Headings are plain rows that draw themselves as section headers, not the source list's
        /// group rows: it puts 12pt more above a group row unless it is the list's first, so Chats
        /// stood further off the row above it than Pinned or Projects did from Automation.
        func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { false }

        // Drag to reorder, always among siblings: a project within Projects, a session within its
        // own project, a pinned session or project within Pinned. The pasteboard carries the row's placement id.
        private enum Drag: Equatable { case project, session, pinned }
        private func drag(for node: Node) -> Drag? {
            switch node.entry.destination {
            // An archived folder stays where Archived lists it; its sessions still move within it.
            case .project(let id): return node.entry.archived ? nil : node.entry.id == "pin:\(id)" ? .pinned : .project
            case .session(let id):
                // A pinned session moves within Pinned, a project's row within its project; an orphan stays put.
                if node.entry.id == "pin:\(id)" { return .pinned }
                return home(of: node) != nil ? .session : nil
            default: return nil
            }
        }
        private func home(of node: Node) -> Node? { homes[ObjectIdentifier(node)] }
        func canDrag(_ node: Node) -> Bool { drag(for: node) != nil }
        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let node = item as? Node, canDrag(node) else { return nil }
            let pasteboardItem = NSPasteboardItem()
            pasteboardItem.setString(node.entry.id, forType: CocoaSidebar.dragType)
            return pasteboardItem
        }
        /// Where a drop would put `dragged`: a gap among its own siblings.
        private struct Drop {
            let dragged: Node, parent: Node?, from: Int, gap: Int
            /// The sibling the row lands before; nil for the end of its list.
            let before: Node?
            /// The row's index once it has left `from`.
            var to: Int { gap > from ? gap - 1 : gap }
        }
        /// Nil when the pointer is outside the row's own list, or the drop would not move it.
        private func drop(_ info: NSDraggingInfo, item: Any?, index: Int) -> Drop? {
            guard let placement = info.draggingPasteboard.string(forType: CocoaSidebar.dragType),
                  let dragged = nodes[placement], let kind = drag(for: dragged) else { return nil }
            let target = item as? Node
            let parent = kind == .session ? home(of: dragged) : nil
            let siblings = parent?.children ?? roots
            guard let from = siblings.firstIndex(of: dragged) else { return nil }
            // The rows that may trade places: contiguous, since each kind has its own section.
            guard let first = siblings.firstIndex(where: { drag(for: $0) == kind }),
                  let last = siblings.lastIndex(where: { drag(for: $0) == kind }) else { return nil }
            // The table mostly proposes a drop ON a row — a folder's whole height is one target, and
            // the slivers between rows are hard to hit. So a row dropped on another takes its
            // place: before it when dragging up, after it when dragging down. Landing before it
            // either way would make the most common drag, one step down, a drop onto itself.
            let gap: Int
            if kind == .session {
                // The folder's own row sits above its sessions, so a drop on it is the top of the list.
                if target === parent { gap = index < 0 ? first : index }
                else if let target, let position = siblings.firstIndex(of: target) { gap = position < from ? position : position + 1 }
                else { return nil }
            } else if let target {
                // On a row, or anywhere among a project's sessions, counts as that root row.
                guard let top = roots.firstIndex(where: { $0 === target || $0.children.contains(target) }) else { return nil }
                gap = top < from ? top : top + 1
            } else if index < 0 {
                return nil
            } else { gap = index }
            guard gap >= first, gap <= last + 1, gap != from, gap != from + 1 else { return nil }
            return Drop(dragged: dragged, parent: parent, from: from, gap: gap, before: gap <= last ? siblings[gap] : nil)
        }
        func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                         proposedChildIndex index: Int) -> NSDragOperation {
            guard let drop = drop(info, item: item, index: index) else { return [] }
            // Retarget to the gap so the feedback shows where the row will land.
            outlineView.setDropItem(drop.parent, dropChildIndex: drop.gap)
            return .move
        }
        func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
            func id(_ node: Node?) -> String? {
                switch node?.entry.destination {
                case .project(let id), .session(let id): id
                default: nil
                }
            }
            // Everything that can refuse the drop is settled before a row moves.
            guard let drop = drop(info, item: item, index: index), let kind = drag(for: drop.dragged),
                  let moving = id(drop.dragged) else { return false }
            // Move the row here and now. The gap style hides the dragged row until the table is
            // told where it went, and the model's answer arrives later — as the same shape, so
            // it updates in place instead of reloading under the pointer.
            updating = true
            defer { updating = false }
            func move<Row>(_ rows: inout [Row]) { rows.insert(rows.remove(at: drop.from), at: drop.to) }
            if let folder = drop.parent {
                move(&folder.children)
                move(&folder.entry.children)
                if let index = snapshot.firstIndex(where: { $0.id == folder.entry.id }) { move(&snapshot[index].children) }
            } else {
                move(&roots)
                move(&snapshot)
            }
            outlineView.beginUpdates()
            outlineView.moveItem(at: drop.from, inParent: drop.parent, to: drop.to, inParent: drop.parent)
            outlineView.endUpdates()
            switch kind {
            case .project: parent.onMoveProject(moving, id(drop.before))
            case .session: parent.onMoveSession(moving, id(drop.before))
            case .pinned: parent.onMovePinned(moving, id(drop.before))
            }
            return true
        }
        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let entry = (item as? Node)?.entry else { return SidebarMetrics.rowHeight }
            return entry.isHeading ? SidebarMetrics.labelHeight : SidebarMetrics.rowHeight
        }
        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            let row = SidebarRowView()
            row.hoverable = (item as? Node).map { $0.entry.hoverable } ?? false
            return row
        }
        /// A row comes in with its hover buttons or not as the pointer says: after a reload, a folder opening, a scroll.
        func outlineView(_ outlineView: NSOutlineView, didAdd rowView: NSTableRowView, forRow row: Int) {
            guard let outline = outlineView as? SidebarOutlineView, let rowView = rowView as? SidebarRowView else { return }
            rowView.setPointed(row == outline.pointedRow)
            (rowView.numberOfColumns > 0 ? rowView.view(atColumn: 0) as? SidebarCellView : nil)?.pointed = rowView.pointed
        }
        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? Node else { return nil }
            // Headings never share a cell with rows: each kind sets its own font and colour, and a
            // cell reused from the other kind would start from the wrong one.
            let identifier = NSUserInterfaceItemIdentifier(node.entry.isHeading ? "sidebar-heading" : "sidebar-cell")
            let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? SidebarCellView ?? {
                let cell = SidebarCellView()
                cell.identifier = identifier
                return cell
            }()
            configure(cell, node: node, row: outlineView.row(forItem: node))
            return cell
        }

        /// Reconfigures the row's cell.
        private func configureCell(atRow row: Int, node: Node) {
            guard let outline, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView else { return }
            configure(cell, node: node, row: row)
        }

        private func configure(_ cell: SidebarCellView, node: Node, row: Int) {
            guard let outline else { return }
            cell.onNewTask = { [weak self] id in self?.parent.onNewTask(id) }
            cell.onProjectSettings = { [weak self] id in self?.parent.onSelect(.project(id)) }
            cell.onToggleExpanded = { [weak self, weak node] in if let node { self?.reselected(node) } }
            cell.onToggleDisclosure = { [weak self, id = node.entry.id] in self?.parent.onToggleSection(id) }
            cell.onNewProject = { [weak self] in self?.parent.onNewProject() }
            cell.onNewChat = { [weak self] in self?.parent.onNewChat() }
            cell.configure(node.entry, shortcut: node.entry.sessionID.flatMap { shownShortcuts[$0] }, besideStatus: !holdingCommand)
            cell.setExpanded(node.children.isEmpty ? nil : outline.isItemExpanded(node))
            if row >= 0, let rowView = outline.rowView(atRow: row, makeIfNecessary: false) as? SidebarRowView {
                rowView.hoverable = node.entry.hoverable
                cell.hovered = rowView.hovered
            }
            // From where the pointer is, not the row view, which a fresh cell may not have yet: a
            // heading re-made under a still pointer shows its "+" at once.
            // Asked only of a heading with a "+": where the pointer is costs a window-server call.
            cell.pointed = node.entry.offersAdd && row >= 0 && (outline as? SidebarOutlineView)?.pointedRow == row
        }

        /// The keys beside the sessions now: with ⌘ held, or while voice control listens.
        private var shownShortcuts: [String: String] { holdingCommand || parent.keepsSessionShortcuts ? parent.sessionShortcuts : [:] }

        private func refreshVisibleCells() {
            guard let outline else { return }
            outline.enumerateAvailableRowViews { _, row in
                guard let node = outline.item(atRow: row) as? Node else { return }
                configureCell(atRow: row, node: node)
            }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let outline, let node = outline.item(atRow: outline.selectedRow) as? Node,
                  let destination = node.entry.destination else { return }
            selectedPlacement = node.entry.id
            parent.onSelect(destination)
        }

        /// After the selection it made has been shown, so the keyboard goes to the session on screen.
        func clicked(_ node: Node) {
            if let id = node.entry.sessionID { parent.onFocusSession(id) }
        }

        // A click on a folder collapses / expands its sessions — the web sidebar's projectClick;
        // there is no disclosure caret.
        func reselected(_ node: Node) {
            if node.entry.disclosure != nil { parent.onToggleSection(node.entry.id); return }
            guard let outline, node.entry.projectID != nil, !node.children.isEmpty else { return }
            if outline.isItemExpanded(node) { outline.animator().collapseItem(node) }
            else { outline.animator().expandItem(node) }
        }

        func outlineViewItemDidCollapse(_ notification: Notification) { expansionChanged(notification, collapsed: true) }
        func outlineViewItemDidExpand(_ notification: Notification) { expansionChanged(notification, collapsed: false) }
        /// A folder stays open or closed wherever it is listed: a pinned project's key is its Projects row's.
        private static func collapseKey(_ entry: SidebarEntry) -> String {
            entry.projectID.map { "project:\($0)" } ?? entry.id
        }
        private func expansionChanged(_ notification: Notification, collapsed isCollapsed: Bool) {
            guard let outline, let node = notification.userInfo?["NSObject"] as? Node else { return }
            let row = outline.row(forItem: node)
            if row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView {
                configure(cell, node: node, row: row)
            }
            (outline as? SidebarOutlineView)?.syncHover()
            guard !updating else { return }
            if isCollapsed { collapsed.insert(Self.collapseKey(node.entry)) } else { collapsed.remove(Self.collapseKey(node.entry)) }
            preferences.set(Array(collapsed).sorted(), forKey: "sidebar.collapsed")
        }

        func menu(for node: Node) -> NSMenu? {
            let menu = NSMenu()
            func add(_ title: String, action: Selector) {
                let item = NSMenuItem(title: Bundle.main.localizedString(forKey: title, value: title, table: nil), action: action, keyEquivalent: "")
                item.target = self; item.representedObject = node
                menu.addItem(item)
            }
            // A paired Mac's folder, which opens nothing: pinned on this Mac, within its section.
            if node.entry.id.hasPrefix("remote-project:") {
                add("New Task…", action: #selector(newRemoteTask(_:)))
                add(parent.pinnedIDs.contains(node.entry.id) ? "Unpin" : "Pin", action: #selector(togglePin(_:)))
                return menu
            }
            guard let destination = node.entry.destination else { return nil }
            // A paired Mac's session: what its own menu there does, done there; its pin is this Mac's.
            if case .remoteSession = destination {
                if case .session(let status, _) = node.entry.role, !status.live, !status.busy {
                    add("Reattach", action: #selector(reattachSession(_:)))
                }
                add("Rename…", action: #selector(renameSession(_:)))
                add(parent.pinnedIDs.contains(node.entry.id) ? "Unpin" : "Pin", action: #selector(togglePin(_:)))
                add("Remove…", action: #selector(removeSession(_:)))
                if case .session(let status, _) = node.entry.role, SessionAgent(rawValue: status.cli ?? "")?.driver != nil {
                    menu.addItem(.separator())
                    add("Fork", action: #selector(forkSession(_:)))
                }
                return menu
            }
            // A folder's hover gear and New Task, for the keyboard and for anyone who opens its menu instead.
            if case .project(let id) = destination {
                add("Project Settings", action: #selector(projectSettings(_:)))
                add("New Task", action: #selector(newTask(_:)))
                // An archived project is put away: unarchived first, then it may be pinned.
                if !node.entry.archived { add(parent.pinnedIDs.contains(id) ? "Unpin" : "Pin", action: #selector(togglePin(_:))) }
                add(node.entry.archived ? "Unarchive" : "Archive", action: #selector(toggleArchive(_:)))
                menu.addItem(.separator())
            }
            if node.entry.detail.hasPrefix("/") {
                if case .session = destination, let title = parent.gitClientLabel {
                    add(title, action: #selector(openGitClient(_:)))
                }
                add("Reveal in Finder", action: #selector(reveal(_:)))
            }
            // The session and its worktree go together (one unit); the sheet spells out what is
            // stopped and removed, so the menu item only asks for it.
            if case .session(let id) = destination {
                menu.addItem(.separator())
                // Only on a stopped row: its terminal is what there is to bring back.
                if case .session(let status, _) = node.entry.role, !status.live, !status.busy {
                    add("Reattach", action: #selector(reattachSession(_:)))
                }
                add("Rename…", action: #selector(renameSession(_:)))
                add(parent.pinnedIDs.contains(id) ? "Unpin" : "Pin", action: #selector(togglePin(_:)))
                add("Remove…", action: #selector(removeSession(_:)))
                if parent.forkableIDs.contains(id) {
                    menu.addItem(.separator())
                    add("Fork", action: #selector(forkSession(_:)))
                }
            }
            if case .chat = destination {
                menu.addItem(.separator())
                add("Rename…", action: #selector(renameChat(_:)))
                add("Delete…", action: #selector(deleteChat(_:)))
            }
            return menu.items.isEmpty ? nil : menu
        }

        /// The system's own text prompt, as Rename Task's is.
        @objc private func renameChat(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.chatID else { return }
            let alert = NSAlert()
            alert.window.setAccessibilityIdentifier("rename-chat-dialog")
            alert.messageText = String(localized: "Rename Chat")
            alert.addButton(withTitle: String(localized: "Rename"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            let field = NSTextField(string: node.entry.title)
            field.placeholderString = String(localized: "Chat name")
            field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
            field.setAccessibilityIdentifier("rename-chat-input")
            field.setAccessibilityLabel(String(localized: "Chat name"))
            alert.accessoryView = field
            let rename = { [weak self] (response: NSApplication.ModalResponse) in
                let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard response == .alertFirstButtonReturn, !name.isEmpty else { return }
                self?.parent.onRenameChat(id, name)
            }
            if let window = outline?.window {
                alert.beginSheetModal(for: window, completionHandler: rename)
                alert.window.makeFirstResponder(field)
            } else {
                alert.window.initialFirstResponder = field
                rename(alert.runModal())
            }
        }
        /// Asks first: the conversation goes for good.
        @objc private func deleteChat(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.chatID else { return }
            let alert = NSAlert()
            alert.window.setAccessibilityIdentifier("delete-chat-dialog")
            alert.messageText = String(localized: "Delete “\(node.entry.title)”?")
            alert.informativeText = String(localized: "The conversation is deleted for good. Files the agent changed stay as they are.")
            alert.alertStyle = .warning
            let delete = alert.addButton(withTitle: String(localized: "Delete"))
            delete.hasDestructiveAction = true
            alert.addButton(withTitle: String(localized: "Cancel"))
            let answer = { [weak self] (response: NSApplication.ModalResponse) in
                guard response == .alertFirstButtonReturn else { return }
                self?.parent.onDeleteChat(id)
            }
            if let window = outline?.window { alert.beginSheetModal(for: window, completionHandler: answer) }
            else { answer(alert.runModal()) }
        }

        @objc private func toggleArchive(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.projectID else { return }
            parent.onToggleArchive(id)
        }
        @objc private func togglePin(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.pinKey else { return }
            parent.onTogglePin(id)
        }
        /// The system's own text prompt, as a sheet on the sidebar's window. An empty name puts
        /// the worktree folder back; whether anything changed is the app's to decide.
        @objc private func renameSession(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.sessionKey else { return }
            let alert = NSAlert()
            alert.window.setAccessibilityIdentifier("rename-session-dialog")
            alert.messageText = String(localized: "Rename Task")
            alert.informativeText = String(localized: "Leave it empty to show the worktree folder's name.")
            alert.addButton(withTitle: String(localized: "Rename"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            let field = NSTextField(string: node.entry.title)
            field.placeholderString = String(localized: "Task name")
            field.setAccessibilityIdentifier("rename-session-input")
            field.setAccessibilityLabel(String(localized: "Task name"))
            let generator = parent.onSuggestSessionName.flatMap { suggest in
                id.hasPrefix("remote-") ? nil : SessionNameGenerator(field: field, suggest: { try await suggest(id) })
            }
            if let generator {
                alert.accessoryView = generator.view
            } else {
                field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
                alert.accessoryView = field
            }
            let rename = { [weak self] (response: NSApplication.ModalResponse) in
                generator?.cancel()
                guard response == .alertFirstButtonReturn else { return }
                self?.parent.onRenameSession(id, field.stringValue)
            }
            // NSAlert focuses its default button on show, so the field is focused after it.
            if let window = outline?.window {
                alert.beginSheetModal(for: window, completionHandler: rename)
                alert.window.makeFirstResponder(field)
            } else {
                alert.window.initialFirstResponder = field
                rename(alert.runModal())
            }
        }
        /// No prompt: the fork is named after this session with the next number, and opens at once.
        @objc private func forkSession(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.sessionKey else { return }
            parent.onForkSession(id)
        }
        @objc private func reattachSession(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.sessionKey else { return }
            parent.onReattachSession(id)
        }
        @objc private func removeSession(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.sessionKey else { return }
            parent.onRemoveSession(id)
        }
        @objc private func openGitClient(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, case .session(let id) = node.entry.destination else { return }
            parent.onOpenGitClient(id)
        }
        /// A paired Mac's folder's New Task: the branch, the agent and a first message, as a sheet;
        /// the session is made there and its agent started there.
        @objc private func newRemoteTask(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, node.entry.id.hasPrefix("remote-project:") else { return }
            let key = node.entry.id
            let alert = NSAlert()
            alert.window.setAccessibilityIdentifier("remote-new-task-dialog")
            alert.messageText = String(localized: "New Task in \(node.entry.title)")
            alert.informativeText = String(localized: "Made on the other Mac, on a new branch, with its agent started there.")
            alert.addButton(withTitle: String(localized: "Create"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            let branch = NSTextField(string: "")
            branch.placeholderString = String(localized: "New branch name")
            branch.setAccessibilityIdentifier("remote-new-task-branch")
            let agents = SessionAgent.allCases.filter { $0.driver != nil }
            let agent = NSPopUpButton(frame: .zero, pullsDown: false)
            agent.addItems(withTitles: agents.map(\.label))
            agent.setAccessibilityIdentifier("remote-new-task-agent")
            let prompt = NSTextField(string: "")
            prompt.placeholderString = String(localized: "First message (optional)")
            prompt.setAccessibilityIdentifier("remote-new-task-prompt")
            let stack = NSStackView(views: [branch, agent, prompt])
            stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
            stack.frame = NSRect(x: 0, y: 0, width: 300, height: 90)
            for field in [branch, prompt] { field.widthAnchor.constraint(equalToConstant: 300).isActive = true }
            alert.accessoryView = stack
            let create = { [weak self] (response: NSApplication.ModalResponse) in
                let name = branch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                guard response == .alertFirstButtonReturn, !name.isEmpty, agents.indices.contains(agent.indexOfSelectedItem) else { return }
                self?.parent.onNewRemoteTask(key, RemoteNewTask(branch: name, agent: agents[agent.indexOfSelectedItem],
                                                                 prompt: prompt.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            if let window = outline?.window {
                alert.beginSheetModal(for: window, completionHandler: create)
                alert.window.makeFirstResponder(branch)
            } else {
                alert.window.initialFirstResponder = branch
                create(alert.runModal())
            }
        }

        @objc private func newTask(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.projectID else { return }
            parent.onNewTask(id)
        }
        @objc private func projectSettings(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.projectID else { return }
            parent.onSelect(.project(id))
        }
        @objc private func reveal(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: node.entry.detail)])
        }
    }
}

// MARK: - Look

/// css/tokens.css, as dynamic colours: the dark theme is the same palette swap.
enum SidebarPalette {
    private static func dynamic(_ light: UInt32, _ dark: UInt32, alpha: CGFloat = 1) -> NSColor {
        NSColor(name: nil) { appearance in
            rgb(appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light, alpha: alpha)
        }
    }
    private static func rgb(_ hex: UInt32, alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: alpha)
    }
    /// The selected row's plate: a near-black wash in light and a near-white one in dark (Grok's list
    /// rows: 7.8% of #1c1c1c, 8% of #f0f0f0). A hovered row has none, only its buttons.
    static let selection = dynamic(0x1c1c1c, 0xf0f0f0, alpha: 0x14 / 255)
    /// The hairline under the fixed rows while the list beneath them is scrolled: fainter than the
    /// selection, so it reads as an edge and no more.
    static let scrollEdge = dynamic(0x1c1c1c, 0xf0f0f0, alpha: 0.06)
    static let text = dynamic(0x16181d, 0xe8e8e8)      // --text
    static let text2 = dynamic(0x565d68, 0xa2a2a2)     // --text-2
    static let text3 = dynamic(0x9298a3, 0x6e6e6e)     // --text-3
    /// A section heading's title, its chevron and its "+" at rest: the hint grey, whole.
    static let heading = text3
    /// A row's symbol, menu rows and project folders alike: in light mode rgb(122, 128, 139), a step
    /// darker than `text3`; in dark rgb(180, 184, 191). No one system colour is both: secondary label
    /// resolves well dimmer than Finder in dark.
    static let icon = dynamic(0x7a808b, 0xb4b8bf)
    /// An idle or stopped session's dot. Its row hides it, so this shows nowhere: a session's coming to life
    /// takes its agent's colour at once.
    static let idle = dynamic(0xc0c4cb, 0x7b7e86)
    static let success = dynamic(0x16a34a, 0x4ade80)
    static let warn = dynamic(0xd97706, 0xfbbf24)
    /// A session whose turn finished unseen: emerald, deeper on a light sidebar, where a small dot would fade.
    static let done = dynamic(0x1f9d68, 0x44ba82)
    /// A session waiting on a person: a strong yellow, which no one takes for Claude's orange beside
    /// it; a shade deeper on a light sidebar, where full yellow fades into the white.
    static let waiting = dynamic(0xf5c000, 0xffd60a)
    static let danger = dynamic(0xdc2626, 0xf87171)
}

/// The source list both sidebars are, the main window's (`CocoaSidebar`) and Settings'
/// (`SettingsSidebar`): set up in one place so the two cannot drift apart.
@MainActor enum SidebarList {
    /// Gives the table its one column and the sidebar's list style, and returns the column.
    @discardableResult static func configure(_ table: NSTableView) -> NSTableColumn {
        let column = NSTableColumn(identifier: .init("name"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .sourceList
        table.rowSizeStyle = .medium
        table.allowsMultipleSelection = false
        // Typing a letter here must not jump to the row it starts: "a" landed on Automation.
        table.allowsTypeSelect = false
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        return column
    }

    /// The list's scroll view: no ground of its own, so the backdrop shows through.
    static func scrollView(_ table: NSTableView) -> NSScrollView {
        let scroll = NSScrollView()
        setUp(scroll, table: table)
        return scroll
    }

    static func setUp(_ scroll: NSScrollView, table: NSTableView) {
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)
        scroll.documentView = table
    }
}

/// The fixed rows' list (`CocoaSidebar.fixed`): as tall as its rows, from the list's top to the last
/// row's foot, and told again whenever they change size. A list measures its rows short until it is
/// in a window and takes the source list's row height there, so a height read once, at first
/// layout, cut off the last row and its selection.
@MainActor final class SidebarFixedScrollView: NSScrollView {
    nonisolated(unsafe) private var observer: NSObjectProtocol?

    func watchRows() {
        guard let table = documentView else { return }
        table.postsFrameChangedNotifications = true
        observer = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: table, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rowsChanged() }
        }
    }

    private var rowsHeight: CGFloat {
        guard let table = documentView as? NSTableView, table.numberOfRows > 0 else { return 0 }
        return ceil(table.rect(ofRow: table.numberOfRows - 1).maxY)
    }

    func rowsChanged() { invalidateIntrinsicContentSize() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: rowsHeight) }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); rowsChanged() }
    /// A scroll over the fixed rows scrolls the list under them, as it did when they were one list.
    /// The list is found once, not on every event of a fling.
    override func scrollWheel(with event: NSEvent) {
        if list?.window !== window, let root = window?.contentView {
            list = SidebarOutlineView.find(SidebarOutlineView.listID, in: root)?.enclosingScrollView
        }
        guard let list else { return super.scrollWheel(with: event) }
        list.scrollWheel(with: event)
    }
    private weak var list: NSScrollView?

    deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
}

/// The fixed list's clip, held at the list's top, its air above the first row included: whatever
/// asks it to move (a selection shown, a reload, the list's own wish to start at its first row)
/// moves nothing, so the rows never jump.
final class SidebarFixedClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        bounds.origin = .zero
        return bounds
    }
    override func setBoundsOrigin(_ newOrigin: NSPoint) { super.setBoundsOrigin(.zero) }
    override func scroll(to newOrigin: NSPoint) { super.scroll(to: .zero) }
    override var bounds: NSRect {
        get { super.bounds }
        set { super.bounds = NSRect(origin: .zero, size: newValue.size) }
    }
}

/// A medium source list's own measures, and the few the cell adds inside it.
enum SidebarMetrics {
    static let rowHeight: CGFloat = 32       // what `.medium` rows measure
    static let labelHeight: CGFloat = 34     // a section header, at `headingFont`, with Finder's air above it
    /// The toolbar's New Task button's centre from the sidebar's trailing edge, where a heading's "+" stands.
    static let composeCenterInset: CGFloat = 25
    static let headingBottom: CGFloat = 3    // a header's title above its row's bottom edge, near the rows it heads
    // A section header: a point above the system's small size, medium, in the heading grey.
    static let headingSize: CGFloat = NSFont.smallSystemFontSize + 1
    nonisolated(unsafe) static let headingFont = NSFont.systemFont(ofSize: headingSize, weight: .medium)
    static let iconSlot: CGFloat = 24        // a row's leading icon
    static let symbolSize: CGFloat = 17      // a row symbol's point size: a glyph a little under what the list drew at 14
    static let glyphSide: CGFloat = 15.5     // a row glyph covers this square's area: the grid glyph the list was tuned on, at `symbolSize`
    static let glyphMaxWidth: CGFloat = 16.5 // and is no wider than this, so a flat glyph does not stretch past the others
    static let leading: CGFloat = 2          // cell edge to the icon slot
    static let gap: CGFloat = 6              // title to accessory
    static let iconGap: CGFloat = 3          // icon slot to title: the glyph sits inside its slot, so less reads as close
    static let trailing: CGFloat = 4         // accessory to the cell edge
    static let radius: CGFloat = 8
}

// MARK: - Views

/// A session's status, a small circle ending the row. A row with nothing to say, its session idle
/// or stopped, hides it (`SidebarCellView.showsDot`), so a dot always means something. It is plain and
/// green when a turn finished that nobody has looked at. While there is something going on it comes alive: it opens two eyes, cut
/// through it so the row shows in them, in the agent's own colour while it works (Claude's orange,
/// Codex's purple) and in yellow while it waits on a person. At work it goes through movements
/// of its agent's own (`SidebarMotion`), turning into other shapes for some; waiting, it hops to be seen (`Act`). When that is
/// over the eyes close, and it settles into a plain circle or, with nothing left to say, fades away. It moves by a point or so. When the system
/// asks for reduced motion it holds still, a working one in its agent's own shape.
@MainActor final class SidebarStatusDot: NSView {
    enum State: Equatable {
        case stopped, idle, done, needsInput
        case working(cli: String?)
    }
    static let size: CGFloat = 12
    /// The dot's width in the points its shapes are designed in, the same in every state, and how much larger
    /// it is drawn: 10 points, a little over a capital's height in the name beside it.
    private nonisolated static let side: CGFloat = 8
    private nonisolated static let scale: CGFloat = 10 / 8
    private static let drawn = side * scale
    private static let settling: TimeInterval = 0.35
    /// The dot, with its eyes cut out of its path. The layer tilts and nods; looking about and blinking
    /// are its path's.
    private let face = CAShapeLayer()
    private(set) var state: State?
    /// The system's Reduce Motion setting; a test answers it for itself.
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion } {
        didSet { displayOptionsChanged() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        face.bounds = CGRect(x: 0, y: 0, width: Self.drawn, height: Self.drawn)
        face.fillRule = .evenOdd
        layer?.addSublayer(face)
        // Reduce Motion turned on or off while a session works takes effect at once.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Something is going on, so the dot has its eyes open.
    var isAlive: Bool {
        switch state {
        case .working, .needsInput: true
        case .stopped, .idle, .done, nil: false
        }
    }

    /// `animated`: the same session's state changed, so the dot turns from one into the other; a cell
    /// given another row is simply that row's. `appearing`: it was not shown, so it comes in its own
    /// colour, turning from nothing. `leaving`: its row has no more use for it, so it fades and hides.
    func set(_ status: SidebarSessionStatus, animated: Bool = false, appearing: Bool = false, leaving: Bool = false) {
        if !animated { stay() }
        let next: State = status.needsInput ? .needsInput : status.busy ? .working(cli: status.cli)
            : status.done ? .done : status.live ? .idle : .stopped
        guard next != state else { return }
        state = next
        let animated = animated && window != nil && !reducesMotion()
        stay()
        stop(settling: animated && !appearing)
        if animated && leaving { return leave() }
        paint(animated: animated && !appearing)
        animate(arriving: animated)
    }

    private var departure: Task<Void, Never>?
    /// Fading away, in the colour it had, and hidden once it has.
    var isLeaving: Bool { departure != nil }
    private func leave() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        face.path = still
        CATransaction.commit()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = Self.settling
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        face.add(fade, forKey: Self.leaveKey)
        departure = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.settling))
            guard !Task.isCancelled, let self else { return }
            isHidden = true
            superview?.needsLayout = true // the name takes its room
        }
    }
    private func stay() {
        departure?.cancel(); departure = nil
        face.removeAnimation(forKey: Self.leaveKey)
    }

    private static let actKey = "act", leaveKey = "leave"
    /// Whether the dot is moving about.
    var isMoving: Bool { face.animation(forKey: Self.actKey) != nil }

    /// What the dot, a circle, turns into while it works: how much of each.
    private struct Form {
        var square: CGFloat = 0, egg: CGFloat = 0
        /// Claude's burst of rays, and how far it has turned; Codex's cloud, and the hexagon it grows from.
        var burst: CGFloat = 0, turn: CGFloat = 0, cloud: CGFloat = 0, hexagon: CGFloat = 0

        /// How far its outline is from its middle, in one direction.
        func reach(_ angle: CGFloat) -> CGFloat {
            var reach = SidebarStatusDot.side / 2 * (1 - square - egg - burst - cloud - hexagon)
            if square != 0 { reach += Self.square(angle, half: 4, corner: 2.3) * square }
            if egg != 0 { reach += egg / hypot(cos(angle) / 3.85, sin(angle) / 4.7) }
            if burst != 0 { reach += (4.15 + 0.85 * cos(8 * (angle - turn))) * burst }
            if cloud != 0 { reach += (3.95 + 0.85 * abs(cos(3 * angle))) * cloud }
            if hexagon != 0 { reach += Self.hexagon(angle, half: 4, corner: 1.2) * hexagon }
            return reach
        }
        /// Its corners point where the cloud's puffs do, so each grows into one.
        private static func hexagon(_ angle: CGFloat, half: CGFloat, corner: CGFloat) -> CGFloat {
            let sixth = CGFloat.pi / 3, off = abs(angle - (angle / sixth).rounded() * sixth), inner = half - corner
            guard half * tan(sixth / 2 - off) > inner * tan(sixth / 2) else { return half / cos(sixth / 2 - off) }
            let middle = inner / cos(sixth / 2), across = middle * sin(off)
            return middle * cos(off) + sqrt(max(0, corner * corner - across * across))
        }
        private static func square(_ angle: CGFloat, half: CGFloat, corner: CGFloat) -> CGFloat {
            let (across, up) = (abs(cos(angle)), abs(sin(angle)))
            let long = max(across, up), short = min(across, up), flat = half / long, middle = half - corner
            guard flat * short > middle else { return flat }
            let along = middle * (long + short)
            return along + sqrt(max(0, along * along - 2 * middle * middle + corner * corner))
        }
    }

    /// The dot with its eyes cut out, looking `x`, `y` from straight ahead, and `open` from 0, shut to
    /// nothing, to 1. Always as many points and curves, so any one bends into any other.
    private static func shape(_ form: Form = Form(), x: CGFloat = 0, y: CGFloat = 0, open: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addLines(between: (0..<96).map { step in
            let angle = CGFloat(step) / 48 * .pi, reach = form.reach(angle)
            return CGPoint(x: side / 2 + reach * cos(angle), y: side / 2 + reach * sin(angle))
        })
        path.closeSubpath()
        // Shut, an eye has no width either, so no line is left where it was.
        let width = 1.1 * min(1, open * 10), height = 2.1 * open
        for eye: CGFloat in [-1.3, 1.3] {
            path.addEllipse(in: CGRect(x: side / 2 + eye + x - width / 2, y: side / 2 + 0.3 + y - height / 2, width: width, height: height))
        }
        var larger = CGAffineTransform(scaleX: scale, y: scale)
        return path.copy(using: &larger) ?? path
    }

    /// Values at moments of a loop, in seconds, eased from each to the next and held after the last.
    private struct Track {
        let moments: [(at: Double, value: CGFloat)]
        init(_ moments: (Double, CGFloat)...) { self.moments = moments }
        func value(at time: Double) -> CGFloat {
            guard let next = moments.firstIndex(where: { $0.at >= time }) else { return moments.last?.value ?? 0 }
            guard next > 0 else { return moments[0].value }
            let (from, to) = (moments[next - 1], moments[next])
            let part = CGFloat((time - from.at) / (to.at - from.at))
            return from.value + (to.value - from.value) * part * part * (3 - 2 * part)
        }
    }

    /// What a dot does, over and over, from a plain circle looking straight ahead and back to it.
    private struct Act {
        var duration: TimeInterval
        /// The eyes.
        var x = Track((0, 0)), y = Track((0, 0)), open = Track((0, 1))
        /// The shapes it turns into.
        var square = Track((0, 0)), egg = Track((0, 0))
        var burst = Track((0, 0)), turn = Track((0, 0)), cloud = Track((0, 0)), hexagon = Track((0, 0))
        /// The whole dot.
        var tilt = Track((0, 0)), slide = Track((0, 0)), lift = Track((0, 0)), swell = Track((0, 0))

        /// Claude's, slow and soft: opens into its burst and turns a little, looking up (from 0); floats
        /// about, a circle, its eyes wandering (4.5); nods over its work, an egg (8); opens again
        /// (11.5); and leans to each side, a rounded square (15), with a blink.
        static let bloom = Act(
            duration: 18,
            x: Track((4.7, 0), (5.4, -1.1), (6.7, 1.1), (7.6, 0), (15, 0), (15.5, -1), (16.4, 1), (17, 0)),
            y: Track((0, 0), (0.6, 0.9), (3.6, 0.9), (4.3, 0), (4.8, 1), (7.3, 1), (7.8, 0), (8, 0), (8.4, -1), (11, -1), (11.5, 0)),
            open: Track((2, 1), (2.11, 0.12), (2.22, 1), (13, 1), (13.11, 0.12), (13.22, 1), (17.3, 1), (17.41, 0.12), (17.52, 1)),
            square: Track((14.2, 0), (14.9, 1), (17.1, 1), (17.7, 0)),
            egg: Track((7.9, 0), (8.5, 1), (10.9, 1), (11.5, 0)),
            burst: Track((0, 0), (0.7, 1), (3.8, 1), (4.5, 0), (11.4, 0), (12.1, 1), (14.2, 1), (14.9, 0)),
            turn: Track((0, 0), (4.5, .pi / 2), (11.4, .pi / 2), (14.9, .pi)),
            tilt: Track((4.7, 0), (5.4, 0.12), (6.7, -0.12), (7.6, 0), (15, 0), (15.6, 0.26), (16.5, -0.26), (17.1, 0)),
            slide: Track((4.5, 0), (5.4, -1.1), (6.7, 1.1), (7.6, 0)),
            lift: Track((4.4, 0), (5, 1), (7.2, 1), (7.8, 0), (8.5, 0), (9, -1.4), (9.5, 0), (10, -1.4), (10.5, 0)))

        /// Codex's, quick and exact: a hexagon that puffs up into its cloud, swelling twice, glancing about (from 0);
        /// hops to one side and the other, a rounded square (6); and looks all round, a circle (9.2), with a blink.
        static let puff = Act(
            duration: 13,
            x: Track((0.9, 0), (1.1, -1.1), (2, -1.1), (2.2, 1.1), (3.2, 1.1), (3.4, 0),
                     (6, 0), (6.2, -1), (6.9, -1), (7.1, 1), (7.8, 1), (8, -1), (8.6, -1), (8.8, 0),
                     (9.5, 0), (9.8, 1.1), (10.6, -1.1), (11.4, 1.1), (11.8, 0)),
            y: Track((3.4, 0), (3.6, 1.1), (4.7, 1.1), (4.9, 0), (9.8, 0), (10.2, -0.9), (11, 0.9), (11.4, 0)),
            open: Track((4.1, 1), (4.21, 0.12), (4.32, 1), (12.3, 1), (12.41, 0.12), (12.52, 1)),
            square: Track((5.3, 0), (5.8, 1), (8.9, 1), (9.3, 0)),
            cloud: Track((1.2, 0), (1.7, 1), (5.3, 1), (5.8, 0)),
            hexagon: Track((0, 0), (0.4, 1), (1.2, 1), (1.7, 0)),
            slide: Track((6, 0), (6.4, -1.5), (6.9, -1.5), (7.3, 1.5), (7.8, 1.5), (8.2, -1.5), (8.6, -1.5), (8.9, 0)),
            lift: Track((6, 0), (6.2, 1.5), (6.4, 0), (6.9, 0), (7.1, 1.5), (7.3, 0), (7.8, 0), (8, 1.5), (8.2, 0), (8.6, 0), (8.75, 1), (8.9, 0)),
            swell: Track((1.8, 0), (2.1, 0.1), (2.5, 0), (3.2, 0), (3.5, 0.1), (3.9, 0)))

        /// Hops up to be seen.
        static let waiting = Act(duration: 2.8, lift: Track((0, 0), (0.6, 1.4), (1.2, 0)))

        /// Drawn in short even steps, twenty a second.
        @MainActor func animations() -> [String: CAKeyframeAnimation] {
            let steps = Int(duration * 20)
            let times = (0...steps).map { Double($0) / Double(steps) }
            func loop(_ path: String, _ value: (Double) -> Any) -> CAKeyframeAnimation {
                let animation = CAKeyframeAnimation(keyPath: path)
                animation.values = times.map { value($0 * duration) }
                animation.keyTimes = times.map { NSNumber(value: $0) }
                animation.duration = duration
                animation.repeatCount = .infinity
                return animation
            }
            return [
                SidebarStatusDot.actKey: loop("path") { time in
                    SidebarStatusDot.shape(
                        Form(square: square.value(at: time), egg: egg.value(at: time),
                             burst: burst.value(at: time), turn: turn.value(at: time), cloud: cloud.value(at: time), hexagon: hexagon.value(at: time)),
                        x: x.value(at: time), y: y.value(at: time), open: open.value(at: time))
                },
                "tilt": loop("transform.rotation.z") { tilt.value(at: $0) },
                "slide": loop("transform.translation.x") { slide.value(at: $0) * scale },
                "lift": loop("transform.translation.y") { lift.value(at: $0) * scale },
                "swell": loop("transform.scale") { 1 + swell.value(at: $0) },
            ]
        }
    }

    /// How its agent's dot moves while it works; nil in any other state.
    private var motion: SidebarMotion? {
        guard case .working(let cli) = state else { return nil }
        return AgentDrivers.of(cli)?.sidebarMotion ?? .bloom
    }
    /// The dot as it is with nothing moving it. Where nothing may, a working one keeps its agent's own
    /// shape, so it is told from one waiting on a person by more than its colour.
    private var still: CGPath {
        var form = Form()
        if reducesMotion() {
            switch motion {
            case .bloom: form.burst = 1
            case .puff: form.cloud = 1
            case nil: break
            }
        }
        return Self.shape(form, open: isAlive ? 1 : 0)
    }

    /// Worked out once each, for every dot there is.
    private static let bloom = Act.bloom.animations(), puff = Act.puff.animations(), waiting = Act.waiting.animations()
    private var movements: [String: CAKeyframeAnimation]? {
        switch motion {
        case .bloom: Self.bloom
        case .puff: Self.puff
        case nil: state == .needsInput ? Self.waiting : nil
        }
    }

    /// Starts or stops what moves: only while the dot is alive, in a window and shown, and Reduce
    /// Motion is off. A layer's animation does not survive the view leaving its window, so it is
    /// started again on the way back in. `arriving`: the state has just come, so the dot begins once
    /// it has turned into it; any other begins somewhere along, so a list of them never moves in step.
    private func animate(arriving: Bool = false) {
        guard isAlive, window != nil, !isHiddenOrHasHiddenAncestor, !reducesMotion() else {
            if isMoving { stop() }
            return
        }
        guard !isMoving, let movements, let duration = movements[Self.actKey]?.duration else { return }
        let begins = face.convertTime(CACurrentMediaTime(), from: nil) + (arriving ? Self.settling : -.random(in: 0..<duration))
        for (key, movement) in movements {
            guard let movement = movement.copy() as? CAKeyframeAnimation else { continue }
            movement.beginTime = begins
            face.add(movement, forKey: key)
        }
    }

    /// Ends what moves; `settling` eases the dot from however it was drawn to its place.
    private func stop(settling: Bool = false) {
        let shown = face.presentation()
        face.removeAllAnimations()
        guard settling, let shown else { return }
        func ease(_ path: String, from: Any?, to: Any?) {
            let animation = CABasicAnimation(keyPath: path)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = Self.settling
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            face.add(animation, forKey: "settle " + path)
        }
        ease("transform", from: NSValue(caTransform3D: shown.transform), to: NSValue(caTransform3D: CATransform3DIdentity))
        ease("path", from: shown.path, to: still)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        animate()
    }

    override func viewDidHide() {
        super.viewDidHide()
        stay()
        animate()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        animate()
    }

    @objc private func displayOptionsChanged() {
        paint()
        animate()
    }

    /// The state in words. The dot is not an accessibility element; its row reads this after its title.
    var statusLabel: String {
        switch state {
        case .idle, nil: String(localized: "Idle")
        case .stopped: String(localized: "Stopped")
        case .done: String(localized: "Done")
        case .needsInput: String(localized: "Needs input")
        case .working: String(localized: "Working")
        }
    }

    var color: NSColor {
        switch state {
        case .idle, .stopped, nil: SidebarPalette.idle
        case .done: SidebarPalette.done
        case .needsInput: SidebarPalette.waiting
        // An agent with no driver has no colour of its own: a darker grey than idle's.
        case .working(let cli): AgentDrivers.of(cli)?.sidebarTint ?? SidebarPalette.text2
        }
    }

    /// A layer takes a resolved colour, so it is resolved again when the appearance changes.
    private func paint(animated: Bool = false) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        CATransaction.setAnimationDuration(Self.settling)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeInEaseOut))
        defer { CATransaction.commit() }
        var tint = CGColor.clear
        effectiveAppearance.performAsCurrentDrawingAppearance { tint = color.cgColor }
        face.fillColor = tint
        face.path = still
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paint()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        face.contentsScale = window?.backingScaleFactor ?? 2
        // On whole pixels, or a side of a half point blurs its edges.
        let middle = CGRect(x: bounds.midX - Self.drawn / 2, y: bounds.midY - Self.drawn / 2, width: Self.drawn, height: Self.drawn)
        let origin = window == nil ? middle.origin : backingAlignedRect(middle, options: .alignAllEdgesNearest).origin
        face.position = CGPoint(x: origin.x + Self.drawn / 2, y: origin.y + Self.drawn / 2)
        CATransaction.commit()
    }
}

/// The row draws its selection, and tracks the pointer for the cell's hover buttons alone.
@MainActor final class SidebarRowView: NSTableRowView {
    /// Rows that react to the pointer: anything selectable. Headings never do, Archived included.
    var hoverable = true
    private(set) var hovered = false {
        didSet {
            guard oldValue != hovered else { return }
            (numberOfColumns > 0 ? view(atColumn: 0) as? SidebarCellView : nil)?.hovered = hovered
        }
    }
    /// The plate's shape, as the source list draws its selection: in from each side and rounded, but
    /// a point short of the row at top and bottom.
    static let plateInset: CGFloat = 10
    static let plateRadius: CGFloat = 8
    static let plateGap: CGFloat = 1
    private func fillPlate(_ color: NSColor) {
        color.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: Self.plateInset, dy: Self.plateGap), xRadius: Self.plateRadius, yRadius: Self.plateRadius).fill()
    }

    /// The source list puts its selection in as a material view in the row. It is hidden here, and
    /// the row draws the plate itself.
    /// Hidden again on each selection change too, so a list that shows it again never doubles the plate.
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if subview is NSVisualEffectView { subview.isHidden = true }
    }
    private func hideListSelection() {
        for view in subviews where view is NSVisualEffectView { view.isHidden = true }
    }
    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        if isSelected { fillPlate(SidebarPalette.selection) }
    }

    /// A sidebar selection says where the detail pane is, not where the keyboard is: it stays the
    /// quiet grey plate whether or not the list has focus, as in Finder's sidebar.
    override var isEmphasized: Bool { get { false } set {} }
    /// A selected row's icons take its title's colour.
    override var isSelected: Bool {
        didSet {
            (numberOfColumns > 0 ? view(atColumn: 0) as? SidebarCellView : nil)?.selected = isSelected
            if oldValue != isSelected { hideListSelection(); needsDisplay = true }
        }
    }

    /// Shows the row's hover buttons or hides them. Which row is under the pointer is the list's to say
    /// (`SidebarOutlineView.syncHover`), so no two rows show theirs at once.
    func setPointed(_ pointed: Bool) {
        hovered = pointed && hoverable
        self.pointed = pointed
    }
    /// Under the pointer, hoverable or not: a heading is not, but shows its "+".
    private(set) var pointed = false {
        didSet { if oldValue != pointed { (numberOfColumns > 0 ? view(atColumn: 0) as? SidebarCellView : nil)?.pointed = pointed } }
    }

    override func prepareForReuse() { super.prepareForReuse(); hovered = false; pointed = false }
}

@MainActor final class SidebarCellView: NSTableCellView {
    var onNewTask: (String) -> Void = { _ in }
    /// A project row's hover gear: the project's Settings.
    var onProjectSettings: (String) -> Void = { _ in }
    /// Opens or closes the folder, as a click on it does.
    var onToggleExpanded: () -> Void = {}
    /// Opens or closes a heading's section, as a click on it does.
    var onToggleDisclosure: () -> Void = {}
    /// The Projects heading's "+".
    var onNewProject: () -> Void = {}
    /// The Chats heading's "+".
    var onNewChat: () -> Void = {}
    var hovered = false { didSet { if oldValue != hovered { applyState() } } }
    /// Under the pointer, whether or not the row is `hoverable`: what shows a heading's "+".
    var pointed = false { didSet { if oldValue != pointed { applyState() } } }
    /// A heading's disclosure chevron, turned rather than swapped as its section opens and closes.
    private let chevron = SidebarChevron()
    /// Told by its row, and read off a row it is put into.
    var selected = false { didSet { if oldValue != selected { applyState() } } }

    /// The row's leading icon. Not the cell's `imageView`: the source list restyles that one, at its own
    /// point size and in its own grey whatever its tint, so the icon would match neither the cell's size nor its title.
    let icon = NSImageView()
    private let dot = SidebarStatusDot()
    /// The session's key, in the status dot's trailing slot while ⌘ is held.
    private let shortcut = NSTextField(labelWithString: "")
    /// Whether the key stands before the dot (voice control's, up for as long as it listens) rather than in its place.
    private var shortcutBesideStatus = false
    /// A closed folder's count of the sessions it holds, in its New Task's slot.
    private let count = NSTextField(labelWithString: "")
    /// Whether the folder is open, as `setExpanded` was last told; nil for a row with nothing to open.
    private var expanded: Bool?
    private let title = NSTextField(labelWithString: "")
    /// After a chat's title: its project, or its folder, in the secondary label colour.
    private let subtitle = NSTextField(labelWithString: "")
    /// After a forked session's name.
    private let forkMark = NSImageView()
    private let accessory = SidebarAccessoryButton()
    /// A folder's gear, before its New Task under the pointer: the project's Settings.
    private let settings = SidebarAccessoryButton()
    private var entry = SidebarEntry(id: "", title: "", symbol: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.lineBreakMode = .byTruncatingTail
        title.cell?.truncatesLastVisibleLine = true
        title.maximumNumberOfLines = 1
        shortcut.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        shortcut.textColor = .secondaryLabelColor
        shortcut.alignment = .right
        count.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        count.textColor = .secondaryLabelColor
        count.alignment = .right
        // Down only: a symbol is already the size its font makes it, and must not be stretched to the slot.
        icon.imageScaling = .scaleProportionallyDown
        icon.wantsLayer = true
        accessory.target = self
        accessory.action = #selector(accessoryPressed)
        settings.target = self
        settings.action = #selector(settingsPressed)
        settings.image = SidebarIcons.projectActionSymbol("gearshape")
        settings.toolTip = String(localized: "Project Settings")
        settings.setAccessibilityLabel(settings.toolTip)
        forkMark.image = SidebarIcons.mark("fork", size: Self.forkMarkSize)
        forkMark.setAccessibilityLabel(String(localized: "Forked session"))
        subtitle.lineBreakMode = .byTruncatingTail
        subtitle.maximumNumberOfLines = 1
        subtitle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        subtitle.textColor = .secondaryLabelColor
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        [icon, dot, title, subtitle, forkMark, accessory, settings, shortcut, count, chevron].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        // Taken out of a row, it keeps what it was told until it is put into another.
        guard let row = superview as? NSTableRowView else { return }
        selected = row.isSelected
    }

    // The table builds a drag image from `imageView` and `textField`. This cell has neither,
    // so the default image would be empty — and the gap style hides the row
    // itself, so a dragged row would all but vanish until it was dropped. Drag a picture of the whole cell instead, minus the hover button.
    override var draggingImageComponents: [NSDraggingImageComponent] {
        guard bounds.width > 0, bounds.height > 0, let bitmap = bitmapImageRepForCachingDisplay(in: bounds) else {
            return super.draggingImageComponents
        }
        // A dragged row is under the pointer, where a folder shows its buttons: the picture leaves them out.
        let hover = [accessory, settings], wasHidden = hover.map(\.isHidden)
        hover.forEach { $0.isHidden = true }
        cacheDisplay(in: bounds, to: bitmap)
        zip(hover, wasHidden).forEach { $0.isHidden = $1 }
        let image = NSImage(size: bounds.size)
        image.addRepresentation(bitmap)
        let component = NSDraggingImageComponent(key: .icon)
        component.contents = image
        component.frame = bounds
        return [component]
    }

    func configure(_ entry: SidebarEntry, shortcut hint: String? = nil, besideStatus: Bool = false) {
        // The same heading opened or closed turns its chevron; a cell given another row sets it.
        let turned = entry.id == self.entry.id && entry.disclosure != nil && self.entry.disclosure != nil
            && entry.disclosure != self.entry.disclosure
        let sameRow = entry.id == self.entry.id
        self.entry = entry
        chevron.isHidden = entry.disclosure == nil
        if let open = entry.disclosure { chevron.set(open: open, animated: turned) }
        expanded = nil
        shortcut.stringValue = hint ?? ""
        shortcut.isHidden = hint == nil
        shortcutBesideStatus = besideStatus
        title.stringValue = entry.title
        subtitle.stringValue = entry.subtitle
        subtitle.isHidden = entry.subtitle.isEmpty
        // Every label is the cell's own to style. On macOS 27 the table turns a selected row's label
        // semibold, which makes the title jump as the selection moves, and would set a heading in its
        // small group font; a heading is set in `headingFont`.
        textField = nil
        title.font = entry.isHeading ? SidebarMetrics.headingFont : .systemFont(ofSize: NSFont.systemFontSize)
        setAccessibilityLabel(entry.subtitle.isEmpty ? entry.title : "\(entry.title), \(entry.subtitle)")
        toolTip = entry.tooltip ?? (entry.detail.isEmpty ? entry.title : entry.detail)
        setAccessibilityIdentifier(entry.id)
        // The dot is shown or hidden once, in `applyState`: hiding it here and showing it again there
        // would restart a working dot's movements on every refresh.
        icon.isHidden = false; accessory.isHidden = true; settings.isHidden = true
        forkMark.isHidden = !entry.forked
        icon.layer?.cornerRadius = 0
        switch entry.role {
        case .label:
            icon.isHidden = true
            // A heading says whether its section is open; Archived also how many projects it holds, at its trailing edge.
            if entry.offersAdd {
                accessory.image = SidebarIcons.projectActionSymbol("plus")
                accessory.toolTip = entry.id == SidebarEntry.chatsID ? String(localized: "New Chat") : String(localized: "New Project")
                accessory.setAccessibilityLabel(accessory.toolTip)
            }
            if let open = entry.disclosure {
                if entry.id == SidebarEntry.archivedID {
                    // "Archived, 3": the count alone, which needs no plural.
                    setAccessibilityLabel("\(entry.title), \(entry.detail)")
                    toolTip = open ? String(localized: "Hide archived projects") : String(localized: "Show archived projects")
                } else {
                    setAccessibilityLabel(entry.title)
                    toolTip = open ? String(localized: "Hide \(entry.title)") : String(localized: "Show \(entry.title)")
                }
            }
        case .chat(let status):
            // Its bubble stands where a project's folder does, at a folder's size; the dot shows at its
            // trailing edge while the agent works or waits on the person.
            icon.image = SidebarIcons.rowSymbol(entry.symbol)
            setDot(status.session, animated: sameRow)
            let named = entry.subtitle.isEmpty ? entry.title : "\(entry.title), \(entry.subtitle)"
            setAccessibilityLabel(status.working || status.needsInput ? "\(named), \(dot.statusLabel)" : named)
        case .nav:
            icon.image = SidebarIcons.rowSymbol(entry.symbol)
            if entry.badge > 0 { setAccessibilityLabel("\(entry.title), \(entry.badge)") }
        case .project:
            icon.image = SidebarIcons.rowSymbol(entry.symbol)
            accessory.image = SidebarIcons.projectActionSymbol("newSession")
            accessory.toolTip = String(localized: "New Task")
            accessory.setAccessibilityLabel(accessory.toolTip)
        case .session(let status, _):
            // A session has no icon: its name stands under its project's, its status dot at the trailing edge.
            icon.isHidden = true
            setDot(status, animated: sameRow)
            setAccessibilityLabel("\(entry.title), \(dot.statusLabel)")
        }
        applyState()
    }

    private func setDot(_ status: SidebarSessionStatus, animated: Bool) {
        let wasHidden = dot.isHidden
        // Shown before it is given its state, so a dot that comes with it starts from the beginning.
        if showsDot { dot.isHidden = false }
        dot.set(status, animated: animated, appearing: wasHidden, leaving: !wasHidden && !showsDot)
    }

    private static let forkMarkSize: CGFloat = 12
    static let subtitleGap: CGFloat = 6
    /// The narrowest a subtitle is shown at: less is an ellipsis and a letter, which says nothing.
    static let subtitleMinimum: CGFloat = 28

    /// A row's title and subtitle in `available` points: the title first, whole when it fits and cut
    /// only when it alone does not; the subtitle takes what is left after the gap, truncating, and is
    /// dropped (zero) when less than `subtitleMinimum` is left for it.
    static func titleAndSubtitle(available: CGFloat, title: CGFloat, subtitle: CGFloat) -> (title: CGFloat, subtitle: CGFloat) {
        let titleShown = max(0, min(title, available))
        let left = available - titleShown - subtitleGap
        let subtitleShown = min(subtitle, left)
        guard subtitleShown > 0, subtitleShown >= min(subtitle, subtitleMinimum) else { return (titleShown, 0) }
        return (titleShown, subtitleShown)
    }

    /// The status dot shows only when it has something to say: an agent at work or waiting on a person, or
    /// a session's turn finished that nobody has looked at. While ⌘ is held a session's key has its place.
    private var showsDot: Bool {
        switch entry.role {
        case .chat(let status): status.working || status.needsInput
        case .session(let status, _):
            (status.needsInput || status.busy || status.done) && (shortcut.isHidden || shortcutBesideStatus)
        default: false
        }
    }

    private func applyState() {
        // A heading is in the heading grey, as its chevron and "+" are. Any other title is the system's label colour, a
        // stopped session's too: a grey name would read as disabled. The colour
        // follows the appearance and the selection by itself. Every icon in the row, a session's fork
        // included, is the sidebar's icon grey (`SidebarPalette.icon`), and its title's colour when the row is selected.
        title.textColor = entry.isHeading ? SidebarPalette.heading : .labelColor
        let iconColor = selected ? title.textColor : SidebarPalette.icon
        icon.contentTintColor = iconColor
        chevron.tint = SidebarPalette.heading
        accessory.restTint = entry.isHeading ? SidebarPalette.heading : SidebarPalette.icon
        forkMark.contentTintColor = iconColor
        switch entry.role {
        // A folder's Settings and New Task show under the pointer: this Mac's folders only, a paired
        // Mac's having nothing here to set or start.
        case .project:
            let actionable = entry.projectID != nil
            accessory.isHidden = !hovered || !actionable; settings.isHidden = !hovered || !actionable; dot.isHidden = true
        // The status dot ends the row, under the pointer too; only while ⌘ is held does the key take its
        // place. A session has no buttons: it is pinned from its menu.
        case .session:
            accessory.isHidden = true
            dot.isHidden = !showsDot && !(dot.isLeaving && (shortcut.isHidden || shortcutBesideStatus))
        case .chat:
            accessory.isHidden = true
            dot.isHidden = !showsDot && !dot.isLeaving
        // Projects and Chats offer New Project and New Chat under the pointer, at their trailing edge.
        case .label:
            accessory.isHidden = !pointed || !entry.offersAdd; dot.isHidden = true
        default: accessory.isHidden = true; dot.isHidden = true
        }
        if case .project = entry.role {} else { settings.isHidden = true }
        // A closed folder says how many sessions it holds, and gives way to its buttons under the pointer;
        // the Archived heading always says how many projects it holds.
        count.isHidden = entry.disclosure == nil ? expanded != false || !accessory.isHidden : entry.detail.isEmpty
        count.stringValue = entry.disclosure == nil ? "\(entry.children.count)" : entry.detail
        if entry.badge > 0 { count.isHidden = false; count.stringValue = "\(entry.badge)" }
        // VoiceOver hears the count whenever the folder is closed, under the pointer or not.
        if case .project = entry.role {
            setAccessibilityLabel(expanded == false ? String(localized: "\(entry.title), \(entry.children.count) sessions") : entry.title)
        }
        needsLayout = true
    }

    @objc private func accessoryPressed() {
        if entry.id == SidebarEntry.projectsID { onNewProject(); return }
        if entry.id == SidebarEntry.chatsID { onNewChat(); return }
        if let id = entry.projectID { onNewTask(id) }
    }

    @objc private func settingsPressed() {
        if let id = entry.projectID { onProjectSettings(id) }
    }

    /// Whether the folder is open; nil for a row that has nothing to open. An open folder's icon is
    /// drawn open, and a closed or empty one closed; an icon chosen for the project stays as it is.
    func setExpanded(_ expanded: Bool?) {
        let isProject = if case .project = entry.role { true } else { false }
        self.expanded = isProject ? expanded : nil
        applyState()
        if isProject { icon.image = SidebarIcons.rowSymbol(expanded == true && entry.symbol == ProjectDraft.defaultIcon ? "folderOpen" : entry.symbol) }
        // The hover buttons are hidden from VoiceOver with the pointer elsewhere, so the row offers them itself.
        var actions: [NSAccessibilityCustomAction] = []
        if let open = entry.disclosure {
            actions.append(.init(name: open ? String(localized: "Collapse") : String(localized: "Expand")) { [weak self] in
                self?.onToggleDisclosure(); return true
            })
        }
        if isProject {
            if let expanded {
                actions.append(.init(name: expanded ? String(localized: "Collapse") : String(localized: "Expand")) { [weak self] in
                    self?.onToggleExpanded(); return true
                })
            }
        }
        if isProject, entry.projectID != nil {
            actions.append(.init(name: String(localized: "Project Settings")) { [weak self] in
                guard let id = self?.entry.projectID else { return false }
                self?.onProjectSettings(id); return true
            })
            actions.append(.init(name: String(localized: "New Task")) { [weak self] in
                guard let id = self?.entry.projectID else { return false }
                self?.onNewTask(id); return true
            })
        }
        setAccessibilityCustomActions(actions.isEmpty ? nil : actions)
    }

    override func layout() {
        super.layout()
        // The source list has already inset the cell from the sidebar's edge and its selection plate.
        let height = bounds.height
        let slot = SidebarMetrics.iconSlot
        let left = SidebarMetrics.leading
        let right = bounds.width - SidebarMetrics.trailing
        func centered(_ x: CGFloat, _ size: CGFloat) -> NSRect {
            NSRect(x: x, y: ((height - size) / 2).rounded(), width: size, height: size)
        }
        switch entry.role {
        case .label:
            title.sizeToFit()
            // Low in its row, as Finder sets "Favorites": the air above parts it from the section before,
            // and it sits close to the rows it heads.
            let titleHeight = title.frame.height, titleY = (height - titleHeight - SidebarMetrics.headingBottom).rounded()
            let mid = titleY + titleHeight / 2
            // Its name starts where the rows' icons do, as Finder's section names line up with them.
            let glyph = SidebarIcons.rowSymbol("folderClosed")?.size.width ?? slot
            let titleX = (left + (slot - glyph) / 2).rounded()
            guard entry.disclosure != nil else {
                title.frame = NSRect(x: titleX, y: titleY, width: max(0, right - titleX), height: titleHeight)
                return
            }
            // Its chevron just after its name, and Archived's count at the trailing edge, as the
            // system's own disclosure follows a section's title.
            count.sizeToFit()
            let countSize = count.frame.size
            count.frame = NSRect(x: max(0, right - countSize.width), y: (mid - countSize.height / 2).rounded(),
                                 width: countSize.width, height: countSize.height)
            // A heading's "+" stands under the toolbar's New Task button, centred on it: as far from the
            // sidebar's edge, measured on the row rather than the cell the list insets.
            let plusSlot: CGFloat = 18
            let rowWidth = superview?.bounds.width ?? bounds.width
            let plusCenter = min(bounds.width - plusSlot / 2, rowWidth - SidebarMetrics.composeCenterInset - frame.minX)
            accessory.frame = NSRect(x: (plusCenter - plusSlot / 2).rounded(), y: (mid - plusSlot / 2).rounded(),
                                     width: plusSlot, height: plusSlot)
            let end = accessory.isHidden ? count.frame.minX : accessory.frame.minX
            let size: CGFloat = 12
            let titleWidth = min(title.frame.width, max(0, end - SidebarMetrics.gap - size - 4 - titleX))
            title.frame = NSRect(x: titleX, y: titleY, width: titleWidth, height: titleHeight)
            chevron.frame = NSRect(x: titleX + titleWidth + 4, y: (mid - size / 2).rounded(), width: size, height: size)
            return
        case .nav, .project, .session, .chat:
            break
        }
        let chat = if case .chat = entry.role { true } else { false }
        // A chat's name and dot are laid out as a session's.
        let session = chat || { if case .session = entry.role { true } else { false } }()
        let project = if case .project = entry.role { true } else { false }
        // One column of icons and one of names, whatever the row: a session, which has no icon, has its
        // name under its project's.
        let titleX = left + slot + SidebarMetrics.iconGap
        icon.frame = centered(left, slot)
        let accessorySlot: CGFloat = 18
        // A folder's New Task and a session's dot share a slot that ends at the cell's own edge, so the
        // dots stand in line under New Task.
        // A row's own number stands in line with the closed folders' counts.
        let slotX = (session || project || entry.badge > 0 ? bounds.width : right) - accessorySlot
        accessory.frame = centered(slotX, accessorySlot)
        // A folder's gear stands before its New Task, a little apart, so neither is clicked for the other.
        settings.frame = centered(slotX - accessorySlot - 4, accessorySlot)
        var titleRight = accessory.isHidden ? right
            : !settings.isHidden ? settings.frame.minX - SidebarMetrics.gap
            : slotX - SidebarMetrics.gap
        title.sizeToFit()
        let titleHeight = title.frame.height
        let titleY = ((height - titleHeight) / 2).rounded()
        if session {
            let font = title.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let baseline = titleY + font.ascender
            // On the letters' own middle, not the label's frame, whose descender space sets the dot
            // low: halfway between a lowercase letter's middle and a capital's, as a name is mostly
            // lowercase under a capital. Placed to the half point, which a whole-point round misses
            // by enough to see on a dot this small.
            let middle = baseline - (font.capHeight + font.xHeight) / 4
            let size = SidebarStatusDot.size
            dot.frame = NSRect(x: slotX + (accessorySlot - size) / 2, y: ((middle - size / 2) * 2).rounded() / 2,
                               width: size, height: size)
            if !dot.isHidden { titleRight = min(titleRight, dot.frame.minX - SidebarMetrics.gap) }
            // On the name's baseline, the same place on every row: ending where the slot does in the
            // dot's place, or a gap before it, whether a dot is there or not.
            shortcut.sizeToFit()
            let hint = shortcut.frame.size
            let hintAscender = shortcut.font?.ascender ?? font.ascender
            shortcut.frame = NSRect(x: (shortcutBesideStatus ? dot.frame.minX - SidebarMetrics.gap : slotX + accessorySlot) - hint.width, y: (baseline - hintAscender).rounded(),
                                    width: hint.width, height: hint.height)
            // A long name ends a gap before it.
            if !shortcut.isHidden { titleRight = min(titleRight, shortcut.frame.minX - SidebarMetrics.gap) }
        }
        var titleWidth = max(0, titleRight - titleX)
        // The mark follows the name, and a long name gives way to it rather than hide it.
        if !forkMark.isHidden {
            let size = Self.forkMarkSize, gap: CGFloat = 4
            // The text's own width, measured unbounded: the label's intrinsic size follows the frame it
            // was last given, so a name cut short once would stay cut short.
            let natural = (title.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: .greatestFiniteMagnitude, height: height)).width
                ?? title.intrinsicContentSize.width).rounded(.up)
            titleWidth = min(natural, max(0, titleWidth - size - gap))
            forkMark.frame = centered(titleX + titleWidth + gap, size)
        }
        // A subtitle follows the title on its baseline and takes only the room the title leaves:
        // the title is never cut for it, and a subtitle with too little room is not shown.
        if !subtitle.isHidden {
            subtitle.sizeToFit()
            let gap = Self.subtitleGap
            let widths = Self.titleAndSubtitle(available: titleWidth, title: title.intrinsicContentSize.width.rounded(.up),
                                               subtitle: subtitle.frame.width.rounded(.up))
            let subtitleWidth = widths.subtitle
            if subtitleWidth > 0 { titleWidth = widths.title }
            let font = title.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let baseline = titleY + font.ascender
            let subtitleY = (baseline - (subtitle.font?.ascender ?? font.ascender)).rounded()
            subtitle.frame = NSRect(x: titleX + titleWidth + gap, y: subtitleY, width: subtitleWidth, height: subtitle.frame.height)
        }
        if !count.isHidden {
            // At the end of New Task's slot, on the name's baseline; a long name ends a gap before it.
            count.sizeToFit()
            let font = title.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let size = count.frame.size
            count.frame = NSRect(x: slotX + accessorySlot - size.width,
                                 y: (titleY + font.ascender - (count.font?.ascender ?? font.ascender)).rounded(),
                                 width: size.width, height: size.height)
            titleWidth = min(titleWidth, max(0, count.frame.minX - SidebarMetrics.gap - titleX))
        }
        title.frame = NSRect(x: titleX, y: titleY, width: titleWidth, height: titleHeight)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) { super.resizeSubviews(withOldSize: oldSize); needsLayout = true }
    override var isFlipped: Bool { true }
}

/// A row's hover button, New Task or "+": invisible until the row is hovered (the cell hides it), a muted glyph
/// that darkens under the pointer — no plate of its own.
@MainActor final class SidebarAccessoryButton: NSButton {
    private var tracking: NSTrackingArea?
    private var pointed = false { didSet { contentTintColor = pointed ? SidebarPalette.text : restTint } }
    /// Its colour away from the pointer: a row's icon grey, or a heading's own grey beside its title.
    var restTint = SidebarPalette.icon { didSet { if !pointed { contentTintColor = restTint } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        title = ""
        contentTintColor = SidebarPalette.icon
        focusRingType = .none
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); tracking = area
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { pointed = true }
    override func mouseExited(with event: NSEvent) { pointed = false }
    override var isHidden: Bool { didSet { if isHidden { pointed = false } } }
}

@MainActor final class SidebarOutlineView: NSOutlineView {
    /// The sidebar's two lists: the fixed rows at the top, and the list that scrolls under them.
    static let fixedID = "workspace-sidebar-top", listID = "workspace-sidebar"
    static func find(_ id: String, in view: NSView) -> SidebarOutlineView? {
        if let outline = view as? SidebarOutlineView, outline.identifier?.rawValue == id { return outline }
        return view.subviews.lazy.compactMap { find(id, in: $0) }.first
    }

    /// The arrow keys go on from one list into the other, as they did through the one list: down
    /// past the fixed rows' last into the list's first, up past the list's first into Automation.
    override func keyDown(with event: NSEvent) {
        let down = event.keyCode == 125, up = event.keyCode == 126
        let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        let mine = identifier?.rawValue
        // From a selected row only: with none, the list's own keys pick its first or last row.
        guard plain, selectedRow >= 0, (down && mine == Self.fixedID) || (up && mine == Self.listID),
              selectable(from: selectedRow, step: down ? 1 : -1) == nil,
              let root = window?.contentView,
              let other = Self.find(down ? Self.listID : Self.fixedID, in: root),
              let row = other.selectable(from: down ? -1 : other.numberOfRows, step: down ? 1 : -1)
        else { return super.keyDown(with: event) }
        window?.makeFirstResponder(other)
        other.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        other.scrollRowToVisible(row)
    }

    /// The next row from `row` in `step`'s direction that takes a selection.
    func selectable(from row: Int, step: Int) -> Int? {
        var next = row + step
        while next >= 0 && next < numberOfRows {
            if let item = item(atRow: next), delegate?.outlineView?(self, shouldSelectItem: item) ?? true { return next }
            next += step
        }
        return nil
    }

    var contextMenu: ((CocoaSidebar.Node) -> NSMenu?)?
    var onReselect: ((CocoaSidebar.Node) -> Void)?
    /// A click that left its row selected, as opposed to a drag or the arrow keys.
    var onClick: ((CocoaSidebar.Node) -> Void)?
    var canDrag: ((CocoaSidebar.Node) -> Bool)?

    // No disclosure triangles: a project folder collapses by clicking it.
    override func frameOfOutlineCell(atRow row: Int) -> NSRect { .zero }

    // The gap style hides the pressed row as soon as the pointer moves 4pt, before it asks for a
    // pasteboard writer. For a row with none, no drag begins, so nothing ever shows the row again:
    // a click that wobbled on Automation left an empty slot. Refuse those rows up front.
    override func canDragRows(with rowIndexes: IndexSet, at mouseDownPoint: NSPoint) -> Bool {
        rowIndexes.allSatisfy { (item(atRow: $0) as? CocoaSidebar.Node).map { canDrag?($0) == true } ?? false }
            && super.canDragRows(with: rowIndexes, at: mouseDownPoint)
    }

    override func mouseDown(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil))
        let pressed = row >= 0 ? item(atRow: row) as? CocoaSidebar.Node : nil
        // A folder never takes the selection, so every click on one is a toggle.
        let reselected = row == selectedRow || pressed?.entry.projectID != nil || pressed?.entry.disclosure != nil ? pressed : nil
        super.mouseDown(with: event)
        // `super` returns once the mouse is up, which may be the end of a drag: that is a
        // reorder (or an abandoned one), not a click, and must not collapse the folder.
        guard let pressed, let released = window?.mouseLocationOutsideOfEventStream else { return }
        let travel = hypot(released.x - event.locationInWindow.x, released.y - event.locationInWindow.y)
        if let reselected, event.clickCount == 1, travel < 4 { onReselect?(reselected) }
        if Self.chooses(row: row, selectedRow: selectedRow, clickCount: event.clickCount,
                        flags: event.modifierFlags, travel: travel) { onClick?(pressed) }
    }

    /// Whether a finished press chose its row: one click that left the row selected and moved
    /// under 4pt. A drag is a reorder, a control-click opened the row's menu, and a double-click's
    /// second press has already been counted by its first.
    static func chooses(row: Int, selectedRow: Int, clickCount: Int, flags: NSEvent.ModifierFlags, travel: CGFloat) -> Bool {
        row >= 0 && row == selectedRow && clickCount == 1 && !flags.contains(.control) && travel < 4
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, let node = item(atRow: row) as? CocoaSidebar.Node else { return nil }
        return contextMenu?(node)
    }

    // MARK: Hover

    // One row, the one under the pointer, shows its hover buttons, and the list says which. Rows
    // tracking the pointer each for themselves could each keep theirs: AppKit tells a row
    // nothing when it moves out from under a still pointer (a reload, a folder sliding open or
    // shut, a scroll), nor of an edge crossed while a menu or a drag held the events. So the list
    // follows the pointer over all of it, and settles it again when rows move under it.
    private var pointerTracking: NSTrackingArea?
    override func updateTrackingAreas() {
        // Made once: `.inVisibleRect` follows the list's visible part by itself.
        if pointerTracking == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(area); pointerTracking = area
        }
        super.updateTrackingAreas()
    }
    // The pointer's own events: delivered to this window, so it is the one under the pointer.
    // This area's are the list's alone; passed up, every move would reach the views around it.
    override func mouseEntered(with event: NSEvent) {
        guard event.trackingArea === pointerTracking else { return super.mouseEntered(with: event) }
        pointed(by: event)
    }
    override func mouseMoved(with event: NSEvent) { pointed(by: event) }
    override func mouseExited(with event: NSEvent) {
        guard event.trackingArea === pointerTracking else { return super.mouseExited(with: event) }
        syncHover(pointedRow: -1)
    }
    private func pointed(by event: NSEvent) { syncHover(pointedRow: row(at: convert(event.locationInWindow, from: nil))) }

    /// The row under the pointer when no event says where it is: -1 when the pointer is off the
    /// list, or over another window (a menu fading out, a drag's image, another app).
    var pointedRow: Int {
        guard let window else { return -1 }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard visibleRect.contains(point),
              NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber else { return -1 }
        return row(at: point)
    }
    /// Shows the hover buttons of the row under the pointer and no other's, for rows that moved under a still pointer.
    func syncHover() { syncHover(pointedRow: pointedRow) }
    func syncHover(pointedRow: Int) {
        enumerateAvailableRowViews { view, row in (view as? SidebarRowView)?.setPointed(row == pointedRow) }
    }

    private var scrollObserver: (any NSObjectProtocol)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        scrollObserver = nil
        guard window != nil, let clip = enclosingScrollView?.contentView else { return }
        clip.postsBoundsChangedNotifications = true
        scrollObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncHover() }
        }
    }
    // While a closed menu or an ended drag's image is still on screen it is the window under the
    // pointer, so this hides the hover buttons, and the pointer's next move brings them back.
    override func didCloseMenu(_ menu: NSMenu, with event: NSEvent?) {
        super.didCloseMenu(menu, with: event)
        syncHover()
    }
    override func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        super.draggingSession(session, endedAt: screenPoint, operation: operation)
        syncHover()
    }
}

/// GitHub avatars for the Dashboard's review tiles and the menu-bar tray: a frozen data URI when
/// one is given, else github.com/<login>.png fetched once and kept for the process. A finished
/// fetch posts `loaded` so those surfaces swap the octicon for the face.
@MainActor enum SidebarAvatars {
    static let loaded = Notification.Name("SidebarAvatars.loaded")
    private static var images: [String: NSImage] = [:]
    private static var pending: Set<String> = []
    private static var failures: [String: Date] = [:]

    static func image(login: String?, frozen: String?) -> NSImage? {
        if let frozen, !frozen.isEmpty {
            if let hit = images[frozen] { return hit }
            if let comma = frozen.firstIndex(of: ","), frozen.hasPrefix("data:"),
               let data = Data(base64Encoded: String(frozen[frozen.index(after: comma)...])), let image = NSImage(data: data) {
                images[frozen] = image
                return image
            }
        }
        guard let login, !login.isEmpty else { return nil }
        if let hit = images[login] { return hit }
        // A failed fetch may retry after a minute — not on every row refresh (a busy edge
        // reconfigures the row), and not never (a transient error must not stick for the process).
        if let failed = failures[login], Date().timeIntervalSince(failed) < 60 { return nil }
        guard let encoded = login.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              // 80px: sharp for the sidebar's 20pt rows and the dashboard's 30pt faces on Retina.
              let url = URL(string: "https://github.com/\(encoded).png?size=80"),
              pending.insert(login).inserted else { return nil }
        Task {
            defer { pending.remove(login) }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200, let image = NSImage(data: data) else {
                failures[login] = Date()
                return
            }
            failures[login] = nil
            images[login] = image
            NotificationCenter.default.post(name: loaded, object: nil)
        }
        return nil
    }
}

/// A section heading's chevron: pointing right while the section is closed, turned down while it is
/// open, and turning between the two as a click opens or closes it, as Finder's sidebar does.
@MainActor final class SidebarChevron: NSView {
    /// Degrees turned clockwise from pointing right: 90 is open.
    @objc dynamic var angle: CGFloat = 0 { didSet { needsDisplay = true } }
    var tint: NSColor = .secondaryLabelColor { didSet { if oldValue != tint { needsDisplay = true } } }
    override class func defaultAnimation(forKey key: NSAnimatablePropertyKey) -> Any? {
        key == "angle" ? CABasicAnimation() : super.defaultAnimation(forKey: key)
    }

    func set(open: Bool, animated: Bool) {
        let target: CGFloat = open ? 90 : 0
        guard animated else { angle = target; return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().angle = target
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let configuration = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
            .applying(.init(paletteColors: [tint]))
        guard let image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration), let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        context.translateBy(x: bounds.midX, y: bounds.midY)
        // Clockwise on screen, whichever way the view is flipped.
        context.rotate(by: (isFlipped ? 1 : -1) * angle * .pi / 180)
        let size = image.size
        image.draw(in: NSRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        context.restoreGState()
    }
}
