import AppKit

/// A row of a file tree. A folder's rows are made once it is opened, so a worktree of many thousand files costs what is on show.
@MainActor final class FileTreeItem {
    let name: String
    /// A folder's path with a trailing slash, or the file's id.
    let id: String
    let path: String?
    /// Every folder a shared row stands for (`FileTreeNode`); none for a file.
    let folders: [String]
    let struck: Bool
    /// A line under the files, not one of them.
    let note: Bool
    private(set) lazy var children: [FileTreeItem] = make?() ?? []
    private let make: (() -> [FileTreeItem])?
    var isFolder: Bool { make != nil }
    var isFile: Bool { make == nil && !note }

    init(note: String) { name = note; id = ""; path = nil; folders = []; struck = false; self.note = true; make = nil }
    private init(name: String, id: String, path: String?, folders: [String], struck: Bool, make: (() -> [FileTreeItem])?) {
        self.name = name; self.id = id; self.path = path; self.folders = folders; self.struck = struck; self.make = make; note = false
    }

    static func list<File>(_ nodes: [FileTreeNode<File>], struck: @escaping (File) -> Bool = { _ in false }) -> [FileTreeItem] {
        nodes.map { node in
            FileTreeItem(name: node.name, id: node.id, path: node.path, folders: node.folders, struck: node.file.map(struck) ?? false,
                         make: node.children.map { children in { list(children, struck: struck) } })
        }
    }
}

/// What a panel has to show in place of its tree.
enum FileTreeStatus {
    case ready
    case loading
    case failed(String, retry: () -> Void)
}

/// What a panel lists and what is done in it. Its filter and its open folders are its model's, so a tree taken down and built
/// again has the same ones.
@MainActor protocol FileTreeSource: AnyObject {
    var query: String { get set }
    var expansion: FileTreeExpansion { get set }
    var items: [FileTreeItem] { get }
    /// The chosen file's id.
    var selection: String? { get }
    var status: FileTreeStatus { get }
    /// What the panel says when it has no files and no filter.
    var empty: String { get }
    /// A file whose folders are opened, so it can be seen: the one shown beside the panel.
    var revealed: String? { get }
    /// A line under the tree, when it lists fewer files than there are.
    var footer: String? { get }
    var name: String { get }
    var identifier: String { get }
    /// Return in the filter.
    func submit()
    /// A file chosen, the chosen one again included.
    func choose(_ id: String)
}

extension FileTreeSource {
    var status: FileTreeStatus { .ready }
    var revealed: String? { nil }
    var footer: String? { nil }
    var filtering: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// A file tree under a field that narrows it: the diff's changed files and the editor's worktree
/// files are both this panel, with only their files and their messages told apart (`FileTreeSource`). A folder's whole row opens
/// and closes it. The chosen file sits on a light fill in the text's own colours, and the arrow keys step through the files.
final class FileTreePanel: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    private let source: any FileTreeSource
    private let filter = FilterField()
    private let scroll = NSScrollView()
    let outline = FileOutline()
    private let spinner = NSProgressIndicator()
    private let message = NSTextField(wrappingLabelWithString: "")
    private lazy var retry = PressButton(String(localized: "Try Again")) { [weak self] in self?.again() }
    private var again: () -> Void = {}
    private var items: [FileTreeItem] = []
    private var applying = false
    private var observing: [Observing] = []

    init(_ source: any FileTreeSource) {
        self.source = source
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(source.name)
        setAccessibilityIdentifier(source.identifier)
        outline.addTableColumn(NSTableColumn(identifier: .init("file")))
        outline.outlineTableColumn = outline.tableColumns.first
        outline.headerView = nil
        outline.style = .sourceList
        outline.rowSizeStyle = .default
        outline.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        outline.backgroundColor = .clear
        outline.focusRingType = .none
        outline.dataSource = self
        outline.delegate = self
        outline.pressed = { [weak self] item, again in self?.pressed(item, again: again) }
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        message.alignment = .center
        message.isSelectable = false
        message.textColor = Theme.palette.textTertiary.nsColor
        filter.field.delegate = self
        [filter, scroll, spinner, message, retry].forEach(addSubview)
        observing = [
            // Its folders are opened before its rows are first made, once for each file: one closed since stays closed.
            Observing(changed: { source.revealed }) { file in if let file { source.expansion.reveal(file) } },
            Observing { [weak self] in self?.filter.show(source.query) },
            Observing(reading: { source.items + (source.footer.map { [FileTreeItem(note: $0)] } ?? []) }) { [weak self] in self?.reload($0) },
            Observing(reading: { (source.expansion, source.filtering) }) { [weak self] _ in self?.openFolders() },
            Observing(reading: { source.selection }) { [weak self] _ in self?.mark() },
            Observing { [weak self] in self?.showStatus() },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func showStatus() {
        var words = "", retries = false, loading = false
        switch source.status {
        case .loading: loading = true
        case .failed(let text, let retry): words = text; again = retry; retries = true
        case .ready: if source.items.isEmpty { words = source.filtering ? String(localized: "No files match") : source.empty }
        }
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        message.stringValue = words
        message.isHidden = words.isEmpty
        retry.isHidden = !retries
        scroll.isHidden = loading || !words.isEmpty
        needsLayout = true
    }

    override func layout() {
        super.layout()
        filter.frame = NSRect(x: 10, y: 8, width: max(0, bounds.width - 20), height: 30)
        let rest = NSRect(x: 0, y: 46, width: bounds.width, height: max(0, bounds.height - 46))
        scroll.frame = rest
        spinner.frame = NSRect(x: rest.midX - 8, y: rest.midY - 8, width: 16, height: 16)
        let width = max(0, bounds.width - 24)
        message.preferredMaxLayoutWidth = width
        let tall = ceil(message.fittingSize.height), button = retry.isHidden ? .zero : retry.fittingSize
        let top = rest.midY - (tall + (retry.isHidden ? 0 : 8 + button.height)) / 2
        message.frame = NSRect(x: 12, y: top, width: width, height: tall)
        retry.frame = NSRect(x: rest.midX - button.width / 2, y: top + tall + 8, width: button.width, height: button.height)
    }

    // MARK: Rows

    private func reload(_ items: [FileTreeItem]) {
        self.items = items
        applying = true
        outline.reloadData()
        applying = false
        openFolders()
        mark()
    }

    private func openFolders() {
        applying = true
        open(items)
        applying = false
        mark()
    }
    private func open(_ items: [FileTreeItem]) {
        for item in items where item.isFolder {
            let open = source.expansion.isOpen(item.folders, filtering: source.filtering)
            if open != outline.isItemExpanded(item) { if open { outline.expandItem(item) } else { outline.collapseItem(item) } }
            if open { self.open(item.children) }
        }
    }

    /// The chosen file's row, if it is on show, is the selected one.
    private func mark() {
        let row = source.selection.flatMap { id in (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? FileTreeItem)?.id == id } }
        guard row ?? -1 != outline.selectedRow else { return }
        applying = true
        if let row { outline.selectRowIndexes([row], byExtendingSelection: false) } else { outline.deselectAll(nil) }
        applying = false
    }

    private func pressed(_ item: FileTreeItem, again: Bool) {
        if item.isFolder {
            if outline.isItemExpanded(item) { outline.animator().collapseItem(item) } else { outline.animator().expandItem(item) }
        } else if again, item.isFile {
            source.choose(item.id)
        }
    }

    /// Chooses the file `delta` rows on from the chosen one, or the first or last with none chosen.
    private func step(_ delta: Int) {
        var row = outline.selectedRow < 0 && delta < 0 ? outline.numberOfRows : outline.selectedRow
        repeat { row += delta } while row >= 0 && row < outline.numberOfRows && (outline.item(atRow: row) as? FileTreeItem)?.isFile != true
        guard row >= 0, row < outline.numberOfRows else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { ((item as? FileTreeItem)?.children ?? items).count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { ((item as? FileTreeItem)?.children ?? items)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? FileTreeItem)?.isFolder == true }
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool { (item as? FileTreeItem)?.isFile == true }
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { FileRow() }
    func outlineView(_ outlineView: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? FileTreeItem else { return nil }
        let id = NSUserInterfaceItemIdentifier("file"), cell = outlineView.makeView(withIdentifier: id, owner: nil) as? FileCell ?? FileCell(id)
        cell.show(item)
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        if let item = outline.item(atRow: outline.selectedRow) as? FileTreeItem, item.isFile { source.choose(item.id) }
        // What the model holds is chosen, whatever was pressed.
        mark()
    }
    func outlineViewItemDidExpand(_ notification: Notification) { turned(notification, open: true) }
    func outlineViewItemDidCollapse(_ notification: Notification) { turned(notification, open: false) }
    private func turned(_ notification: Notification, open: Bool) {
        guard !applying, let item = notification.userInfo?["NSObject"] as? FileTreeItem else { return }
        source.expansion.set(item.folders, open: open, filtering: source.filtering)
        // The folders in it stand as they were left, and so does the file chosen in it.
        openFolders()
    }

    // MARK: The filter

    func controlTextDidChange(_ notification: Notification) { filter(for: filter.field.stringValue) }
    private func filter(for text: String) {
        guard text != source.query else { return }
        source.query = text
        source.expansion.filterChanged()
    }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        switch command {
        case #selector(NSResponder.insertNewline): source.submit(); return true
        case #selector(NSResponder.moveDown): window?.makeFirstResponder(outline); step(1); return true
        default: return false
        }
    }

    isolated deinit { observing.forEach { $0.end() } }

    /// The field over the tree. Return picks the first file it leaves.
    private final class FilterField: PaintedView {
        let field = NSTextField()
        private let icon = NSImageView()
        private lazy var clear = GlyphButton("xmark.circle.fill", size: 13, weight: .regular, side: 18, label: String(localized: "Clear")) { [weak self] in
            guard let self else { return }
            field.stringValue = ""
            (field.delegate as? FileTreePanel)?.filter(for: "")
            show("")
        }
        init() {
            super.init(nil)
            border = Theme.palette.border.nsColor
            radius = 8
            icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
            icon.contentTintColor = Theme.palette.textTertiary.nsColor
            icon.setAccessibilityElement(false)
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.placeholderString = String(localized: "Filter files…")
            clear.contentTintColor = Theme.palette.textTertiary.nsColor
            [icon, field, clear].forEach(addSubview)
        }
        func show(_ text: String) {
            if field.stringValue != text { field.stringValue = text }
            clear.isHidden = text.isEmpty
            needsLayout = true
        }
        override func layout() {
            super.layout()
            icon.frame = NSRect(x: 10, y: bounds.midY - 8, width: 16, height: 16)
            let tall = ceil(field.fittingSize.height), end = bounds.width - (clear.isHidden ? 10 : 30)
            field.frame = NSRect(x: 30, y: bounds.midY - tall / 2, width: max(0, end - 30), height: tall)
            clear.frame = NSRect(x: bounds.width - 27, y: bounds.midY - 9, width: 18, height: 18)
        }
    }
}

/// The outline tells what was pressed: a folder anywhere on its row, and the chosen file again.
final class FileOutline: NSOutlineView {
    fileprivate var pressed: (FileTreeItem, _ again: Bool) -> Void = { _, _ in }

    override func mouseDown(with event: NSEvent) {
        let row = row(at: convert(event.locationInWindow, from: nil)), before = selectedRow
        super.mouseDown(with: event)
        if row >= 0, let item = item(atRow: row) as? FileTreeItem { pressed(item, row == before) }
    }
}

/// The chosen row's light fill, in place of the list's selection, which paints the row in the accent colour.
private final class FileRow: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }
    override func drawSelection(in dirtyRect: NSRect) {
        Theme.palette.surfaceHover.nsColor.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 6, dy: 0), xRadius: 6, yRadius: 6).fill()
    }
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

private final class FileCell: NSTableCellView {
    private let icon = NSImageView(), label = NSTextField(labelWithString: "")
    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        label.lineBreakMode = .byTruncatingMiddle
        [icon, label].forEach(addSubview)
        textField = label
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ item: FileTreeItem) {
        icon.isHidden = item.note
        icon.image = item.note ? nil : SystemFileIcon.image(for: item.isFolder ? .folder : SystemFileIcon.type(of: item.name))
        label.font = .systemFont(ofSize: item.note ? 10 : NSFont.systemFontSize)
        label.textColor = item.note ? Theme.palette.textTertiary.nsColor : .labelColor
        label.stringValue = item.name
        if item.struck {
            label.attributedStringValue = NSAttributedString(string: item.name, attributes: [
                .strikethroughStyle: NSUnderlineStyle.single.rawValue, .font: label.font!, .foregroundColor: NSColor.labelColor])
            label.lineBreakMode = .byTruncatingMiddle
        }
        toolTip = item.isFile ? item.path ?? item.name : nil
        needsLayout = true
    }
    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 1, y: bounds.midY - 8, width: 16, height: 16)
        let tall = ceil(label.fittingSize.height), x: CGFloat = icon.isHidden ? 0 : 24
        label.frame = NSRect(x: x, y: bounds.midY - tall / 2, width: max(0, bounds.width - x - 4), height: tall)
    }
}
