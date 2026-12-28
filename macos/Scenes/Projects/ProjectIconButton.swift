import AppKit

/// The project's icon as a button that opens the symbol picker. A project left alone stores
/// nothing and keeps following the default, as does one whose symbol this macOS does not have;
/// either shows as the sidebar's folder.
final class ProjectIconButton: NSButton {
    var icon = "" { didSet { if icon != oldValue { show() } } }
    private let chosen: (String) -> Void
    /// The chosen symbol, or the default folder.
    private var symbol: String { Project.symbol(for: icon) }

    init(chosen: @escaping (String) -> Void) {
        self.chosen = chosen
        super.init(frame: .zero)
        title = ""
        bezelStyle = .push
        imagePosition = .imageOnly
        toolTip = String(localized: "Choose Icon")
        describe(String(localized: "Project Icon"), identifier: "project-icon")
        widthAnchor.constraint(equalToConstant: 40).isActive = true
        target = self
        action = #selector(pick)
        show()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    private func show() { image = .project(symbol, size: 16) }

    @objc private func pick() {
        guard let parent = window else { return }
        let picker = ProjectIconPicker(selection: symbol == ProjectDraft.defaultIcon ? "" : symbol), sheet = NSWindow(contentViewController: picker)
        sheet.styleMask = [.titled]
        picker.finish = { [weak self, weak parent, weak sheet] choice in
            if let sheet { parent?.endSheet(sheet) }
            if let choice { self?.chosen(choice) }
        }
        parent.beginSheet(sheet)
    }
}

/// The system's symbols, its categories in a list beside them, wide and short so
/// it fits over the forms it opens from. Use Folder goes back to the default.
final class ProjectIconPicker: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate {
    /// Told the symbol pressed, an empty one for the default folder, or nil when closed without one.
    var finish: (String?) -> Void = { _ in }
    private let selection: String
    private var catalog: SymbolCategories?
    private(set) var symbols: [String] = []
    private let categories = NSTableView()
    private let grid = NSCollectionView()
    private let search = NSSearchField()
    private var reading: Task<Void, Never>?

    init(selection: String) {
        self.selection = selection
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { reading?.cancel() }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        categories.addTableColumn(NSTableColumn(identifier: .init("category")))
        categories.headerView = nil
        categories.style = .sourceList
        categories.rowHeight = 26
        categories.dataSource = self
        categories.delegate = self
        categories.setAccessibilityIdentifier("project-icon-categories")
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 48, height: 44)
        layout.minimumInteritemSpacing = 4
        layout.minimumLineSpacing = 4
        layout.sectionInset = NSEdgeInsets(top: 4, left: 12, bottom: 12, right: 12)
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.backgroundColors = [.clear]
        grid.register(SymbolItem.self, forItemWithIdentifier: SymbolItem.kind)
        grid.dataSource = self
        grid.delegate = self
        let lists = [scrolled(categories), scrolled(grid)]
        search.placeholderString = String(localized: "Search symbols")
        search.sendsSearchStringImmediately = true
        search.target = self
        search.action = #selector(filter)
        let title = NSTextField.line(String(localized: "Project Icon"), font: .dialogTitle)
        let folder = PressButton(String(localized: "Use Folder")) { [weak self] in self?.finish("") }
        folder.image = .project(ProjectDraft.defaultIcon, size: 14)
        folder.imagePosition = .imageLeading
        folder.isEnabled = !selection.isEmpty
        folder.describe(String(localized: "Use Folder"), identifier: "project-icon-default")
        let cancel = PressButton(String(localized: "Cancel")) { [weak self] in self?.finish(nil) }
        cancel.keyEquivalent = "\u{1b}"
        let head = NSStackView.bar([title], [search]), foot = NSStackView.bar([folder], [cancel]), down = NSView.rule(vertical: true), across = NSView.rule()
        for part in lists + [head, foot, down, across] { part.translatesAutoresizingMaskIntoConstraints = false; view.addSubview(part) }
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 760), view.heightAnchor.constraint(equalToConstant: 460),
            lists[0].leadingAnchor.constraint(equalTo: view.leadingAnchor), lists[0].topAnchor.constraint(equalTo: view.topAnchor), lists[0].widthAnchor.constraint(equalToConstant: 200),
            lists[0].bottomAnchor.constraint(equalTo: across.topAnchor), down.leadingAnchor.constraint(equalTo: lists[0].trailingAnchor),
            down.topAnchor.constraint(equalTo: view.topAnchor), down.bottomAnchor.constraint(equalTo: across.topAnchor),
            head.leadingAnchor.constraint(equalTo: down.trailingAnchor, constant: 16), head.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            head.topAnchor.constraint(equalTo: view.topAnchor, constant: 12), search.widthAnchor.constraint(equalToConstant: 220),
            lists[1].leadingAnchor.constraint(equalTo: down.trailingAnchor), lists[1].trailingAnchor.constraint(equalTo: view.trailingAnchor),
            lists[1].topAnchor.constraint(equalTo: head.bottomAnchor, constant: 8), lists[1].bottomAnchor.constraint(equalTo: across.topAnchor),
            across.leadingAnchor.constraint(equalTo: view.leadingAnchor), across.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            foot.topAnchor.constraint(equalTo: across.bottomAnchor, constant: 10), foot.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            foot.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10), foot.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -10)])
        // Off the main thread: the system's tables run to thousands of symbols.
        reading = Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) { SymbolCategories.system }.value
            guard let self, !Task.isCancelled else { return }
            catalog = read
            categories.reloadData()
            categories.selectRowIndexes([0], byExtendingSelection: false)
            filter()
        }
    }
    override func viewDidAppear() { super.viewDidAppear(); view.window?.makeFirstResponder(search) }
    private func scrolled(_ view: NSView) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = view
        return scroll
    }

    @objc private func filter() {
        guard let catalog else { return }
        let words = search.stringValue.lowercased().split(whereSeparator: { $0 == " " || $0 == "." })
        let held = catalog.categories.indices.contains(categories.selectedRow) ? catalog.categories[categories.selectedRow].symbols : nil
        symbols = (held ?? catalog.everything).filter { symbol in words.allSatisfy { symbol.contains($0) } }
        grid.reloadData()
        grid.scroll(.zero)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { catalog?.categories.count ?? 0 }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let category = catalog?.categories[row] else { return nil }
        let cell = NSTableCellView(), words = IconWords(gap: 6, font: .systemFont(ofSize: 13))
        words.show(.glyph(category.icon, size: 12), category.title, tint: .controlAccentColor)
        words.icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        cell.textField = words.words
        cell.imageView = words.icon
        words.fill(cell)
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) { filter() }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { symbols.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: SymbolItem.kind, for: path)
        (item as? SymbolItem)?.show(symbols[path.item], chosen: symbols[path.item] == selection) { [weak self] in self?.finish($0) }
        return item
    }
}

/// One symbol to press.
private final class SymbolItem: NSCollectionViewItem {
    static let kind = NSUserInterfaceItemIdentifier("symbol")
    private final class Tile: HoverTile {
        let glyph = NSImageView()
        var act: () -> Void = {}
        override func press() { act() }
    }
    private let tile = Tile(radius: 8)
    override func loadView() {
        tile.glyph.setAccessibilityElement(false)
        tile.glyph.fill(tile)
        view = tile
    }
    func show(_ symbol: String, chosen: Bool, act: @escaping (String) -> Void) {
        _ = view
        tile.glyph.image = .glyph(symbol, size: 18)
        tile.glyph.contentTintColor = chosen ? .controlAccentColor : .labelColor
        tile.rest = chosen ? NSColor.controlAccentColor.faded(0.15) : nil
        tile.toolTip = symbol
        tile.describe(symbol, identifier: "symbol-\(symbol)")
        tile.act = { act(symbol) }
    }
}
