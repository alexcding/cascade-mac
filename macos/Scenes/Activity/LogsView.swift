import AppKit

/// The Settings window's Activity section: the log, what of it to show, and the question Clear Logs asks first.
@MainActor final class LogsController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let coordinator: LogsCoordinator
    private var model: LogsViewModel { coordinator.model }
    private let table = NSTableView()
    private var rows: [LogEntry] = []
    private let sheet = SheetSlot()
    private var observing: [Observing] = []

    init(coordinator: LogsCoordinator) {
        self.coordinator = coordinator
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing.forEach { $0.end() } }

    override func loadView() {
        // A menu accommodates translated labels and categories discovered from stored logs.
        let category = ChoiceButton<String>(label: String(localized: "Category")) { [weak model] in model?.category = $0 }
        category.widthAnchor.constraint(greaterThanOrEqualToConstant: 90).isActive = true
        let errors = Checkbox(String(localized: "Errors only")) { [weak model] in model?.errorsOnly = $0 }
        let refresh = PressButton(String(localized: "Refresh logs"), symbol: "arrow.clockwise") { [weak model] in model?.refresh() }
        let clear = PressButton(String(localized: "Clear Logs…")) { [weak model] in model?.requestClear() }.destructive()
        let search = LineField(String(localized: "Search loaded logs"), identifier: "logs-search") { [weak model] in model?.search = $0 }
        let problems = [NSTextField.row(color: .systemOrange, selectable: true), .row(color: .systemOrange, selectable: true)]
        let warnings = problems.map { label in
            let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)!)
            icon.contentTintColor = .systemOrange
            icon.setAccessibilityElement(false)
            let row = NSStackView(views: [icon, label])
            row.orientation = .horizontal
            row.spacing = 6
            return row
        }
        let spinner = NSProgressIndicator.small(), loading = NSStackView.bar([spinner, NSTextField.line(String(localized: "Loading logs…"), color: .secondaryLabelColor)])
        let empty = NSTextField.line(color: .secondaryLabelColor)
        let foot = NSTextField.caption(String(localized: "Latest 200 entries for the selected category and level."), color: .secondaryLabelColor)

        let column = NSTableColumn(identifier: .init("entry"))
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.usesAutomaticRowHeights = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        scroll.setContentHuggingPriority(.init(1), for: .vertical)

        let name = NSTextField.line(String(localized: "Category"))
        name.setContentCompressionResistancePriority(.required, for: .horizontal)
        let choice = NSStackView.bar([name, category])
        let stack = NSStackView(views: [choice, NSStackView.bar([errors], [refresh, clear]), search] + warnings + [loading, empty, scroll, foot])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.detachesHiddenViews = true
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = NSView()
        view.addSubview(stack)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor), stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: guide.topAnchor), stack.bottomAnchor.constraint(equalTo: guide.bottomAnchor)])
        for part in stack.arrangedSubviews { part.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true }
        self.view = view

        observing = [Observing { [weak self] in
            guard let model = self?.model else { return }
            category.show(model.categories.map { ($0, LogsViewModel.label($0)) }, selection: model.category)
            errors.state = model.errorsOnly ? .on : .off
            clear.isEnabled = model.canRequestClear
            search.text = model.search
            for ((label, row), text) in zip(zip(problems, warnings), [model.error, model.navigation.error]) {
                label.stringValue = text ?? ""
                row.isHidden = text == nil
            }
            loading.isHidden = !model.loading
            spinner.turn(model.loading)
            let rows = model.rows
            empty.isHidden = !rows.isEmpty || model.loading
            empty.stringValue = model.updated == nil ? String(localized: "Connect to load activity.") : String(localized: "No matching entries.")
            self?.show(rows, opening: model.navigation.opening)
        }, Observing { [weak self] in self?.ask() }]
    }
    override func viewWillAppear() {
        super.viewWillAppear()
        model.refresh()
    }
    override func viewDidAppear() {
        super.viewDidAppear()
        ask()
    }
    override func viewDidDisappear() {
        super.viewDidDisappear()
        coordinator.endPresentation()
        sheet.show(nil, over: view) { nil }
    }

    private func show(_ next: [LogEntry], opening: String?) {
        if next != rows { rows = next; table.reloadData(); return }
        table.enumerateAvailableRowViews { view, _ in (view.view(atColumn: 0) as? LogCell)?.opening = opening }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("log-entry")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? LogCell ?? LogCell(open: { [weak model] in model?.open($0) }, copy: { [weak model] in model?.copyEntry($0) })
        cell.identifier = identifier
        cell.show(rows[row], opening: model.navigation.opening)
        return cell
    }

    // MARK: - Clear

    private func ask() {
        let request = coordinator.confirmation
        sheet.show(request?.id, over: view) { [coordinator] in
            guard let request else { return nil }
            return ClearLogsSheet(coordinator: coordinator, request: request)
        }
    }
}

/// One entry of the log.
private final class LogCell: NSView {
    private var entry: LogEntry?
    private let icon = NSImageView()
    private let title = NSTextField.line(font: .preferredFont(forTextStyle: .headline)), time = NSTextField.line(font: .preferredFont(forTextStyle: .caption1), color: .secondaryLabelColor)
    private let detail = NSTextField.row(font: .preferredFont(forTextStyle: .callout), selectable: true)
    private let kind = NSTextField.line(font: .preferredFont(forTextStyle: .caption1), color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator.small(), open = PressButton(String(localized: "Open Pull Request"), press: {})
    var opening: String? { didSet { showOpening() } }

    init(open press: @escaping (LogEntry) -> Void, copy: @escaping (LogEntry) -> Void) {
        super.init(frame: .zero)
        let copyButton = PressButton(String(localized: "Copy entry"), symbol: "doc.on.doc") { [unowned self] in if let entry { copy(entry) } }
        open.press = { [unowned self] in if let entry { press(entry) } }
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        icon.setAccessibilityElement(false)
        let line = PaintedView(.separatorColor)
        line.heightAnchor.constraint(equalToConstant: 1).isActive = true
        let stack = NSStackView(views: [NSStackView.bar([icon, title], [time]), detail, NSStackView.bar([kind], [spinner, open, copyButton]), line])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(16, after: stack.arrangedSubviews[2])
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16)])
        for part in stack.arrangedSubviews { part.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ entry: LogEntry, opening: String?) {
        self.entry = entry
        let failed = entry.level == "error"
        icon.image = NSImage(systemSymbolName: failed ? "exclamationmark.circle" : "clock", accessibilityDescription: nil)
        icon.contentTintColor = failed ? .systemRed : .secondaryLabelColor
        title.stringValue = entry.title
        time.stringValue = entry.timestamp
        detail.stringValue = entry.detail
        kind.stringValue = "\(LogsViewModel.label(entry.category)) · \(entry.levelLabel)"
        open.isHidden = entry.link == nil
        setAccessibilityIdentifier("log-entry-\(entry.id)")
        self.opening = opening
    }
    private func showOpening() {
        let busy = entry?.link != nil && entry?.link == opening
        spinner.turn(busy)
        open.isEnabled = !busy
    }
}

private final class ClearLogsSheet: NSViewController {
    private let coordinator: LogsCoordinator
    private let request: LogsViewModel.ClearRequest
    private var observing: Observing?

    init(coordinator: LogsCoordinator, request: LogsViewModel.ClearRequest) {
        self.coordinator = coordinator
        self.request = request
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        let form = FormStack(width: 460, inset: 24, spacing: 16), id = request.id
        let cancel = PressButton(String(localized: "Cancel")) { [weak coordinator] in coordinator?.cancel(id: id) }
        cancel.keyEquivalent = "\u{1b}"
        let clear = PressButton(String(localized: "Clear Logs")) { [weak coordinator] in Task { await coordinator?.confirm(id: id) } }.destructive()
        let spinner = NSProgressIndicator.small(), problem = NSTextField.note(color: .systemOrange, selectable: true)
        form.add(NSTextField.line(String(localized: "Clear Logs?"), font: .boldSystemFont(ofSize: NSFont.systemFontSize)))
        form.row([NSTextField.line(String(localized: "Category"))], [NSTextField.line(request.label, color: .secondaryLabelColor)])
        form.add(NSTextField.note(request.category == "all" ? String(localized: "This deletes all logs, including entries hidden by search or Errors only.")
            : String(localized: "This deletes every entry in this category, including entries hidden by search or Errors only.")))
        form.add(problem)
        form.row([cancel], [spinner, clear])
        view = form
        observing = Observing { [coordinator, request] in
            let failure = coordinator.model.clearFailure(for: request), clearing = coordinator.model.clearing
            problem.stringValue = failure ?? ""
            problem.isHidden = failure == nil
            spinner.turn(clearing)
            cancel.isEnabled = !clearing
            clear.isEnabled = !clearing && coordinator.model.canClear(request)
        }
    }
}
