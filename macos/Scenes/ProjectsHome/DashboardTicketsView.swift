import AppKit

/// Projects' Tickets tab: every ticket assigned to the user, under one row of whose and the
/// filters that matter, then the sortable table. It narrows to the project picked at the tab bar's
/// end. A project's sprint board is the Board tab beside it. The page around it scrolls.
final class DashboardTicketsPage: DashboardPage {
    private let model: ProjectsHomeViewModel
    private let chips = FlowBar(gap: 4, lineGap: 6)
    private var authors: [ChipButton] = [], filters: [(id: String, chip: ChipButton)] = []
    private lazy var refresh = OutlineButton.refresh(String(localized: "Tickets"), id: "tickets") { [model] in model.tickets.refresh(.now) }
    private let failures = ColumnStack()
    private let words = NSTextField.note(font: .systemFont(ofSize: 13), color: Theme.palette.ink3.nsColor)
    private lazy var table = DashboardTicketTable(open: { [model] in model.open($0) }, sessionMark: { [model] in model.sessionMark($0) })
    private var said: String?
    private var observing: Observing?

    init(bar: NSView, model: ProjectsHomeViewModel) {
        self.model = model
        super.init(bar: bar)
        body.setAccessibilityElement(true)
        body.setAccessibilityRole(.group)
        body.setAccessibilityIdentifier("dashboard-tickets")
        let tickets = model.tickets
        authors = DashboardTicketsModel.Author.allCases.map { author in
            ChipButton(author.title, identifier: "dashboard-tickets-author-\(author.id)") { tickets.author = author }
        }
        chips.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [chips, refresh])
        row.alignment = .top
        row.spacing = 12
        body.add(row, after: 24)
        body.add(failures, after: 12)
        body.add(words)
        body.add(table)
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end() }

    private func update() {
        let tickets = model.tickets, tracked = model.projectTracksTickets, counts = tickets.pageCounts, rows = tickets.screenRows
        refresh.busy = tickets.loading
        for (chip, author) in zip(authors, DashboardTicketsModel.Author.allCases) {
            chip.show(author.title, count: tracked ? tickets.count(author) : 0, active: tickets.author == author)
        }
        let offered = DashboardTicketsModel.Filter.shown(with: tickets.filter)
        if filters.map(\.id) != offered.map(\.id) {
            filters = offered.map { filter in (filter.id, ChipButton(filter.title, identifier: "dashboard-ticket-filter-\(filter.id)") { tickets.filter = filter }) }
            chips.show(authors + [ChipGap()] + filters.map(\.chip))
        }
        for (part, filter) in zip(filters, offered) {
            part.chip.show(filter.title, count: tracked ? counts[filter] ?? 0 : 0, active: tickets.filter == filter)
        }
        chips.needsLayout = true
        // Why a ticket did not open.
        warn([model.navigation.error].compactMap { $0 })
        if said != tickets.error {
            said = tickets.error
            failures.removeAll()
            if let said { failures.add(WarningBar(said)) }
        }
        failures.isHidden = said == nil
        words.stringValue = !tracked ? String(localized: "This project doesn’t track tickets. Add a Jira key or turn on GitHub issues in its Settings.")
            : !tickets.available ? String(localized: "Not connected, so there are no tickets to show.")
            : tickets.loading ? String(localized: "Loading tickets…") : String(localized: "No tickets match.")
        words.isHidden = tracked && !rows.isEmpty
        table.isHidden = !words.isHidden
        // A hidden table holds no rows.
        table.show(words.isHidden ? rows : [], opening: model.navigation.opening)
    }
}

/// The Tickets tab's table: key and summary open the ticket; the row menu offers its session. Right-click the header to show or hide a
/// column, drag one to reorder it, or its divider to resize it.
final class DashboardTicketTable: NSView, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    /// The table opens on Ticket, Status, Type and Priority — what a ticket is triaged by.
    /// Everything else is opt-in through the header's right-click menu: Pull Request and Session
    /// are the dashboard's own cross-reference rather than the ticket's, Labels and Reporter are
    /// detail, and Project repeats the key's own prefix until more than one Jira project is
    /// tracked. Assignee is not offered at all: the section's JQL is `assignee = currentUser()`,
    /// so the column would read the same on every row.
    enum Column: String, CaseIterable {
        case ticket, status, type, priority, pr, session, labels, reporter, project
        var title: String {
            switch self {
            case .ticket: String(localized: "Ticket")
            case .status: String(localized: "Status")
            case .type: String(localized: "Type")
            case .priority: String(localized: "Priority")
            case .pr: String(localized: "Pull Request")
            case .session: String(localized: "Session")
            case .labels: String(localized: "Labels")
            case .reporter: String(localized: "Reporter")
            case .project: String(localized: "Project")
            }
        }
        var widths: (min: CGFloat, ideal: CGFloat, max: CGFloat) {
            switch self {
            case .ticket: (200, 420, .greatestFiniteMagnitude)
            case .status: (90, 150, 240)
            case .type: (56, 72, 150)
            case .priority: (60, 80, 150)
            case .pr: (72, 92, 170)
            case .session: (72, 92, 180)
            case .labels: (80, 150, 340)
            case .reporter: (80, 110, 220)
            case .project: (60, 80, 160)
            }
        }
        var hiddenAtFirst: Bool { [.pr, .session, .labels, .reporter, .project].contains(self) }
        func value(_ row: DashboardTicketRow) -> String {
            switch self {
            case .ticket: row.title
            case .status: row.status
            case .type: row.type
            case .priority: row.priority
            case .pr: row.pullRequest
            case .session: row.sessionName
            case .labels: row.sortLabels
            case .reporter: row.reporter
            case .project: row.project
            }
        }
    }
    /// The page scrolls, not the table: only a sideways scroll is its own.
    private final class SidewaysScroll: NSScrollView {
        override func scrollWheel(with event: NSEvent) {
            if abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) { super.scrollWheel(with: event) } else { nextResponder?.scrollWheel(with: event) }
        }
    }
    static let rowHeight: CGFloat = 44

    let table = NSTableView()
    private let scroll = SidewaysScroll()
    private let open: (DashboardTicketRow) -> Void
    private let sessionMark: (DashboardTicketRow) -> PageSessionMark?
    private var given: [DashboardTicketRow] = []
    private(set) var rows: [DashboardTicketRow] = []
    private var opening: String?
    private lazy var tall = heightAnchor.constraint(equalToConstant: 0)

    init(open: @escaping (DashboardTicketRow) -> Void, sessionMark: @escaping (DashboardTicketRow) -> PageSessionMark?) {
        self.open = open
        self.sessionMark = sessionMark
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        tall.isActive = true
        table.style = .inset
        table.backgroundColor = .clear
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = NSSize(width: 17, height: 0)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        for kind in Column.allCases {
            let column = NSTableColumn(identifier: .init(kind.rawValue)), widths = kind.widths
            column.title = kind.title
            column.minWidth = widths.min
            column.maxWidth = widths.max
            column.width = widths.ideal
            column.isHidden = kind.hiddenAtFirst
            column.sortDescriptorPrototype = NSSortDescriptor(key: kind.rawValue, ascending: true)
            table.addTableColumn(column)
        }
        table.autosaveName = "dashboard.tickets"
        table.autosaveTableColumns = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        for holder in [table, table.headerView].compactMap({ $0 as NSView? }) {
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.delegate = self
            holder.menu = menu
        }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.verticalScrollElasticity = .none
        scroll.documentView = table
        scroll.fill(self)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ rows: [DashboardTicketRow], opening: String?) {
        let given = rows.map { row in
            var row = row
            row.sessionName = sessionMark(row)?.shortName ?? ""
            return row
        }
        guard given != self.given || opening != self.opening else { return }
        self.given = given
        self.opening = opening
        sort()
    }
    private func sort() {
        let picked = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].id : nil
        let order = table.sortDescriptors.compactMap { sort in sort.key.flatMap(Column.init).map { ($0, sort.ascending) } }
        rows = order.isEmpty ? given : given.enumerated().sorted { left, right in
            for (column, ascending) in order {
                let result = column.value(left.element).localizedStandardCompare(column.value(right.element))
                if result != .orderedSame { return (result == .orderedAscending) == ascending }
            }
            return left.offset < right.offset
        }.map(\.element)
        table.reloadData()
        if let picked, let row = rows.firstIndex(where: { $0.id == picked }) { table.selectRowIndexes([row], byExtendingSelection: false) }
        let height = (table.headerView?.frame.height ?? 28) + Self.rowHeight * CGFloat(rows.count)
        if tall.constant != height { tall.constant = height }
    }
    override func layout() {
        super.layout()
        // Ticket takes the room the others leave.
        if table.frame.width < scroll.contentSize.width { table.sizeToFit() }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange old: [NSSortDescriptor]) { sort() }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { QuietRowView() }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let kind = column.flatMap({ Column(rawValue: $0.identifier.rawValue) }), rows.indices.contains(row) else { return nil }
        let cell = NSTableCellView(), part = view(kind, rows[row])
        part.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(part)
        NSLayoutConstraint.activate([part.leadingAnchor.constraint(equalTo: cell.leadingAnchor), part.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                                     part.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor).belowRequired])
        return cell
    }
    private func view(_ kind: Column, _ row: DashboardTicketRow) -> NSView {
        let quiet = Theme.palette.textSecondary.nsColor, small = NSFont.systemFont(ofSize: 12)
        switch kind {
        case .ticket:
            let key = NSTextField.line(row.ticket.key, font: .systemFont(ofSize: 13.5), color: Theme.palette.link.nsColor)
            key.setContentCompressionResistancePriority(.required, for: .horizontal)
            let title = TextPress(row.title, font: .systemFont(ofSize: 13.5), color: .labelColor, identifier: "dashboard-ticket-\(row.ticket.key)") { [open] in open(row) }
            title.isEnabled = opening != row.url.absoluteString
            title.alphaValue = title.isEnabled ? 1 : 0.5
            let line = NSStackView(views: [key, title])
            line.spacing = 4
            return line
        case .status:
            guard !row.status.isEmpty else { return NSView() }
            let tag = TintTag(size: 11, weight: .semibold, radius: 5)
            tag.show(row.status, ProjectsHomePalette.pill(row.stage))
            return tag
        case .priority:
            let words = IconWords(gap: 6, font: .systemFont(ofSize: 12, weight: row.urgent ? .semibold : .regular),
                                  color: row.urgent ? Theme.palette.criticalText.nsColor : quiet), said = String(localized: "\(row.level.title) priority")
            words.show(.glyph(row.level.symbol, size: 10, weight: .bold, label: said), row.priority, tint: ProjectsHomePalette.priority(row.level))
            words.icon.widthAnchor.constraint(equalToConstant: 14).isActive = true
            words.icon.setAccessibilityElement(true)
            words.icon.toolTip = said
            return words
        case .pr where !row.pullRequest.isEmpty:
            let label = NSTextField.line(row.pullRequest, font: .monospacedSystemFont(ofSize: 11.5, weight: .regular), color: Theme.palette.accent.nsColor)
            label.toolTip = String(localized: "Open on this dashboard as \(row.pullRequest)")
            return label
        case .pr: return dash()
        case .session:
            // A dash for a page nothing is running on, so an empty cell reads as "no session"
            // rather than as a column that failed to draw.
            return sessionMark(row).map(AgentTag.init) ?? dash(String(localized: "No session"))
        case .labels: return labels(row.labels)
        case .project: return NSTextField.line(row.project, font: .monospacedSystemFont(ofSize: 11.5, weight: .regular), color: quiet)
        case .type, .reporter: return NSTextField.line(kind.value(row), font: small, color: quiet)
        }
    }
    private func dash(_ said: String? = nil) -> NSView {
        let label = NSTextField.line("—", font: .systemFont(ofSize: 12), color: Theme.palette.textTertiary.nsColor)
        label.toolTip = said
        if let said { label.cell?.setAccessibilityLabel(said) }
        return label
    }
    /// A ticket's labels. Jira labels carry no colour of their own; past two the rest go to the tooltip.
    private func labels(_ labels: [String]) -> NSView {
        let row = NSStackView(views: labels.prefix(2).map { label in
            let box = PaintedView(), words = NSTextField.line(label, font: .systemFont(ofSize: 11), color: Theme.palette.textSecondary.nsColor)
            box.radius = 4
            box.border = Theme.palette.border.nsColor
            words.pin(to: box, insets: NSEdgeInsets(top: 1.5, left: 4, bottom: 1.5, right: 4))
            return box
        })
        row.spacing = 6
        if labels.count > 2 {
            let more = NSTextField.line("+\(labels.count - 2)", font: .monospacedDigitSystemFont(ofSize: 11, weight: .regular), color: Theme.palette.textTertiary.nsColor)
            more.setContentCompressionResistancePriority(.required, for: .horizontal)
            row.addArrangedSubview(more)
        }
        row.toolTip = labels.joined(separator: ", ")
        return row
    }

    @objc private func openClicked() { if rows.indices.contains(table.clickedRow) { open(rows[table.clickedRow]) } }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36, rows.indices.contains(table.selectedRow) { open(rows[table.selectedRow]) } else { super.keyDown(with: event) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === table.headerView?.menu {
            menu.items = table.tableColumns.map { column in
                let fixed = column.identifier.rawValue == Column.ticket.rawValue
                return MenuCommand(column.title, on: !column.isHidden, enabled: !fixed) { [weak self] in
                    column.isHidden.toggle()
                    self?.table.sizeToFit()
                }
            }
        } else if rows.indices.contains(table.clickedRow) {
            let row = rows[table.clickedRow]
            menu.items = pageRowItems(hasSession: sessionMark(row) != nil, url: row.url) { [open] in open(row) }
        } else {
            menu.items = []
        }
    }
}

/// A row whose selection stays grey, so the colours on it read.
final class QuietRowView: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }
}

/// The room between whose tickets are shown and which of them.
private final class ChipGap: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 12, height: 28) }
}
