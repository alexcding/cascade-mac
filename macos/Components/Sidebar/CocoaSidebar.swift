import AppKit

// The outline owns row reuse, keyboard navigation, selection, and menus. The column only supplies
// snapshots and receives semantic selection/actions. The look is the system's: a source list
// over the sidebar material, with its selection, its section headers and its label colours.
// What is ours sits inside that: no disclosure triangles (a click on a project folder collapses
// or expands it, and never selects it; it shows selected while its page, or the New Task its row
// opened, is on screen), sessions nested under their project, a folder's icon drawn open while open and its hover Settings and New Task, and the session status dot.
@MainActor struct CocoaSidebar {
    let entries: [SidebarEntry]
    let selection: SidebarDestination
    /// How Projects lists them, what its menu may leave out, and a choice made there.
    var list = SidebarListOptions()
    var listProjects: [Project] = []
    /// The same of each paired Mac's section, by the Mac's id, which a choice made there comes with.
    var remoteLists: [String: SidebarRemoteList] = [:]
    var onList: (SidebarListOptions, String?) -> Void = { _, _ in }
    /// The agent each session is recorded with, whatever runs in its terminal now: its menu offers
    /// Fork, and Continue in each other agent. None for a session of no agent.
    var agentCLIs: [String: String] = [:]
    /// The second line of each session's and chat's row, by `SidebarEntry.previewKey`.
    var previews: [String: SidebarPreview] = [:]
    /// Shown in place of each session's dot while ⌘ alone is held, then gone once it is let go.
    var sessionShortcuts: [String: String] = [:]
    /// Shows them without ⌘ held, while voice control listens: the number is a name to say.
    var keepsSessionShortcuts = false
    let onSelect: (SidebarDestination) -> Void
    /// A heading clicked: its section shown or hidden, by the heading's id.
    var onToggleSection: (String) -> Void = { _ in }
    /// The Projects heading's hover New Project, or a paired Mac's, with the Mac's id.
    var onNewProject: (String?) -> Void = { _ in }
    /// The Chats folder's hover New Chat.
    var onNewChat: () -> Void = {}
    /// A project row's hover New Task, at the trailing edge.
    var onNewTask: (String) -> Void = { _ in }
    var onNewRemoteTask: (String, RemoteNewTask) -> Void = { _, _ in }
    var onMoveProject: (String, String?) -> Void = { _, _ in }
    var onMoveSession: (String, String?) -> Void = { _, _ in }
    /// A pinned row dropped before another, or last, both by `SidebarEntry.pinKey`.
    var onMovePinned: (String, String?) -> Void = { _, _ in }
    /// Pins or unpins a row, by its `pinKey`.
    var onTogglePin: (String) -> Void = { _ in }
    var onRemoveSession: (String) -> Void = { _ in }
    var onRenameSession: (String, String) -> Void = { _, _ in }
    /// The Rename prompt's Generate: a name for the session by its agent's CLI, or nil where none
    /// can be asked (a paired Mac's session).
    var onSuggestSessionName: ((String) async throws -> String)?
    var onForkSession: (String) -> Void = { _ in }
    /// A session moved to another agent, by its CLI.
    var onContinueSession: (String, String) -> Void = { _, _ in }
    /// Where a session may be handed over to, asked as its menu opens; and one confirmed: session, Mac, project.
    var handoverTargets: (String) -> [HandoverTarget] = { _ in [] }
    var onHandOver: (String, String, String) -> Void = { _, _, _ in }
    /// A paired Mac's folder's Project Settings…, by its row's id.
    var onRemoteProjectSettings: (String) -> Void = { _ in }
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
    /// The column fades the scrolling list's top edge while rows are hidden above it.
    var onScrolled: (Bool) -> Void = { _ in }
    static let dragType = NSPasteboard.PasteboardType("com.cascade.sidebar-row")

    fileprivate func makeList(_ coordinator: Coordinator) -> NSScrollView {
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
        outline.dataSource = coordinator
        outline.delegate = coordinator
        outline.registerForDraggedTypes([CocoaSidebar.dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.draggingDestinationFeedbackStyle = .gap
        outline.contextMenu = { [weak coordinator] item in coordinator?.menu(for: item) }
        outline.onReselect = { [weak coordinator] item in coordinator?.reselected(item) }
        outline.onClick = { [weak coordinator] item in coordinator?.clicked(item) }
        outline.canDrag = { [weak coordinator] item in coordinator?.canDrag(item) ?? false }
        let scroll = fixed ? SidebarFixedScrollView() : NSScrollView()
        scroll.contentView = fixed ? SidebarFixedClipView() : SidebarListClipView()
        SidebarList.setUp(scroll, table: outline)
        if let scroll = scroll as? SidebarFixedScrollView {
            scroll.hasVerticalScroller = false
            scroll.verticalScrollElasticity = .none
            scroll.contentInsets = NSEdgeInsets()
            scroll.watchRows()
        } else {
            coordinator.watchScrolling(scroll)
        }
        coordinator.outline = outline
        coordinator.update(self)
        return scroll
    }

    /// What a Hand Over menu item stands for.
    @MainActor final class HandOverChoice: NSObject {
        let node: Node, session: String, target: HandoverTarget, project: RemoteProject
        init(node: Node, session: String, target: HandoverTarget, project: RemoteProject) {
            self.node = node; self.session = session; self.target = target; self.project = project
        }
    }

    @MainActor final class Node: NSObject {
        var entry: SidebarEntry
        var children: [Node] = []
        init(_ entry: SidebarEntry) { self.entry = entry }
    }

    /// Works the outline for as long as it stands (`SidebarRows`).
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
        private var selectedPinned = false
        private var collapsed: Set<String>
        private let preferences: UserDefaults
        private var flagsMonitor: Any?
        private var resignObserver: NSObjectProtocol?
        private var scrollObserver: NSObjectProtocol?
        private var scrolled = false
        /// Moves the rows' times on.
        private var clock: Timer?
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

        /// Each minute's worth of the rows' times, drawn only while the window can be seen.
        private func startClock() {
            guard clock == nil, !parent.fixed else { return }
            let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let outline = self.outline, outline.window?.occlusionState.contains(.visible) == true else { return }
                    outline.enumerateAvailableRowViews { row, _ in
                        (row.numberOfColumns > 0 ? row.view(atColumn: 0) as? SidebarCellView : nil)?.showAge()
                    }
                }
            }
            timer.tolerance = 5
            RunLoop.main.add(timer, forMode: .common)
            clock = timer
        }

        func stopShortcutHints() {
            clock?.invalidate()
            clock = nil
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
                    let now = clip.bounds.minY > ((clip as? SidebarListClipView)?.top ?? 0) + 0.5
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
            let hints = shownShortcuts, previews = parent.previews
            parent = value
            defer {
                if hints != shownShortcuts { refreshVisibleCells() } else { refreshPreviews(from: previews) }
                (outline?.enclosingScrollView?.contentView as? SidebarListClipView)?.settle()
            }
            guard let outline else { return }
            updating = true
            defer { updating = false }
            if snapshot != value.entries {
                if Self.shape(snapshot) == Self.shape(value.entries) {
                    // Same rows, new state (a busy edge, a title): update in place, so the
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
                    // Rows that come or go, a choice in Projects' menu, or an order that follows the agents, move to their places;
                    // a drop is in its own already.
                    let moving = listed != value.list || value.list.sort != .manual || value.list.projectsByActivity || Self.places(snapshot) != Self.places(value.entries)
                    let before = moving ? rowsOnScreen() : [:]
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
                    if !before.isEmpty { move(from: before) }
                }
            }
            listed = value.list
            // A project's row shows selected while its page, or the New Task it opened, is on screen;
            // a click on it still only collapses or expands it.
            let placed = selectedPlacement.flatMap { nodes[$0] }
            let selected = placed?.entry.destination == value.selection
                ? placed : roots.flatMap(flatten).first { $0.entry.destination == value.selection }
            guard let selected else { outline.deselectAll(nil); return }
            // Unpinned, it goes back to a folder that may be closed.
            let changedPlacement = selectedPlacement != selected.entry.id || selectedPinned != selected.entry.pinned
            selectedPlacement = selected.entry.id
            selectedPinned = selected.entry.pinned
            if changedSelection || changedPlacement {
                // A new child may not be known to the outline while its
                // folder is collapsed. Use the snapshot's parent map to reveal it.
                if let folder = homes[ObjectIdentifier(selected)] { outline.expandItem(folder) }
            }
            let row = outline.row(forItem: selected)
            if row >= 0 {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                if changedSelection || changedPlacement { outline.scrollRowToVisible(row) }
            } else { outline.deselectAll(nil) }
        }

        private struct Shape: Equatable { let id: String; let twoLines: Bool; let children: [Shape] }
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
            if removing {
                fold {
                    roots[run].forEach(forget)
                    roots.removeSubrange(run)
                    outline.removeItems(at: IndexSet(integersIn: run), inParent: nil, withAnimation: [])
                }
            } else {
                roots.insert(contentsOf: new[run].map(make), at: run.lowerBound)
                outline.insertItems(at: IndexSet(integersIn: run), inParent: nil, withAnimation: [])
                for node in roots[run] where !node.children.isEmpty && !collapsed.contains(Self.collapseKey(node.entry)) {
                    outline.expandItem(node)
                }
                slideIn(from: outline.row(forItem: roots[run.lowerBound]),
                        to: run.upperBound < roots.count ? outline.row(forItem: roots[run.upperBound]) : outline.numberOfRows)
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

        /// A folder's rows as it opens: they slide out from under it, as AppKit moves them, and fade in meanwhile.
        /// At once when the system asks for reduced motion.
        private func unfold(_ change: () -> Void) {
            leaving?.removeFromSuperview()
            let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            NSAnimationContext.runAnimationGroup { context in
                context.duration = still ? 0 : Self.slideTime
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                change()
            }
            guard !still, let outline else { return }
            // AppKit clips the moving rows in a view of their own; the others stay the list's.
            for moving in outline.subviews where !(moving is NSTableRowView) {
                for case let row as NSTableRowView in moving.subviews { Self.animate(row, "opacity", from: 0, to: 1) }
            }
        }
        /// A folder's or a section's rows as it closes: they slide back up under it and fade. Pictures of them do,
        /// since AppKit's own animation puts the rows in a view with no height, where their text is gone at once.
        private func fold(_ change: () -> Void) {
            leaving?.removeFromSuperview()
            let before = rowsOnScreen()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                change()
            }
            if !before.isEmpty { move(from: before, folding: true) }
        }
        /// The pictures of the rows last folded away, while they slide.
        private weak var leaving: NSView?
        /// A section's rows as it opens, in place already with its folders open, which AppKit would not slide
        /// as one: they fade in coming down a little, and the rows after them move down from where they were.
        private func slideIn(from first: Int, to end: Int) {
            guard let outline, first >= 0, end > first, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let height = outline.rect(ofRow: end - 1).maxY - outline.rect(ofRow: first).minY
            let visible = outline.rows(in: outline.visibleRect)
            for index in max(first, visible.location)..<max(first, visible.location, NSMaxRange(visible)) {
                guard let row = outline.rowView(atRow: index, makeIfNecessary: true) else { continue }
                if index < end { Self.animate(row, "opacity", from: 0, to: 1) }
                Self.animate(row, "transform.translation.y", from: index < end ? -12 : -height, to: 0)
            }
        }
        /// The options the rows on screen were listed by.
        private lazy var listed = parent.list
        /// Where each row stands in the list's view, by id, with a picture of one that is on screen.
        private func rowsOnScreen() -> [String: (y: CGFloat, picture: NSImageView?)] {
            guard let outline, outline.window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
                  let top = outline.enclosingScrollView?.contentView.bounds.minY else { return [:] }
            let visible = outline.rows(in: outline.visibleRect)
            var rows: [String: (y: CGFloat, picture: NSImageView?)] = [:]
            for index in 0..<outline.numberOfRows {
                guard let node = outline.item(atRow: index) as? Node else { continue }
                var picture: NSImageView?
                if visible.contains(index), let row = outline.rowView(atRow: index, makeIfNecessary: false),
                   let bitmap = row.bitmapImageRepForCachingDisplay(in: row.bounds) {
                    let cell = row.numberOfColumns > 0 ? row.view(atColumn: 0) as? SidebarCellView : nil
                    cell?.blendsTitle = true
                    row.cacheDisplay(in: row.bounds, to: bitmap)
                    cell?.blendsTitle = false
                    let image = NSImage(size: row.bounds.size)
                    image.addRepresentation(bitmap)
                    picture = NSImageView(frame: row.frame)
                    picture?.image = image
                    picture?.setAccessibilityElement(false)
                }
                rows[node.entry.id] = (outline.rect(ofRow: index).minY - top, picture)
            }
            return rows
        }
        /// The rows changed at once: each slides from where it was, and a new one fades in. Pictures of those that are
        /// gone fade out where they stood or, `folding`, slide up under the row that was over them.
        private func move(from before: [String: (y: CGFloat, picture: NSImageView?)], folding: Bool = false) {
            guard let outline, let clip = outline.enclosingScrollView?.contentView else { return }
            outline.layoutSubtreeIfNeeded()
            let top = clip.bounds.minY
            let visible = outline.rows(in: outline.visibleRect)
            for index in visible.location..<NSMaxRange(visible) {
                guard let node = outline.item(atRow: index) as? Node, let row = outline.rowView(atRow: index, makeIfNecessary: true) else { continue }
                if let was = before[node.entry.id] {
                    let by = was.y - (outline.rect(ofRow: index).minY - top)
                    if by != 0 { Self.animate(row, "transform.translation.y", from: by, to: 0) }
                } else { Self.animate(row, "opacity", from: 0, to: 1) }
            }
            let rows = (0..<outline.numberOfRows).compactMap { index in (outline.item(atRow: index) as? Node).map { (id: $0.entry.id, index: index) } }
            let stayed = Set(rows.map(\.id))
            let pictures = before.compactMap { id, row in stayed.contains(id) ? nil : row.picture.map { (y: row.y, view: $0) } }
            guard let start = pictures.map(\.y).min() else { return }
            let height = (pictures.map { $0.y + $0.view.frame.height }.max() ?? 0) - start
            // Under the same row, which moves itself when a list scrolled to its end gets shorter.
            let over = rows.compactMap { row in before[row.id].map { (y: $0.y, index: row.index) } }.filter { $0.y < start }.max { $0.y < $1.y }
            let shift = folding ? over.map { outline.rect(ofRow: $0.index).minY - top - $0.y } ?? 0 : 0
            let box = SidebarLeavingRows(frame: NSRect(x: 0, y: start + shift + top, width: outline.bounds.width, height: height))
            for (y, picture) in pictures {
                picture.setFrameOrigin(NSPoint(x: picture.frame.minX, y: y - start))
                box.addSubview(picture)
            }
            outline.addSubview(box, positioned: .below, relativeTo: nil)
            leaving = box
            if folding {
                if shift != 0 { Self.animate(box, "transform.translation.y", from: -shift, to: 0) }
                Self.animate(box, "bounds.size.height", from: height, to: 0)
            }
            for (_, picture) in pictures {
                if folding { Self.animate(picture, "transform.translation.y", from: 0, to: -height) }
                Self.animate(picture, "opacity", from: 1, to: 0)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.slideTime) { box.removeFromSuperview() }
        }
        private static func animate(_ row: NSView, _ path: String, from: CGFloat, to: CGFloat) {
            row.wantsLayer = true // one just made has no layer yet
            let animation = CABasicAnimation(keyPath: path)
            animation.fromValue = from
            animation.toValue = to
            animation.duration = slideTime
            // Held at its end until whoever added it is done: a row's end is where it stands, a picture's is gone.
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = !(row is SidebarLeavingRows || row.superview is SidebarLeavingRows)
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            row.layer?.add(animation, forKey: "slide " + path)
        }
        private static let slideTime: TimeInterval = 0.25

        private static func shape(_ entries: [SidebarEntry]) -> [Shape] {
            entries.map { Shape(id: $0.id, twoLines: $0.twoLines, children: shape($0.children)) }
        }

        /// The rows listed, and which of them are pinned: a drop changes neither.
        private static func places(_ entries: [SidebarEntry]) -> Set<String> {
            Set(entries.flatMap(\.descendants).map { $0.pinned ? "pinned " + $0.id : $0.id })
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
        /// stood further off the row above it than Projects did from Automation.
        func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool { false }

        // Drag to reorder, always among siblings: a project within Projects, a session within its own project,
        // only where the order is the person's (`SidebarListOptions`); a pinned row within Pinned, whose order always is. The pasteboard carries the row's placement id.
        private enum Drag: Equatable { case project, session, pinned }
        private func drag(for node: Node) -> Drag? {
            if node.entry.pinned { return .pinned }
            return switch node.entry.destination {
            case .project: parent.list.projectsByActivity ? nil : .project
            // One listed without its folder stays put.
            case .session: home(of: node) != nil && parent.list.sort == .manual ? .session : nil
            default: nil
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
                  let moving = kind == .pinned ? drop.dragged.entry.pinKey : id(drop.dragged) else { return false }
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
            case .pinned: parent.onMovePinned(moving, drop.before?.entry.pinKey)
            }
            return true
        }
        func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
            guard let node = item as? Node else { return SidebarMetrics.rowHeight }
            let entry = node.entry
            // The first heading has the divider's point over it already.
            return entry.isHeading ? SidebarMetrics.labelHeight - (node === roots.first ? 1 : 0)
                : entry.twoLines ? SidebarMetrics.twoLineHeight : entry.role == .nav ? SidebarMetrics.rowHeight : SidebarMetrics.listHeight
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

        private func showListMenu(on peer: String?, under button: NSView) {
            listMenu(on: peer).popUp(positioning: nil, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY + 4 : -4), in: button)
        }
        /// Projects' menu, or a paired Mac's section's.
        func listMenu(on peer: String?) -> NSMenu {
            let remote = peer.map { parent.remoteLists[$0] ?? .init() }
            return SidebarListMenu(remote?.options ?? parent.list) { [weak self] in self?.parent.onList($0, peer) }
                .menu(projects: remote?.projects.map { ($0.id, $0.name) } ?? parent.listProjects.map { ($0.id, $0.name) })
        }

        /// Reconfigures the row's cell.
        private func configureCell(atRow row: Int, node: Node) {
            guard let outline, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView else { return }
            configure(cell, node: node, row: row)
        }

        private func configure(_ cell: SidebarCellView, node: Node, row: Int) {
            guard let outline else { return }
            cell.onNewTask = { [weak self] id in self?.parent.onNewTask(id) }
            cell.onNewRemoteTask = { [weak self, weak node] in if let node { self?.newRemoteTask(in: node) } }
            cell.onProjectSettings = { [weak self] id in self?.parent.onSelect(.project(id)) }
            cell.onToggleExpanded = { [weak self, weak node] in if let node { self?.reselected(node) } }
            cell.onToggleDisclosure = { [weak self, id = node.entry.id] in self?.parent.onToggleSection(id) }
            cell.onNewProject = { [weak self, peer = node.entry.remotePeer] in self?.parent.onNewProject(peer) }
            cell.onNewChat = { [weak self] in self?.parent.onNewChat() }
            cell.onListMenu = { [weak self, peer = node.entry.remotePeer] button in self?.showListMenu(on: peer, under: button) }
            cell.nested = outline.parent(forItem: node) != nil
            cell.configure(node.entry, shortcut: node.entry.sessionID.flatMap { shownShortcuts[$0] }, keepsDot: !holdingCommand,
                           preview: node.entry.previewKey.flatMap { parent.previews[$0] })
            cell.setExpanded(node.children.isEmpty ? nil : outline.isItemExpanded(node))
            if row >= 0, let rowView = outline.rowView(atRow: row, makeIfNecessary: false) as? SidebarRowView {
                rowView.hoverable = node.entry.hoverable
                cell.hovered = rowView.hovered
            }
            // From where the pointer is, not the row view, which a fresh cell may not have yet: a
            // heading re-made under a still pointer shows its buttons and chevron at once.
            // Asked only of a heading: where the pointer is costs a window-server call.
            cell.pointed = node.entry.isHeading && row >= 0 && (outline as? SidebarOutlineView)?.pointedRow == row
        }

        /// The keys beside the sessions now: with ⌘ held, or while voice control listens.
        private var shownShortcuts: [String: String] { holdingCommand || parent.keepsSessionShortcuts ? parent.sessionShortcuts : [:] }

        private func refreshVisibleCells() { refreshVisibleCells { _ in true } }
        private func refreshVisibleCells(where changed: (SidebarEntry) -> Bool) {
            guard let outline else { return }
            outline.enumerateAvailableRowViews { _, row in
                guard let node = outline.item(atRow: row) as? Node, changed(node.entry) else { return }
                configureCell(atRow: row, node: node)
            }
        }
        /// The rows whose second line changed, alone.
        private func refreshPreviews(from old: [String: SidebarPreview]) {
            startClock()
            guard old != parent.previews else { return }
            refreshVisibleCells { $0.previewKey.map { old[$0] != parent.previews[$0] } ?? false }
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let outline, let node = outline.item(atRow: outline.selectedRow) as? Node,
                  let destination = node.entry.destination else { return }
            selectedPlacement = node.entry.id
            selectedPinned = node.entry.pinned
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
            guard let outline, node.entry.folds, !node.children.isEmpty else { return }
            let opening = !outline.isItemExpanded(node)
            if opening { unfold { outline.animator().expandItem(node) } } else { fold { outline.collapseItem(node) } }
        }

        func outlineViewItemDidCollapse(_ notification: Notification) { expansionChanged(notification, collapsed: true) }
        func outlineViewItemDidExpand(_ notification: Notification) { expansionChanged(notification, collapsed: false) }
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
            func pin() {
                if node.entry.pinKey != nil { add(node.entry.pinned ? "Unpin" : "Pin", action: #selector(togglePin(_:))) }
            }
            // A session of this Mac's, to each paired Mac that has a project of its repository: one item per project.
            func handOver(_ id: String) {
                let targets = parent.handoverTargets(id).filter { !$0.projects.isEmpty }
                guard !targets.isEmpty else { return }
                menu.addItem(.separator())
                for target in targets {
                    let item = NSMenuItem(title: String(localized: "Hand Over to \(target.macName)"), action: nil, keyEquivalent: "")
                    let projects = NSMenu()
                    for project in target.projects {
                        let choice = NSMenuItem(title: project.name, action: #selector(handOverSession(_:)), keyEquivalent: "")
                        choice.target = self
                        choice.representedObject = HandOverChoice(node: node, session: id, target: target, project: project)
                        projects.addItem(choice)
                    }
                    item.submenu = projects
                    menu.addItem(item)
                }
            }
            func agentActions(_ cli: String) {
                menu.addItem(.separator())
                add("Fork", action: #selector(forkSession(_:)))
                for driver in AgentDrivers.all where driver.cli != cli {
                    add(String(localized: "Continue in \(driver.shortName)"), action: #selector(continueSession(_:)))
                    menu.items.last?.identifier = NSUserInterfaceItemIdentifier(driver.cli)
                }
            }
            // A paired Mac's folder, which opens nothing.
            if node.entry.isRemoteProject {
                add("New Task…", action: #selector(newRemoteTask(_:)))
                add("Project Settings…", action: #selector(remoteProjectSettings(_:)))
                pin()
                return menu
            }
            guard let destination = node.entry.destination else { return nil }
            // A paired Mac's chat opens read-only: only its pin is this Mac's.
            if case .remoteChat = destination { pin(); return menu }
            // A paired Mac's session: what its own menu there does, done there; its pin is this Mac's.
            if case .remoteSession = destination {
                if case .session(let status) = node.entry.role, !status.live, !status.busy {
                    add("Reattach", action: #selector(reattachSession(_:)))
                }
                pin()
                add("Rename…", action: #selector(renameSession(_:)))
                add("Remove…", action: #selector(removeSession(_:)))
                if let cli = node.entry.remoteAgentCLI { agentActions(cli) }
                return menu
            }
            // A folder's hover gear and New Task, for the keyboard and for anyone who opens its menu instead.
            if case .project = destination {
                add("Project Settings", action: #selector(projectSettings(_:)))
                add("New Task", action: #selector(newTask(_:)))
                pin()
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
                if case .session(let status) = node.entry.role, !status.live, !status.busy {
                    add("Reattach", action: #selector(reattachSession(_:)))
                }
                pin()
                add("Rename…", action: #selector(renameSession(_:)))
                add("Remove…", action: #selector(removeSession(_:)))
                if let cli = parent.agentCLIs[id] { agentActions(cli) }
                handOver(id)
            }
            if case .chat = destination {
                menu.addItem(.separator())
                pin()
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

        @objc private func renameSession(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.sessionKey else { return }
            let suggest = id.hasPrefix("remote-") ? nil : parent.onSuggestSessionName.map { suggest in { try await suggest(id) } }
            SessionRenamePrompt.show(name: node.entry.title, over: outline?.window, suggest: suggest) { [weak self] name in
                self?.parent.onRenameSession(id, name)
            }
        }
        /// No prompt: the fork is named after this session with the next number, and opens at once.
        @objc private func forkSession(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.sessionKey else { return }
            parent.onForkSession(id)
        }
        @objc private func continueSession(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, let id = node.entry.sessionKey, let cli = sender.identifier?.rawValue else { return }
            parent.onContinueSession(id, cli)
        }
        /// Asks first: the agent here stops, and the work goes on there.
        @objc private func handOverSession(_ sender: NSMenuItem) {
            guard let choice = sender.representedObject as? HandOverChoice else { return }
            let alert = NSAlert()
            alert.window.setAccessibilityIdentifier("hand-over-dialog")
            alert.messageText = String(localized: "Hand “\(choice.node.entry.title)” over to \(choice.target.macName)?")
            alert.informativeText = String(localized: "Its branch and uncommitted changes go to a new session in \(choice.project.name) on \(choice.target.macName), whose agent is told what was said here. The agent here stops; the session here stays until you remove it.")
            alert.addButton(withTitle: String(localized: "Hand Over"))
            alert.addButton(withTitle: String(localized: "Cancel"))
            let answer = { [weak self] (response: NSApplication.ModalResponse) in
                guard response == .alertFirstButtonReturn else { return }
                self?.parent.onHandOver(choice.session, choice.target.peer, choice.project.id)
            }
            if let window = outline?.window { alert.beginSheetModal(for: window, completionHandler: answer) }
            else { answer(alert.runModal()) }
        }
        @objc private func remoteProjectSettings(_ sender: NSMenuItem) {
            guard let node = sender.representedObject as? Node, node.entry.isRemoteProject else { return }
            parent.onRemoteProjectSettings(node.entry.id)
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
            if let node = sender.representedObject as? Node { newRemoteTask(in: node) }
        }
        private func newRemoteTask(in node: Node) {
            guard node.entry.isRemoteProject else { return }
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

        @objc private func togglePin(_ sender: NSMenuItem) {
            guard let key = (sender.representedObject as? Node)?.entry.pinKey else { return }
            parent.onTogglePin(key)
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

/// One of the sidebar's lists on screen: the outline in its scroll view, kept as it is told.
@MainActor final class SidebarRows {
    let scroll: NSScrollView
    private let coordinator: CocoaSidebar.Coordinator

    init(_ value: CocoaSidebar) {
        coordinator = CocoaSidebar.Coordinator(parent: value)
        scroll = value.makeList(coordinator)
    }
    func update(_ value: CocoaSidebar) { coordinator.update(value) }
    isolated deinit { coordinator.stopShortcutHints() }
}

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
    static let text = dynamic(0x16181d, 0xe8e8e8)      // --text
    static let text2 = dynamic(SidebarStatusStyle.neutral.light, SidebarStatusStyle.neutral.dark)     // --text-2
    /// A section's name, a folder's name and icon, the buttons in both, and a session's time, so
    /// the sessions' names are what is read. Cindy's muted list grey (black at 44%, white at 40%) as it falls on
    /// the sidebar, solid and no system colour: AppKit blends text in one of those with the sidebar's
    /// material and not a button's glyph, so the two would not match.
    static let quiet = dynamic(0x8c8c8c, 0x7f7f7f)
    /// A section's name with its chevron and buttons; a folder's name, icon and buttons.
    static let heading = dynamic(0x9298a3, 0x6e6e6e), icon = dynamic(0x7a808b, 0xb4b8bf)
    /// An idle or stopped session's dot. Its row hides it, so this shows nowhere: a session's coming to life
    /// takes its agent's colour at once.
    static let idle = dynamic(0xc0c4cb, 0x7b7e86)
    static let success = dynamic(0x16a34a, 0x4ade80)
    static let warn = dynamic(0xd97706, 0xfbbf24)
    /// A session whose turn finished unseen: emerald, deeper on a light sidebar, where a small dot would fade.
    static let done = dynamic(SidebarStatusStyle.done.light, SidebarStatusStyle.done.dark)
    /// A session waiting on a person: a strong yellow, which no one takes for Claude's orange beside
    /// it; a shade deeper on a light sidebar, where full yellow fades into the white.
    static let waiting = dynamic(SidebarStatusStyle.waiting.light, SidebarStatusStyle.waiting.dark)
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

/// Pictures of rows the list no longer has, clipped to the room they leave (`CocoaSidebar.Coordinator.move`).
final class SidebarLeavingRows: NSView {
    override var isFlipped: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); clipsToBounds = true }
    required init?(coder: NSCoder) { fatalError() }
}

/// The scrolling list's clip, whose top is its first row: the air a source list leaves over that is never
/// shown, so its first heading stands as far off the fixed rows wherever the list has been.
final class SidebarListClipView: NSClipView {
    var top: CGFloat {
        guard let table = documentView as? NSTableView, table.numberOfRows > 0 else { return 0 }
        return table.rect(ofRow: 0).minY
    }
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        bounds.origin.y = max(bounds.origin.y, top)
        return bounds
    }
    /// Past the air at once: nothing asks a list that has not scrolled where it may stand.
    func settle() { if bounds.minY < top { setBoundsOrigin(NSPoint(x: bounds.minX, y: top)) } }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); settle() }
    override func viewFrameChanged(_ notification: Notification) { super.viewFrameChanged(notification); settle() }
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
    static let rowHeight: CGFloat = 32       // a menu row's: Finder's Recents and Shared, a medium source list's own
    static let listHeight: CGFloat = 32      // a folder's, and a session's or chat's of one line: a source list's own
    static let twoLineHeight: CGFloat = 50   // the same row with what it is at added under its name: `lineGap` and a line more
    static let lineOpacity: CGFloat = 0.45, askingOpacity: CGFloat = 0.85 // the second line's
    static let lineSize: CGFloat = 12        // the second line's, as Cindy's: `lineFont`, regular for a question
    static let lineGap: CGFloat = 3          // between the two, each label's own leading apart
    static let labelHeight: CGFloat = 34     // a section header, at `headingFont`, with Finder's air above it
    static let headingMiddle: CGFloat = 11   // its middle over its row's bottom edge
    /// The toolbar's New Task button's centre from the sidebar's trailing edge, where the Projects heading's New Project stands.
    static let composeCenterInset: CGFloat = 25
    static let nameSize: CGFloat = 14        // a menu row's name
    static let folderSize: CGFloat = 13      // a folder's name
    static let threadSize: CGFloat = 13      // a session's or a chat's name
    nonisolated(unsafe) static let headingFont = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .medium)
    nonisolated(unsafe) static let lineFont = between(lineSize)
    nonisolated(unsafe) static let navigationFont = between(13)
    nonisolated(unsafe) static let accountFont = between(nameSize)
    /// A little lighter than regular, which only the font's own weight axis gives: `NSFont.Weight` rounds
    /// to one or the other. Light is 274 on it, regular 400.
    private static func between(_ size: CGFloat) -> NSFont {
        let regular = NSFont.systemFont(ofSize: size), weightAxis = 0x77676874 // "wght"
        return NSFont(descriptor: regular.fontDescriptor.addingAttributes([.variation: [weightAxis: 370]]), size: size) ?? regular
    }
    static let iconSlot: CGFloat = 24        // a row's leading icon
    static let symbolSize: CGFloat = 17      // a row symbol's point size: a glyph a little under what the list drew at 14
    static let glyphSide: CGFloat = 14       // a row glyph covers this square's area
    static let glyphMaxWidth: CGFloat = 15   // and is no wider than this, so a flat glyph does not stretch past the others
    static let folderScale: CGFloat = 1      // a folder's icon to a menu row's
    static let leading: CGFloat = 2          // cell edge to the icon slot
    static let gap: CGFloat = 6              // title to accessory
    static let iconGap: CGFloat = 3          // icon slot to title: the glyph sits inside its slot, so less reads as close
    static let trailing: CGFloat = 4         // accessory to the cell edge
    static let radius: CGFloat = 8
}

// MARK: - Views

/// A session's status, a small sign ending the row: while it works, an arc going round a faint ring in the
/// agent's own colour (Claude's orange, Codex's purple); a solid dot, yellow while it waits on a person and
/// green when a turn finished that nobody has looked at. A row with nothing to say, its session idle or
/// stopped, hides it (`SidebarCellView.showsDot`). Only the arc moves, and it holds still when the system
/// asks for reduced motion.
@MainActor final class SidebarStatusDot: NSView {
    enum State: Equatable {
        case stopped, idle, done, needsInput
        case working(cli: String?)
    }
    /// Its slot, and the sign in it: a dot is solid, so it is drawn smaller than the ring to look its size.
    static let size = SidebarStatusStyle.slot, drawn = SidebarStatusStyle.ring
    private static let dot = SidebarStatusStyle.dot, line = SidebarStatusStyle.line
    /// The dot or the ring, and the arc that goes round on the ring.
    private let circle = CAShapeLayer(), arc = CAShapeLayer()
    private(set) var state: State?
    /// The system's Reduce Motion setting; a test answers it for itself.
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion } { didSet { animate() } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        for shape in [circle, arc] {
            shape.bounds = CGRect(x: 0, y: 0, width: Self.drawn, height: Self.drawn)
            shape.lineWidth = Self.line
            layer?.addSublayer(shape)
        }
        arc.fillColor = nil
        arc.lineCap = .round
        let path = CGMutablePath(), middle = Self.drawn / 2
        path.addArc(center: CGPoint(x: middle, y: middle), radius: middle - Self.line / 2, startAngle: .pi / 2, endAngle: 0, clockwise: true)
        arc.path = path
        // Reduce Motion turned on or off while a session works takes effect at once.
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(displayOptionsChanged),
                                                          name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var isWorking: Bool { if case .working = state { true } else { false } }

    func set(_ status: SidebarSessionStatus) {
        let next: State = status.needsInput ? .needsInput : status.busy ? .working(cli: status.cli)
            : status.done ? .done : status.live ? .idle : .stopped
        guard next != state else { return }
        state = next
        paint()
        animate()
    }

    private static let spinKey = "spin"
    /// Whether the arc is going round.
    var isSpinning: Bool { arc.animation(forKey: Self.spinKey) != nil }
    /// Starts or stops the arc: only while the sign is in a window and shown, and Reduce Motion is off. A
    /// layer's animation does not survive the view leaving its window, so it is started again on the way back in.
    private func animate() {
        guard isWorking, window != nil, !isHiddenOrHasHiddenAncestor, !reducesMotion() else {
            arc.removeAnimation(forKey: Self.spinKey)
            return
        }
        guard !isSpinning else { return }
        let spin = CABasicAnimation(keyPath: "transform.rotation.z")
        spin.fromValue = 0
        spin.toValue = -2 * CGFloat.pi // clockwise
        spin.duration = SidebarStatusStyle.revolution
        spin.repeatCount = .infinity
        arc.add(spin, forKey: Self.spinKey)
    }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); animate() }
    override func viewDidHide() { super.viewDidHide(); animate() }
    override func viewDidUnhide() { super.viewDidUnhide(); animate() }
    @objc private func displayOptionsChanged() { animate() }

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
    private func paint() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var tint = CGColor.clear
        effectiveAppearance.performAsCurrentDrawingAppearance { tint = color.cgColor }
        let inset = isWorking ? Self.line / 2 : (Self.drawn - Self.dot) / 2
        circle.path = CGPath(ellipseIn: circle.bounds.insetBy(dx: inset, dy: inset), transform: nil)
        circle.fillColor = isWorking ? nil : tint
        circle.strokeColor = isWorking ? tint.copy(alpha: SidebarStatusStyle.trackOpacity) : nil
        arc.strokeColor = tint
        arc.isHidden = !isWorking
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
        // On whole pixels, or a side of a half point blurs its edges.
        let middle = CGRect(x: bounds.midX - Self.drawn / 2, y: bounds.midY - Self.drawn / 2, width: Self.drawn, height: Self.drawn)
        let origin = window == nil ? middle.origin : backingAlignedRect(middle, options: .alignAllEdgesNearest).origin
        for shape in [circle, arc] {
            shape.contentsScale = window?.backingScaleFactor ?? 2
            shape.position = CGPoint(x: origin.x + Self.drawn / 2, y: origin.y + Self.drawn / 2)
        }
        CATransaction.commit()
    }
}

/// The row draws its selection, and tracks the pointer for the cell's hover buttons alone.
@MainActor final class SidebarRowView: NSTableRowView {
    /// Rows that react to the pointer: anything selectable. Headings never do.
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
    /// Under the pointer, hoverable or not: a heading is not, but shows its buttons.
    private(set) var pointed = false {
        didSet { if oldValue != pointed { (numberOfColumns > 0 ? view(atColumn: 0) as? SidebarCellView : nil)?.pointed = pointed } }
    }

    override func prepareForReuse() { super.prepareForReuse(); hovered = false; pointed = false }
}

/// A row's icon, blended with the sidebar's material as its title is, or not: AppKit blends text in the system's
/// label colour and not in a solid one (`SidebarPalette.quiet`).
final class SidebarRowIcon: NSImageView {
    var blends = false { didSet { if oldValue != blends { needsDisplay = true } } }
    override var allowsVibrancy: Bool { blends }
}

@MainActor final class SidebarCellView: NSTableCellView {
    var onNewTask: (String) -> Void = { _ in }
    /// The same button on a paired Mac's project.
    var onNewRemoteTask: () -> Void = {}
    /// A project row's hover gear: the project's Settings.
    var onProjectSettings: (String) -> Void = { _ in }
    /// Opens or closes the folder, as a click on it does.
    var onToggleExpanded: () -> Void = {}
    /// Opens or closes a heading's section, as a click on it does.
    var onToggleDisclosure: () -> Void = {}
    /// The Projects heading's New Project, or a paired Mac's.
    var onNewProject: () -> Void = {}
    /// The Chats folder's New Chat.
    var onNewChat: () -> Void = {}
    /// The same heading's menu button, for its menu to hang under.
    var onListMenu: (NSView) -> Void = { _ in }
    var hovered = false { didSet { if oldValue != hovered { applyState() } } }
    /// Under the pointer, whether or not the row is `hoverable`: what shows a heading's buttons and chevron.
    var pointed = false { didSet { if oldValue != pointed { applyState() } } }
    /// A heading's or a folder's disclosure chevron, shown under the pointer: turned rather than swapped as it opens and closes.
    private let chevron = SidebarChevron()
    /// Told by its row, and read off a row it is put into.
    var selected = false { didSet { if oldValue != selected { applyState() } } }

    /// The row's leading icon. Not the cell's `imageView`: the source list restyles that one, at its own
    /// point size and in its own grey whatever its tint, so the icon would match neither the cell's size nor its title.
    let icon = SidebarRowIcon()
    /// A row's own number (`SidebarEntry.badge`), at its trailing edge: how many Pull Requests lists.
    private let count = NSTextField(labelWithString: "")
    private let dot = SidebarStatusDot()
    /// The session's key: in its dot's place while ⌘ is held, in its time's while voice control listens.
    private let shortcut = NSTextField(labelWithString: "")
    /// In a folder, a project's or the chats', so set in under its name.
    var nested = false { didSet { if oldValue != nested { needsLayout = true } } }
    /// The key stands where the dot would, which hides.
    private var keyReplacesDot = false
    /// The second line of a session's or chat's row, and how long ago that was, ending the first; the time alone in a row of one.
    private let line = NSTextField(labelWithString: "")
    private let age = NSTextField(labelWithString: "")
    private var preview: SidebarPreview?
    /// Whether the folder is open, as `setExpanded` was last told; nil for a row with nothing to open.
    private var expanded: Bool?
    /// The folder the chevron was last turned for, and how.
    private var folded: (id: String, open: Bool)?
    private let title = NSTextField(labelWithString: "")
    /// After a chat's title: its project, or its folder, in the secondary label colour.
    private let subtitle = NSTextField(labelWithString: "")
    /// After a forked session's name.
    private let forkMark = NSImageView()
    private let accessory = SidebarAccessoryButton()
    /// A folder's gear, before its New Task under the pointer: the project's Settings. The Projects heading's menu, before its New Project.
    private let settings = SidebarAccessoryButton()
    private var entry = SidebarEntry(id: "", title: "", symbol: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title.lineBreakMode = .byTruncatingTail
        title.cell?.truncatesLastVisibleLine = true
        title.maximumNumberOfLines = 1
        shortcut.font = .monospacedDigitSystemFont(ofSize: SidebarMetrics.lineSize, weight: .regular)
        shortcut.textColor = SidebarPalette.quiet
        shortcut.alignment = .right
        count.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        count.textColor = SidebarPalette.quiet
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
        subtitle.textColor = SidebarPalette.quiet
        subtitle.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        line.lineBreakMode = .byTruncatingTail
        line.maximumNumberOfLines = 1
        line.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        age.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        age.textColor = SidebarPalette.quiet
        // Told as the cell's value (`configure`), not as text of its own: a row is known by the texts in it, to
        // voice control too, which is not to be told what an agent said.
        for label in [line, age] { label.setAccessibilityElement(false); label.cell?.setAccessibilityElement(false) }
        age.alignment = .right
        [icon, dot, title, subtitle, line, age, forkMark, accessory, settings, shortcut, count, chevron].forEach(addSubview)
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
        let hover = [accessory, settings, chevron], wasHidden = hover.map(\.isHidden)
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

    /// The time as it is now, laid out again only when it reads differently.
    func showAge() {
        let shown = preview?.age() ?? ""
        guard age.stringValue != shown else { return }
        age.stringValue = shown
        needsLayout = true
    }

    /// `keepsDot`: the key takes the time's place rather than the dot's, as while voice control listens, or the dots
    /// would be gone for as long as it does.
    func configure(_ entry: SidebarEntry, shortcut hint: String? = nil, keepsDot: Bool = false, preview: SidebarPreview? = nil) {
        // The same heading opened or closed turns its chevron; a cell given another row sets it.
        let turned = entry.id == self.entry.id && entry.disclosure != nil && self.entry.disclosure != nil
            && entry.disclosure != self.entry.disclosure
        self.entry = entry
        chevron.isHidden = true // shown under the pointer, in `applyState`
        if let open = entry.disclosure { chevron.set(open: open, animated: turned) }
        expanded = nil
        shortcut.stringValue = hint ?? ""
        shortcut.isHidden = hint == nil || !entry.isThread
        keyReplacesDot = !shortcut.isHidden && !keepsDot
        self.preview = entry.isThread ? preview : nil
        line.isHidden = !entry.twoLines
        line.stringValue = self.preview?.text ?? ""
        line.font = self.preview?.asks == true ? .systemFont(ofSize: SidebarMetrics.lineSize) : SidebarMetrics.lineFont
        // Its name's own colour, or its dot's yellow while it waits on a person, faded: no colour of its own.
        line.textColor = self.preview?.asks == true ? SidebarPalette.waiting : .labelColor
        line.alphaValue = self.preview?.asks == true ? SidebarMetrics.askingOpacity : SidebarMetrics.lineOpacity
        showAge()
        // The second line is a value, not part of the name a person or voice control knows the row by.
        setAccessibilityValue(self.preview?.text)
        title.stringValue = entry.title
        subtitle.stringValue = entry.subtitle
        subtitle.isHidden = entry.subtitle.isEmpty
        // Every label is the cell's own to style. On macOS 27 the table turns a selected row's label
        // semibold, which makes the title jump as the selection moves, and would set a heading in its
        // small group font; a heading is set in `headingFont`.
        textField = nil
        title.font = switch entry.role {
        case .label: SidebarMetrics.headingFont
        case .nav: SidebarMetrics.navigationFont
        case .project: .systemFont(ofSize: SidebarMetrics.folderSize)
        case .session, .chat: .systemFont(ofSize: SidebarMetrics.threadSize)
        }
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
            if entry.offersAdd {
                accessory.image = SidebarIcons.projectActionSymbol("folderClosed")
                accessory.toolTip = String(localized: "New Project")
                accessory.setAccessibilityLabel(accessory.toolTip)
                settings.image = SidebarIcons.projectActionSymbol("slider.horizontal.3")
                settings.toolTip = String(localized: "Sort and Filter")
                settings.setAccessibilityLabel(settings.toolTip)
            }
            if let open = entry.disclosure {
                setAccessibilityLabel(entry.title)
                toolTip = open ? String(localized: "Hide \(entry.title)") : String(localized: "Show \(entry.title)")
            }
        case .chat(let status):
            icon.isHidden = true
            dot.set(status.session)
            let named = entry.subtitle.isEmpty ? entry.title : "\(entry.title), \(entry.subtitle)"
            setAccessibilityLabel(status.working || status.needsInput ? "\(named), \(dot.statusLabel)" : named)
        case .nav:
            icon.image = SidebarIcons.rowSymbol(entry.symbol)
            if entry.badge > 0 { setAccessibilityLabel("\(entry.title), \(entry.badge)") }
        case .project:
            icon.image = SidebarIcons.folderSymbol(entry.symbol)
            accessory.image = SidebarIcons.projectActionSymbol("newSession")
            accessory.toolTip = entry.id == SidebarEntry.chatsID ? String(localized: "New Chat") : String(localized: "New Task")
            accessory.setAccessibilityLabel(accessory.toolTip)
        case .session(let status):
            // A session has no icon; its status dot stands at the trailing edge.
            icon.isHidden = true
            dot.set(status)
            setAccessibilityLabel("\(entry.subtitle.isEmpty ? entry.title : "\(entry.title), \(entry.subtitle)"), \(dot.statusLabel)")
        }
        applyState()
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
    /// a session's turn finished that nobody has looked at.
    private var showsDot: Bool {
        switch entry.role {
        case .chat(let status): status.working || status.needsInput
        case .session(let status): status.needsInput || status.busy || status.done
        default: false
        }
    }

    private func applyState() {
        // A heading is in the heading grey, as its chevron and buttons are, and a folder in the icon grey, name, icon
        // and buttons. Any other title is the system's label colour, a stopped session's too: a grey name would read
        // as disabled. The colour follows the appearance by itself. An icon is its title's colour, but a session's
        // fork mark, which is the icon grey. A selected row is in the label colour, its icons too.
        let folder = if case .project = entry.role { true } else { false }
        let quiet = entry.isHeading ? SidebarPalette.heading : SidebarPalette.icon
        title.textColor = entry.isHeading || folder && !selected ? quiet : .labelColor
        let iconColor = selected || entry.role == .nav ? title.textColor : quiet
        icon.blends = iconColor == .labelColor
        icon.contentTintColor = iconColor
        chevron.tint = quiet
        accessory.restTint = quiet
        settings.restTint = entry.filtering ? .controlAccentColor : quiet
        forkMark.contentTintColor = selected ? .labelColor : quiet
        switch entry.role {
        // A folder's Settings and New Task show under the pointer. A paired Mac's project has New Task alone, its
        // settings being that Mac's; the chats' has no Settings, and starts a chat, which a paired Mac's does not.
        case .project:
            accessory.isHidden = !hovered || !entry.starts; settings.isHidden = !hovered || entry.projectID == nil; dot.isHidden = true
            // With a chevron after its name, as Projects has, when it has something to open.
            chevron.isHidden = !hovered || expanded == nil
        // The status dot ends the row, under the pointer too. A session has no buttons.
        case .session, .chat:
            accessory.isHidden = true
            dot.isHidden = !showsDot || keyReplacesDot
        // Projects, and a paired Mac's section, offers its menu and New Project under the pointer, at its trailing edge. The menu's button
        // is in the accent colour while its filters may leave some out.
        case .label:
            accessory.isHidden = !pointed || !entry.offersAdd; dot.isHidden = true
            settings.isHidden = accessory.isHidden
            // Any heading that opens and closes has its chevron under the pointer.
            chevron.isHidden = !pointed || entry.disclosure == nil
        default: accessory.isHidden = true; dot.isHidden = true
        }
        if !folder && !entry.isHeading { settings.isHidden = true }
        // The time gives way to a key that leaves the dot its place. In a row of one line, with the one place for
        // all three, it is there when neither the dot nor a key is.
        age.isHidden = entry.twoLines ? !shortcut.isHidden && !keyReplacesDot : !entry.isThread || showsDot || !shortcut.isHidden
        count.isHidden = entry.badge == 0
        count.stringValue = "\(entry.badge)"
        // Only VoiceOver is told how many sessions a closed folder holds: to the eye its icon says it is closed.
        if case .project = entry.role {
            let name = entry.subtitle.isEmpty ? entry.title : "\(entry.title), \(entry.subtitle)"
            setAccessibilityLabel(expanded != false ? name : entry.id == SidebarEntry.chatsID ? "\(name), \(entry.children.count)"
                                  : String(localized: "\(name), \(entry.children.count) sessions"))
        }
        needsLayout = true
    }

    @objc private func accessoryPressed() {
        if entry.offersAdd { onNewProject(); return }
        if entry.id == SidebarEntry.chatsID { onNewChat(); return }
        startTask()
    }
    private func startTask() {
        if let id = entry.projectID { onNewTask(id) } else if entry.isRemoteProject { onNewRemoteTask() }
    }

    @objc private func settingsPressed() {
        if entry.offersAdd { onListMenu(settings); return }
        if let id = entry.projectID { onProjectSettings(id) }
    }

    /// For a picture of the row: the sidebar's material softens a name in the system's label colour, and a picture
    /// has none, so the name is drawn as faint as it looks.
    var blendsTitle = false {
        didSet {
            guard title.textColor == .labelColor else { return }
            let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            title.alphaValue = !blendsTitle ? 1 : dark ? 0.92 : 0.75
        }
    }

    /// Whether the folder is open; nil for a row that has nothing to open. An open folder's icon is
    /// drawn open, and a closed or empty one closed; an icon chosen for the project stays as it is.
    func setExpanded(_ expanded: Bool?) {
        let isProject = if case .project = entry.role { true } else { false }
        self.expanded = isProject ? expanded : nil
        // The same folder opened or closed turns its chevron; told again as it is, one that is turning goes on.
        if isProject, let expanded, folded?.id != entry.id || folded?.open != expanded {
            chevron.set(open: expanded, animated: folded?.id == entry.id)
            folded = (entry.id, expanded)
        }
        applyState()
        if isProject { icon.image = SidebarIcons.folderSymbol(expanded == true && entry.symbol == ProjectDraft.defaultIcon ? "folderOpen" : entry.symbol) }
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
        }
        if isProject, entry.projectID != nil || entry.isRemoteProject {
            actions.append(.init(name: String(localized: "New Task")) { [weak self] in self?.startTask(); return true })
        }
        if entry.offersAdd {
            actions.append(.init(name: String(localized: "New Project")) { [weak self] in self?.onNewProject(); return true })
            actions.append(.init(name: String(localized: "Sort and Filter")) { [weak self] in
                guard let self else { return false }
                onListMenu(self); return true
            })
        }
        if entry.id == SidebarEntry.chatsID {
            actions.append(.init(name: String(localized: "New Chat")) { [weak self] in self?.onNewChat(); return true })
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
            let titleHeight = title.frame.height, titleY = (height - SidebarMetrics.headingMiddle - titleHeight / 2).rounded()
            let mid = titleY + titleHeight / 2
            // Its name starts where the rows' icons do, as Finder's section names line up with them.
            let titleX = glyphX
            guard entry.disclosure != nil else {
                title.frame = NSRect(x: titleX, y: titleY, width: max(0, right - titleX), height: titleHeight)
                return
            }
            // Its chevron just after its name, as the system's own disclosure follows a section's title.
            // The Projects heading's New Project stands under the toolbar's New Task button, centred on it: as far from the
            // sidebar's edge, measured on the row rather than the cell the list insets.
            let addSlot: CGFloat = 18
            let rowWidth = superview?.bounds.width ?? bounds.width
            let addCenter = min(bounds.width - addSlot / 2, rowWidth - SidebarMetrics.composeCenterInset - frame.minX)
            accessory.frame = NSRect(x: (addCenter - addSlot / 2).rounded(), y: (mid - addSlot / 2).rounded(),
                                     width: addSlot, height: addSlot)
            settings.frame = accessory.frame.offsetBy(dx: -addSlot - 4, dy: 0)
            let end = !settings.isHidden ? settings.frame.minX : accessory.isHidden ? right : accessory.frame.minX
            let size = SidebarChevron.size, gap = SidebarChevron.gap
            let titleWidth = min(title.frame.width, max(0, end - SidebarMetrics.gap - size - gap - titleX))
            title.frame = NSRect(x: titleX, y: titleY, width: titleWidth, height: titleHeight)
            chevron.frame = NSRect(x: titleX + titleWidth + gap, y: (mid - size / 2).rounded(), width: size, height: size)
            return
        case .session, .chat:
            // It has no icon: its name is under its folder's, or where an icon would be when it is listed without one.
            layoutThread(titleX: nested ? left + slot + SidebarMetrics.iconGap : glyphX, slotX: bounds.width - 18, slot: 18)
            return
        case .nav, .project:
            break
        }
        let project = if case .project = entry.role { true } else { false }
        // One column of icons and one of names, whatever the row.
        let titleX = left + slot + SidebarMetrics.iconGap
        icon.frame = centered(left, slot)
        let accessorySlot: CGFloat = 18
        // A folder's New Task has the slot a session's dot has, ending at the cell's own edge, so the dots stand in
        // line under it.
        let slotX = (project || entry.badge > 0 ? bounds.width : right) - accessorySlot
        accessory.frame = centered(slotX, accessorySlot)
        // A folder's gear stands before its New Task, a little apart, so neither is clicked for the other.
        settings.frame = centered(slotX - accessorySlot - 4, accessorySlot)
        let titleRight = accessory.isHidden ? right
            : !settings.isHidden ? settings.frame.minX - SidebarMetrics.gap
            : slotX - SidebarMetrics.gap
        title.sizeToFit()
        let titleHeight = title.frame.height
        var titleY = ((height - titleHeight) / 2).rounded()
        if case .nav = entry.role, let font = title.font {
            // Its capitals' middle on the row's, not the label's, whose descender space sets the name low; and its
            // icon's glyph there too, which its image holds half a point high.
            titleY = (height / 2 + font.capHeight / 2 - font.ascender.rounded(.up)).rounded()
            icon.frame = backingAlignedRect(icon.frame.offsetBy(dx: 0, dy: 0.5), options: .alignAllEdgesNearest)
        }
        var titleWidth = max(0, titleRight - titleX)
        if !count.isHidden {
            // At the row's trailing edge, on the name's baseline; a long name ends a gap before it.
            count.sizeToFit()
            let font = title.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let size = count.frame.size
            count.frame = NSRect(x: slotX + accessorySlot - size.width,
                                 y: (titleY + font.ascender - (count.font?.ascender ?? font.ascender)).rounded(),
                                 width: size.width, height: size.height)
            titleWidth = min(titleWidth, max(0, count.frame.minX - SidebarMetrics.gap - titleX))
        }
        if project, !chevron.isHidden || !subtitle.isHidden {
            // Just after the name, and the paired Mac's of a pinned folder, on its lowercase letters' middle; a long name gives way to it.
            let size = SidebarChevron.size, gap = SidebarChevron.gap, font = title.font ?? .systemFont(ofSize: NSFont.systemFontSize)
            let room = max(0, titleWidth - (chevron.isHidden ? 0 : size + gap))
            titleWidth = min(naturalTitleWidth, room)
            var end = titleX + titleWidth
            if !subtitle.isHidden {
                subtitle.sizeToFit()
                let widths = Self.titleAndSubtitle(available: room, title: naturalTitleWidth, subtitle: subtitle.frame.width.rounded(.up))
                subtitle.frame = NSRect(x: end + Self.subtitleGap, y: (titleY + font.ascender - (subtitle.font?.ascender ?? font.ascender)).rounded(),
                                        width: widths.subtitle, height: subtitle.frame.height)
                if widths.subtitle > 0 { end = subtitle.frame.maxX }
            }
            chevron.frame = NSRect(x: end + gap, y: (titleY + font.ascender - font.xHeight / 2 - size / 2).rounded(), width: size, height: size)
        }
        title.frame = NSRect(x: titleX, y: titleY, width: titleWidth, height: titleHeight)
    }

    /// The text's own width, measured unbounded: the label's intrinsic size follows the frame it
    /// was last given, so a name cut short once would stay cut short.
    private var naturalTitleWidth: CGFloat {
        (title.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: bounds.height)).width
            ?? title.intrinsicContentSize.width).rounded(.up)
    }

    /// Where a section's name starts, and a session's listed without a folder, so their letters meet the edge of the rows' icons: a
    /// label's letters begin 2 points into it.
    private var glyphX: CGFloat {
        let slot = SidebarMetrics.iconSlot, glyph = SidebarIcons.folderSymbol("folderClosed")?.size.width ?? slot
        return (SidebarMetrics.leading + (slot - glyph) / 2).rounded() - 2
    }

    /// A session's or chat's row: its name and how long ago, then what it is at and its status dot; or, in one
    /// line, its name and its dot, or how long ago with no dot to show.
    /// `slotX` is where the dot's slot starts, the one a folder's New Task has.
    private func layoutThread(titleX: CGFloat, slotX: CGFloat, slot: CGFloat) {
        [title, line, age, shortcut].forEach { $0.sizeToFit() }
        let titleHeight = title.frame.height, lineHeight = line.frame.height
        let under = entry.twoLines ? SidebarMetrics.lineGap + lineHeight : 0
        let titleY = ((bounds.height - titleHeight - under) / 2).rounded(), lineY = titleY + titleHeight + SidebarMetrics.lineGap
        let font = title.font ?? .systemFont(ofSize: NSFont.systemFontSize), small = line.font ?? font
        let baseline = titleY + font.ascender
        // The dot, on its line's letters' own middle, to the half point, which a whole-point round misses by enough to see.
        let size = SidebarStatusDot.size, dotX = slotX + (slot - size) / 2
        let letters = entry.twoLines ? small : font, letterBase = entry.twoLines ? lineY + small.ascender : baseline
        let middle = letterBase - (letters.capHeight + letters.xHeight) / 4
        dot.frame = NSRect(x: dotX, y: ((middle - size / 2) * 2).rounded() / 2, width: size, height: size)
        // The time, and the key, in the dot's place or the time's, end where the dot's circle does, each label's own
        // side bearing past it; in one line, before a dot that shows.
        let circle = dotX + (size + SidebarStatusDot.drawn) / 2
        let edge = !entry.twoLines && !dot.isHidden ? dotX : circle + 2
        let keyBelow = entry.twoLines && keyReplacesDot
        for label in [age, shortcut] {
            label.frame = NSRect(x: edge - label.frame.width, y: ((label === shortcut && keyBelow ? letterBase : baseline) - (label.font?.ascender ?? font.ascender)).rounded(),
                                 width: label.frame.width, height: label.frame.height)
        }
        let end = !shortcut.isHidden && !keyBelow ? shortcut.frame.minX : age.isHidden || age.stringValue.isEmpty ? edge : age.frame.minX
        var width = max(0, end - SidebarMetrics.gap - titleX)
        let mark = Self.forkMarkSize, markGap: CGFloat = 4, marked = forkMark.isHidden ? 0 : mark + markGap
        width = max(0, width - marked)
        if !subtitle.isHidden {
            subtitle.sizeToFit()
            let widths = Self.titleAndSubtitle(available: width, title: naturalTitleWidth, subtitle: subtitle.frame.width.rounded(.up))
            if widths.subtitle > 0 { width = widths.title }
            subtitle.frame = NSRect(x: titleX + width + marked + Self.subtitleGap, y: (baseline - (subtitle.font?.ascender ?? font.ascender)).rounded(),
                                    width: widths.subtitle, height: subtitle.frame.height)
        }
        if !forkMark.isHidden {
            width = min(naturalTitleWidth, width)
            forkMark.frame = NSRect(x: titleX + width + markGap, y: (titleY + (titleHeight - mark) / 2).rounded(), width: mark, height: mark)
        }
        title.frame = NSRect(x: titleX, y: titleY, width: width, height: titleHeight)
        // The words end at one place whether the dot is there or not, so they do not move as it comes; a key is wider.
        let lineEnd = keyBelow ? min(dotX, shortcut.frame.minX) : dotX
        line.frame = NSRect(x: titleX, y: lineY, width: max(0, lineEnd - SidebarMetrics.gap - titleX), height: lineHeight)
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) { super.resizeSubviews(withOldSize: oldSize); needsLayout = true }
    override var isFlipped: Bool { true }
}

/// A row's hover button, New Task or New Project: invisible until the row is hovered (the cell hides it), a quiet
/// glyph that darkens under the pointer, with no plate of its own.
@MainActor final class SidebarAccessoryButton: NSButton {
    private var tracking: NSTrackingArea?
    private var pointed = false { didSet { contentTintColor = pointed ? SidebarPalette.text : restTint } }
    /// Its colour away from the pointer.
    var restTint = SidebarPalette.quiet { didSet { if !pointed { contentTintColor = restTint } } }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        bezelStyle = .regularSquare
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        title = ""
        contentTintColor = SidebarPalette.quiet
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
        let reselected = row == selectedRow || pressed?.entry.folds == true || pressed?.entry.disclosure != nil ? pressed : nil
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

/// A section heading's or a folder's chevron: pointing right while it is closed, turned down while it is
/// open, and turning between the two as a click opens or closes it, as Finder's sidebar does.
@MainActor final class SidebarChevron: NSView {
    /// Its side, and how far it stands after the name.
    static let size: CGFloat = 12, gap: CGFloat = 4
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
