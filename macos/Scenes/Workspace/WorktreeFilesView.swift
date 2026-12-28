import AppKit

/// The worktree's files beside a file or the Files tab, under a field that narrows them: the same
/// panel as the diff's changed files (`FileTreePanel`). Folders start closed, but for the ones
/// down to the shown file, which is the list's selection. Choosing a file opens it.
@MainActor final class WorktreeFilesSource: FileTreeSource {
    private let model: WorktreeFilesViewModel
    /// The shown file, worktree-relative, if it is in this worktree.
    private let shown: () -> String?

    init(_ model: WorktreeFilesViewModel, shown: @escaping () -> String?) { self.model = model; self.shown = shown }

    var query: String { get { model.query } set { model.query = newValue } }
    var expansion: FileTreeExpansion { get { model.expansion } set { model.expansion = newValue } }
    var items: [FileTreeItem] { FileTreeItem.list(model.nodes) }
    var selection: String? { shown() }
    var revealed: String? { shown() }
    var status: FileTreeStatus {
        switch model.phase {
        case .idle where model.files.isEmpty, .loading where model.files.isEmpty: .loading
        case .failed: .failed(String(localized: "Couldn't list this worktree's files."), retry: model.reload)
        default: .ready
        }
    }
    var footer: String? {
        if model.limited { return String(localized: "Showing the first \(WorktreeFilesViewModel.matchLimit) matches") }
        return model.truncated ? String(localized: "This worktree has more files than are listed") : nil
    }
    let empty = String(localized: "No files in this worktree")
    let name = String(localized: "Files"), identifier = "worktree-files"
    func submit() { FileTreeNode.firstFile(model.nodes).map(model.open) }
    func choose(_ id: String) { model.open(id) }
}

/// A breadcrumb's folder card, as ChatGPT's: the folder holding `entry` — the worktree for its root
/// crumb — as a tree on a raised card, `entry` and the folders down to the shown file open and the
/// entry marked. Its own rows, not a list's: a chevron and a name, a grey fill under the pointer.
/// Choosing a file opens it and closes the card.
final class WorktreeFolderCard: NSView, NSTableViewDataSource, NSTableViewDelegate {
    static let width: CGFloat = 340
    private static let rowHeight: CGFloat = 30, maxHeight: CGFloat = 288

    private let model: WorktreeFilesViewModel
    private let entry: String, selected: String?
    private let dismiss: () -> Void
    private var opened: Set<String> = []
    private var rows: [(node: WorktreeFileNode, depth: Int)] = []
    private let face = PaintedView(.windowBackgroundColor)
    private let scroll = NSScrollView(), table = NSTableView()
    private let message = NSTextField(labelWithString: "")
    private var observing: Observing?
    /// Called as its height changes with its rows.
    var resized: () -> Void = {}
    private(set) var height: CGFloat = 0

    /// `entry` is "" for the worktree, `Scenes/` for a folder, or a file's path.
    init(model: WorktreeFilesViewModel, root: String?, entry: String, selected: String?, dismiss: @escaping () -> Void) {
        self.model = model
        self.entry = entry
        self.selected = selected
        self.dismiss = dismiss
        super.init(frame: .zero)
        wantsLayer = true
        layer?.shadowColor = .black
        layer?.shadowOpacity = 0.12
        layer?.shadowRadius = 16
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        face.radius = 14
        face.layer?.cornerCurve = .continuous
        face.layer?.masksToBounds = true
        face.border = Theme.palette.border.nsColor
        table.addTableColumn(NSTableColumn(identifier: .init("row")))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.rowHeight = Self.rowHeight
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 4, left: 0, bottom: 4, right: 0)
        message.textColor = Theme.palette.textTertiary.nsColor
        message.font = .preferredFont(forTextStyle: .callout)
        [scroll, message].forEach(face.addSubview)
        face.fill(self)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("folder-menu")
        // The entry and every folder down to the shown file start open.
        var path = ""
        for part in (selected ?? entry).split(separator: "/").dropLast() { path += part + "/"; opened.insert(path) }
        if entry.hasSuffix("/") { opened.insert(entry) }
        model.show(root: root)
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    /// The folder the entry is in; the worktree's own crumb lists the worktree.
    private var folder: String {
        guard !entry.isEmpty else { return "" }
        let trimmed = entry.hasSuffix("/") ? String(entry.dropLast()) : entry
        let parent = (trimmed as NSString).deletingLastPathComponent
        return parent.isEmpty ? "" : parent + "/"
    }

    private var nodes: [WorktreeFileNode] {
        func find(_ nodes: [WorktreeFileNode]) -> [WorktreeFileNode]? {
            for node in nodes {
                if node.id == folder { return node.children ?? [] }
                if let children = node.children, folder.hasPrefix(node.id), let found = find(children) { return found }
            }
            return nil
        }
        return folder.isEmpty ? model.fullTree : find(model.fullTree) ?? []
    }

    /// The rows on show, each with its depth: a folder's children follow it while it is open.
    private func rows(_ nodes: [WorktreeFileNode], depth: Int = 0) -> [(node: WorktreeFileNode, depth: Int)] {
        nodes.flatMap { node -> [(node: WorktreeFileNode, depth: Int)] in
            [(node, depth)] + ((opened.contains(node.id) ? node.children : nil).map { rows($0, depth: depth + 1) } ?? [])
        }
    }

    private func update() {
        rows = []
        switch model.phase {
        case .idle where model.files.isEmpty, .loading where model.files.isEmpty: message.stringValue = String(localized: "Loading…")
        case .failed: message.stringValue = String(localized: "Couldn't load folder contents")
        default:
            rows = rows(nodes)
            message.stringValue = rows.isEmpty ? String(localized: "This folder is empty") : ""
        }
        table.reloadData()
        message.isHidden = !rows.isEmpty
        scroll.isHidden = rows.isEmpty
        height = rows.isEmpty ? 40 : min(Self.maxHeight, CGFloat(rows.count) * Self.rowHeight + 8)
        needsLayout = true
        resized()
    }

    private func press(_ node: WorktreeFileNode) {
        guard node.children != nil else { model.open(node.id); dismiss(); return }
        if opened.remove(node.id) == nil { opened.insert(node.id) }
        update()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let (node, depth) = rows[row]
        return FolderRow(node, depth: depth, open: opened.contains(node.id), marked: node.id == entry || node.id == selected, outlined: node.id == entry) { [weak self] in
            self?.press(node)
        }
    }

    override func layout() {
        super.layout()
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 14, cornerHeight: 14, transform: nil)
        scroll.frame = bounds.insetBy(dx: 4, dy: 0)
        message.frame = NSRect(x: 14, y: 12, width: bounds.width - 28, height: 18)
    }

    isolated deinit { observing?.end() }
}

/// One row of the folder card: a folder's chevron or a file's icon, and the name. The marked row is
/// Codex's: a grey fill inside a crisp accent hairline, never the system's blurred focus ring.
private final class FolderRow: HoverTile {
    private let run: () -> Void
    private let icon = NSImageView(), label: NSTextField
    private let lead: CGFloat

    init(_ node: WorktreeFileNode, depth: Int, open: Bool, marked: Bool, outlined: Bool, run: @escaping () -> Void) {
        self.run = run
        lead = 8 + CGFloat(depth) * 16
        label = NSTextField(labelWithString: node.name)
        super.init(radius: 8)
        refusesFirstResponder = true
        rest = marked ? Theme.palette.surfaceHover.nsColor : nil
        outline = outlined ? Theme.palette.accent.nsColor : nil
        if node.children != nil {
            icon.image = NSImage(systemSymbolName: open ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            icon.contentTintColor = Theme.palette.textTertiary.nsColor
        } else {
            icon.image = SystemFileIcon.image(for: SystemFileIcon.type(of: node.name))
            icon.imageScaling = .scaleProportionallyUpOrDown
        }
        label.lineBreakMode = .byTruncatingMiddle
        [icon, label].forEach { $0.setAccessibilityElement(false); addSubview($0) }
        toolTip = node.id
        describe(node.name)
    }
    override func press() { run() }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: lead, y: bounds.midY - 8, width: 16, height: 16)
        let tall = ceil(label.fittingSize.height)
        label.frame = NSRect(x: lead + 24, y: bounds.midY - tall / 2, width: max(0, bounds.width - lead - 32), height: tall)
    }
}
