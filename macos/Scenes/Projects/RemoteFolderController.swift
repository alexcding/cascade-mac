import AppKit

/// A folder on a paired Mac, chosen for a new project there: a double-click opens one, and Choose takes
/// the one selected, or the one shown.
final class RemoteFolderController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let model: RemoteFolderBrowser
    private let finish: (String?) -> Void
    private let table = NSTableView()
    private var folders: [String] = []
    private var showing = false
    private var starting: Task<Void, Never>?
    private var observing: Observing?

    init(model: RemoteFolderBrowser, finish: @escaping (String?) -> Void) {
        self.model = model
        self.finish = finish
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end(); starting?.cancel() }

    override func loadView() {
        let model = model, finish = finish, form = FormStack(width: 440, inset: 24, spacing: 8)
        form.title(String(localized: "Choose a Folder on \(model.macName)"))
        let up = PressButton(String(localized: "Enclosing Folder"), symbol: "chevron.up") { Task { await model.up() } }
        up.controlSize = .small
        let path = NSTextField.line(cut: .byTruncatingHead), spinner = NSProgressIndicator.small()
        form.row([up, path], [spinner])
        table.addTableColumn(NSTableColumn(identifier: .init("folder")))
        table.headerView = nil
        table.rowHeight = 24
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(enter)
        table.setAccessibilityIdentifier("remote-folders")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.documentView = table
        scroll.heightAnchor.constraint(equalToConstant: 260).isActive = true
        form.add(scroll)
        let failure = form.add(SheetHint.make(bad: true)), space = NSView()
        space.heightAnchor.constraint(equalToConstant: 4).isActive = true
        form.add(space)
        let cancel = PressButton(String(localized: "Cancel")) { finish(nil) }, choose = PressButton(String(localized: "Choose")) { finish(model.chosen) }
        cancel.keyEquivalent = "\u{1b}"
        choose.keyEquivalent = "\r"
        for button in [cancel, choose] { button.controlSize = .large }
        form.row([], [cancel, choose])
        view = form

        observing = Observing { [weak self] in
            guard let self else { return }
            path.stringValue = model.shown?.path ?? ""
            up.isEnabled = model.shown?.parent != nil && !model.loading
            spinner.turn(model.loading)
            showing = true
            if folders != model.shown?.folders ?? [] { folders = model.shown?.folders ?? []; table.reloadData(); table.scrollRowToVisible(0) }
            if let row = model.selected.flatMap(folders.firstIndex) { table.selectRowIndexes([row], byExtendingSelection: false) } else { table.deselectAll(nil) }
            showing = false
            table.isEnabled = !model.loading
            failure.show(model.error ?? "", bad: true)
            failure.isHidden = model.error == nil
            choose.isEnabled = model.chosen != nil && !model.loading
        }
    }
    override func viewDidAppear() {
        super.viewDidAppear()
        starting = starting ?? Task { [model] in await model.start() }
    }

    @objc private func enter() {
        guard folders.indices.contains(table.clickedRow), !model.loading else { return }
        let name = folders[table.clickedRow]
        Task { [model] in await model.enter(name) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { folders.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSTableCellView(), words = IconWords(gap: 6, font: .systemFont(ofSize: 13))
        words.show(.project(ProjectDraft.defaultIcon, size: 14), folders[row], tint: .labelColor)
        cell.textField = words.words
        cell.imageView = words.icon
        words.fill(cell)
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !showing else { return }
        model.selected = folders.indices.contains(table.selectedRow) ? folders[table.selectedRow] : nil
    }
}
