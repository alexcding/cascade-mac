import AppKit

/// Settings → System → Resource usage.
@MainActor enum ResourceUsageSettings {
    static func section(_ model: ResourceUsageViewModel) -> FormSection {
        let spinner = NSProgressIndicator.small(), refresh = PressButton(String(localized: "Refresh")) { [weak model] in model?.refresh() }.named("resources-refresh")
        let totals = TotalsRow(["resources-memory", "resources-terminal-memory", "resources-cpu"])
        let problem = NSTextField.problem(), stale = NSTextField.row(String(localized: "Showing the last successful sample."), color: Theme.palette.textSecondary.nsColor)
        let notes = NSTextField.caption(), sampled = NSTextField.caption(), table = ProcessTable()
        let section = FormSection(String(localized: "Resource usage"), trailing: [spinner, refresh], rows: [
            totals,
            NSTextField.caption(String(localized: "CPU updates every 3 seconds while this view is active; 100% means one CPU core. Memory uses physical footprint when available.")),
            NSTextField.caption(String(localized: "Includes the app, connected backend, PTY helper and their descendants, plus the WebKit and other helper processes macOS runs for the app. Totals cover only listed processes.")),
            problem, stale, notes, table, sampled])
        section.follow { [weak section] in
            spinner.turn(model.loading)
            refresh.isEnabled = !model.loading
            totals.show([String(localized: "Cascade memory: \(model.memory)"), String(localized: "Running in terminals: \(model.terminalMemory)"), String(localized: "Listed CPU: \(model.cpu)")])
            section?.say(problem, model.error)
            section?.hide(stale, model.error == nil || model.updatedAt == nil)
            section?.say(notes, model.notes.isEmpty ? nil : model.notes.joined(separator: "\n"))
            table.show(model.rows)
            section?.say(sampled, model.updatedAt.map { String(localized: "Sampled \($0.formatted(date: .omitted, time: .standard))") })
        }
        return section
    }
}

/// The totals on one line, or one under another where they do not fit.
private final class TotalsRow: NSStackView {
    private let labels: [NSTextField]
    init(_ identifiers: [String]) {
        labels = identifiers.map { NSTextField.line(font: .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)).named($0) }
        super.init(frame: .zero)
        alignment = .leading
        spacing = 24
        labels.forEach(addArrangedSubview)
        setHuggingPriority(.init(1), for: .horizontal)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show(_ words: [String]) {
        for (label, words) in zip(labels, words) { label.stringValue = words }
        needsLayout = true
    }
    override func layout() {
        let fits = labels.map { ceil($0.fittingSize.width) }.reduce(48, +) <= bounds.width
        if bounds.width > 0, (orientation == .vertical) == fits {
            orientation = fits ? .horizontal : .vertical
            spacing = fits ? 24 : 4
        }
        super.layout()
    }
}

/// The processes. The page scrolls, so the table is as tall as its rows, with room for at least three: a fixed height would cut the
/// list off behind a second, nested scroll.
private final class ProcessTable: NSView, EdgeToEdgeRow, NSTableViewDataSource, NSTableViewDelegate {
    private typealias Row = ResourceUsageViewModel.Row
    private static let columns: [(id: String, title: String, width: CGFloat, least: CGFloat, most: CGFloat, digits: Bool, text: (Row) -> String)] = [
        ("component", String(localized: "Component"), 110, 85, 200, false, { $0.process.group.title }),
        ("process", String(localized: "Process"), 150, 60, 10_000, false, { $0.process.name }),
        ("pid", String(localized: "PID"), 65, 65, 75, true, { String($0.process.pid) }),
        ("memory", String(localized: "Memory"), 100, 90, 200, true, { $0.memory }),
        ("cpu", String(localized: "CPU"), 100, 90, 200, true, { $0.cpu }),
    ]
    private let table = NSTableView()
    private var rows: [Row] = []
    private var tall: NSLayoutConstraint?

    init() {
        super.init(frame: .zero)
        for column in Self.columns {
            let made = NSTableColumn(identifier: .init(column.id))
            made.title = column.title
            made.width = column.width
            made.minWidth = column.least
            made.maxWidth = column.most
            table.addTableColumn(made)
        }
        table.style = .fullWidth
        table.rowHeight = 24
        table.intercellSpacing.height = 0
        table.usesAlternatingRowBackgroundColors = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityIdentifier("resources-processes")
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.documentView = table
        scroll.verticalScrollElasticity = .none
        scroll.fill(self)
        tall = heightAnchor.constraint(equalToConstant: Self.height(rows: 0))
        tall?.isActive = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        table.sizeToFit()
    }
    /// Header plus one row per process.
    static func height(rows: Int) -> CGFloat { 36 + CGFloat(max(rows, 3)) * 24 }

    func show(_ next: [ResourceUsageViewModel.Row]) {
        let chosen = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
        rows = next
        tall?.constant = Self.height(rows: rows.count)
        table.reloadData()
        if let place = rows.firstIndex(where: { $0.id == chosen }) { table.selectRowIndexes([place], byExtendingSelection: false) } else { table.deselectAll(nil) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Self.columns.first(where: { $0.id == tableColumn.identifier.rawValue }) else { return nil }
        let cell = tableView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? NSTableCellView ?? {
            let cell = NSTableCellView(), size = NSFont.systemFontSize
            let label = NSTextField.line(font: column.digits ? .monospacedDigitSystemFont(ofSize: size, weight: .regular) : .systemFont(ofSize: size))
            cell.identifier = tableColumn.identifier
            cell.textField = label
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: cell.leadingAnchor), label.trailingAnchor.constraint(equalTo: cell.trailingAnchor), label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
            return cell
        }()
        cell.textField?.stringValue = column.text(rows[row])
        return cell
    }
}
