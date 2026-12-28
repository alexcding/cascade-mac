import AppKit

/// A sprint board's columns and cards. Its filters live with its host, Projects' Board tab.
final class WebBoardView: NSView {
    private final class Row: NSView { override var isFlipped: Bool { true } }
    private enum Face: Equatable { case loading, note(String), columns }
    private let model: WebBoardViewModel
    private let words = ColumnStack(spacing: 10)
    private let failure = NSTextField.note(color: Theme.palette.warn.nsColor, selectable: true)
    private let error = NSTextField.note(color: Theme.palette.warn.nsColor, selectable: true)
    private let notice = NSTextField.note(font: .preferredFont(forTextStyle: .callout), color: Theme.palette.textSecondary.nsColor)
    private let scroll = NSScrollView()
    private let row = Row()
    private var columns: [BoardColumnView] = []
    private var note: NSView?
    private var face: Face?
    private var observing: Observing?
    override var isFlipped: Bool { true }

    init(model: WebBoardViewModel) {
        self.model = model
        super.init(frame: .zero)
        [failure, error, notice].forEach { words.add($0) }
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = row
        scroll.contentView.postsFrameChangedNotifications = true
        addSubview(words)
        addSubview(scroll)
        words.translatesAutoresizingMaskIntoConstraints = true
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    private func update() {
        let empty = model.emptyMessage
        for (label, text) in [(failure, model.navigation.error), (error, model.error == empty ? nil : model.error), (notice, model.notice)] {
            label.stringValue = text ?? ""
            label.isHidden = text == nil
        }
        let next: Face = model.snapshot == nil ? (model.loading ? .loading : .note(String(localized: "No Active Sprint"))) : empty.map(Face.note) ?? .columns
        if next != face {
            face = next
            note?.removeFromSuperview()
            note = switch next {
            case .loading: Self.waiting()
            case .note(let text): Self.blank(text)
            case .columns: nil
            }
            if let note { addSubview(note) }
            scroll.isHidden = next != .columns
        }
        let groups = next == .columns ? model.groups : []
        if columns.map(\.id) != groups.map(\.id) {
            columns.forEach { $0.removeFromSuperview() }
            columns = groups.map { BoardColumnView(model: model, id: $0.id) }
            columns.forEach(row.addSubview)
        }
        for (column, group) in zip(columns, groups) { column.show(group) }
        needsLayout = true
    }

    private static func waiting() -> NSView {
        let spinner = NSProgressIndicator.small()
        spinner.turn(true)
        let stack = NSStackView(views: [spinner, NSTextField.line(String(localized: "Loading…"), color: .secondaryLabelColor)])
        stack.orientation = .vertical
        return centred(stack)
    }
    private static func blank(_ text: String) -> NSView {
        let icon = NSImageView(), title = NSTextField.note(text, font: .systemFont(ofSize: 17, weight: .bold), color: .secondaryLabelColor)
        icon.image = .glyph("rectangle.3.group", size: 34)
        icon.contentTintColor = .secondaryLabelColor
        icon.setAccessibilityElement(false)
        title.alignment = .center
        title.preferredMaxLayoutWidth = 420
        let stack = NSStackView(views: [icon, title])
        stack.orientation = .vertical
        stack.spacing = 12
        return centred(stack)
    }
    private static func centred(_ part: NSView) -> NSView {
        let place = NSView()
        part.translatesAutoresizingMaskIntoConstraints = false
        place.addSubview(part)
        NSLayoutConstraint.activate([part.centerXAnchor.constraint(equalTo: place.centerXAnchor), part.centerYAnchor.constraint(equalTo: place.centerYAnchor)])
        return place
    }

    override func layout() {
        super.layout()
        words.setFrameSize(NSSize(width: bounds.width, height: words.frame.height))
        let said = [failure, error, notice].contains { !$0.isHidden }, top = said ? ceil(words.fittingSize.height) + 10 : 0
        words.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, top - 10))
        let rest = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        note?.frame = rest
        scroll.frame = rest
        let width = CGFloat(columns.count) * (BoardColumnView.width + 12) - 12, height = scroll.contentSize.height
        row.setFrameSize(NSSize(width: max(width, scroll.contentSize.width), height: height))
        for (index, column) in columns.enumerated() {
            column.frame = NSRect(x: CGFloat(index) * (BoardColumnView.width + 12), y: 0, width: BoardColumnView.width, height: max(0, height - 8))
        }
    }
}

/// One of the board's columns: its cards, or, while a card is dragged, a place to drop it for each of its statuses.
private final class BoardColumnView: PaintedView, NSTableViewDataSource, NSTableViewDelegate {
    static let width: CGFloat = 280
    let id: Int
    private let model: WebBoardViewModel
    private let name = NSTextField.line(font: .preferredFont(forTextStyle: .headline))
    private let count = NSTextField.line(font: .monospacedDigitSystemFont(ofSize: 13, weight: .regular), color: Theme.palette.textTertiary.nsColor)
    private let line = PaintedView(Theme.palette.border.nsColor)
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private var tickets: [Ticket] = []
    private var zones: [BoardDropZone] = []
    private var drag: UUID?

    init(model: WebBoardViewModel, id: Int) {
        self.model = model
        self.id = id
        super.init(.quaternarySystemFill)
        radius = 10
        table.addTableColumn(NSTableColumn(identifier: .init("card")))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.refusesFirstResponder = true
        table.rowHeight = BoardCard.height
        table.intercellSpacing = NSSize(width: 0, height: 8)
        table.dataSource = self
        table.delegate = self
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        // The cards stay mounted under the drop zones: the table is where the drag started from.
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets.bottom = 30
        scroll.documentView = table
        [name, count, line, scroll].forEach(addSubview)
    }

    func show(_ group: BoardGroup) {
        name.stringValue = group.name
        count.stringValue = "\(group.total)"
        let next = group.lanes.flatMap(\.tickets)
        if next.map(\.key) != tickets.map(\.key) { tickets = next; table.reloadData() } else { tickets = next }
        // Reads what a card shows whether or not it is made yet, so a change always comes back here.
        _ = (model.busy, model.assignees.count, model.columns, model.siteURL, model.account)
        table.enumerateAvailableRowViews { row, index in
            if tickets.indices.contains(index) { (row.view(atColumn: 0) as? BoardCard)?.show(tickets[index]) }
        }
        let dragging = model.draggingKey != nil
        // A lane with no status name can't be a transition target, so an empty one
        // is hidden. "Other" holds cards and stays, and a drop there is refused
        // with a pointer to the move menu, as on the old board.
        let lanes = dragging ? group.lanes.filter { !$0.status.isEmpty || !$0.tickets.isEmpty } : []
        if zones.map(\.lane.id) != lanes.map(\.id) {
            zones.forEach { $0.removeFromSuperview() }
            zones = lanes.map { BoardDropZone(model: model, lane: $0, labelled: group.isGrouped) }
            zones.forEach(addSubview)
        }
        for (zone, lane) in zip(zones, lanes) { zone.show(lane) }
        scroll.alphaValue = dragging ? 0 : 1
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let height = ceil(name.fittingSize.height), number = ceil(count.fittingSize.width)
        name.frame = NSRect(x: 8, y: 10, width: Self.width - 28 - number, height: height)
        count.frame = NSRect(x: Self.width - 8 - number, y: 10, width: number, height: height)
        line.frame = NSRect(x: 10, y: 10 + height + 5, width: Self.width - 20, height: 1)
        let top = line.frame.maxY + 8, tall = max(0, bounds.height - top - 10)
        scroll.frame = NSRect(x: 10, y: top, width: Self.width - 20, height: tall)
        table.tableColumns[0].width = scroll.contentSize.width
        let each = max(40, (tall - 8 * CGFloat(zones.count - 1)) / CGFloat(max(1, zones.count)))
        for (index, zone) in zones.enumerated() { zone.frame = NSRect(x: 10, y: top + CGFloat(index) * (each + 8), width: Self.width - 20, height: each) }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { tickets.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard tickets.indices.contains(row) else { return nil }
        let card = tableView.makeView(withIdentifier: BoardCard.kind, owner: nil) as? BoardCard ?? BoardCard(model: model)
        card.show(tickets[row])
        return card
    }
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        tickets.indices.contains(row) ? tickets[row].key as NSString : nil
    }
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt point: NSPoint, forRowIndexes rows: IndexSet) {
        guard let row = rows.first, tickets.indices.contains(row) else { return }
        model.beginDrag(tickets[row])
        drag = model.dragID
    }
    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        if let drag { model.endDrag(drag) }
        drag = nil
    }
}

/// One status while a card is being dragged: an equal-height labelled target, ringed in the
/// accent colour while the pointer is over it.
private final class BoardDropZone: NSView {
    private(set) var lane: BoardLane
    private let model: WebBoardViewModel
    private let labelled: Bool
    private let title = NSTextField.line()
    private let count = NSTextField.line(font: .monospacedDigitSystemFont(ofSize: 10, weight: .regular))
    private var targeted = false
    override var isFlipped: Bool { true }

    init(model: WebBoardViewModel, lane: BoardLane, labelled: Bool) {
        self.model = model
        self.lane = lane
        self.labelled = labelled
        super.init(frame: .zero)
        [title, count].forEach { $0.setAccessibilityElement(false); addSubview($0) }
        count.isHidden = !labelled
        registerForDraggedTypes([.string])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Move to \(lane.status.isEmpty ? String(localized: "unmapped status") : lane.status)"))
        show(lane)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ lane: BoardLane) {
        self.lane = lane
        targeted = model.dropTarget == lane.id
        let tint = targeted ? Theme.palette.accent.nsColor : Theme.palette.textTertiary.nsColor, name = lane.status.isEmpty ? "—" : lane.status
        title.attributedStringValue = labelled
            ? NSAttributedString(string: name.uppercased(), attributes: [.font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: tint, .kern: 0.4])
            : NSAttributedString(string: name, attributes: [.font: NSFont.preferredFont(forTextStyle: .callout), .foregroundColor: tint])
        count.stringValue = "\(lane.tickets.count)"
        count.textColor = tint
        needsLayout = true
        needsDisplay = true
    }
    private var target: NSRect { labelled ? NSRect(x: 0, y: 19, width: bounds.width, height: max(0, bounds.height - 19)) : bounds }
    override func layout() {
        super.layout()
        let size = title.fittingSize, number = count.fittingSize
        title.frame = labelled ? NSRect(x: 1, y: 0, width: max(0, bounds.width - number.width - 8), height: size.height)
            : NSRect(x: max(0, (bounds.width - size.width) / 2), y: (bounds.height - size.height) / 2, width: min(ceil(size.width), bounds.width), height: size.height)
        count.frame = NSRect(x: bounds.width - 1 - number.width, y: 0, width: number.width, height: number.height)
    }
    override func draw(_ dirty: NSRect) {
        let inset: CGFloat = targeted ? 1 : 0.5, path = NSBezierPath(roundedRect: target.insetBy(dx: inset, dy: inset), xRadius: 8, yRadius: 8)
        if targeted {
            Theme.palette.accentBackground.nsColor.setFill()
            path.fill()
            path.lineWidth = 2
            Theme.palette.accent.nsColor.setStroke()
        } else {
            path.setLineDash([4, 3], count: 2, phase: 0)
            Theme.palette.border.nsColor.setStroke()
        }
        path.stroke()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { model.target(lane, true); return .move }
    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { .move }
    override func draggingExited(_ sender: (any NSDraggingInfo)?) { model.target(lane, false) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard let key = sender.draggingPasteboard.string(forType: .string) else { model.endDrag(); return false }
        return model.drop(key, on: lane)
    }
}

/// A ticket: its summary on three lines, whatever it needs, then its type, key, priority, session and assignee.
private final class BoardCard: NSTableCellView {
    static let kind = NSUserInterfaceItemIdentifier("board-card")
    private static let font = NSFont.systemFont(ofSize: 13, weight: .medium)
    private static let summaryHeight = ceil(NSLayoutManager().defaultLineHeight(for: font)) * 3
    static let height = 11 + summaryHeight + 10 + 20 + 11
    private let model: WebBoardViewModel
    private var ticket: Ticket?
    private let face = PaintedView(.windowBackgroundColor)
    private let summary = NSTextField.note(font: BoardCard.font)
    private let foot = NSStackView()
    private let mover = PaintedView(.windowBackgroundColor)
    private var shown: (ticket: Ticket, mark: PageSessionMark?, mine: Bool)?
    override var isFlipped: Bool { true }

    init(model: WebBoardViewModel) {
        self.model = model
        super.init(frame: .zero)
        identifier = Self.kind
        face.radius = 8
        face.border = Theme.palette.border.nsColor
        face.fill(self)
        summary.maximumNumberOfLines = 3
        summary.cell?.truncatesLastVisibleLine = true
        foot.clips()
        foot.spacing = 4
        let button = GlyphButton("arrow.left.arrow.right", size: 10, side: 20, label: String(localized: "Move to status")) { [weak self] in
            guard let self else { return }
            NSMenu(items: moves()).drop(under: mover)
        }
        button.contentTintColor = Theme.palette.textTertiary.nsColor
        mover.radius = 5
        button.fill(mover)
        mover.isHidden = true
        [summary, foot, mover].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ ticket: Ticket) {
        self.ticket = ticket
        alphaValue = model.draggingKey == ticket.key ? 0.5 : model.busy.contains(ticket.key) ? 0.55 : 1
        let mark = model.sessionMark(ticket), mine = model.isMine(ticket)
        if let shown, shown.ticket == ticket, shown.mark == mark, shown.mine == mine { return }
        shown = (ticket, mark, mine)
        summary.stringValue = ticket.summary ?? ""
        setAccessibilityLabel("\(ticket.key), \(ticket.summary ?? "")")
        foot.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let key = TextPress(ticket.key, font: .monospacedDigitSystemFont(ofSize: 10, weight: .medium), color: Theme.palette.textSecondary.nsColor) { [model] in model.open(ticket) }
        key.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        let parts: [NSView?] = [type(ticket.type), key, BoardPriorityMark(ticket.priority), mark.map(session), spacer,
                                BoardAvatar(name: ticket.assignee, mine: mine) { [weak self] in self?.people() ?? [] }]
        parts.compactMap { $0 }.forEach(foot.addArrangedSubview)
        needsLayout = true
    }
    /// The Jira issue-type glyph, coloured by type. Unknown types fall back to their name.
    private func type(_ type: String?) -> NSView? {
        guard let type, !type.isEmpty else { return nil }
        let palette = Theme.palette
        let mark: (symbol: String, color: NSColor)? = switch type.lowercased().trimmingCharacters(in: .whitespaces) {
        case "story": ("bookmark", palette.success.nsColor)
        case "bug": ("ladybug", palette.danger.nsColor)
        case "task", "sub-task", "subtask": ("checkmark.square", palette.accent.nsColor)
        case "epic": ("bolt", palette.merged.nsColor)
        default: nil
        }
        guard let mark else { return NSTextField.line(type, font: .systemFont(ofSize: 10), color: palette.textTertiary.nsColor) }
        let icon = NSImageView()
        icon.image = .glyph(mark.symbol, size: 11, weight: .medium, label: type)
        icon.contentTintColor = mark.color
        icon.toolTip = type
        return icon
    }
    /// The agent of the ticket's session. Grey like the sidebar at rest: the card's colour belongs to its status, not its agent.
    private func session(_ mark: PageSessionMark) -> NSView {
        let glyph = NSTextField.line(mark.glyph, font: mark.glyphFont, color: .secondaryLabelColor)
        glyph.toolTip = mark.label
        glyph.cell?.setAccessibilityLabel(mark.label)
        glyph.setContentCompressionResistancePriority(.required, for: .horizontal)
        return glyph
    }

    private func moves() -> [NSMenuItem] {
        guard let ticket else { return [] }
        return model.columns.filter { $0 != ticket.status }.map { status in MenuCommand(status) { [model] in model.move(ticket, to: status) } }
    }
    private func people() -> [NSMenuItem] {
        guard let ticket else { return [] }
        return [MenuCommand(String(localized: "Unassigned")) { [model] in model.assign(ticket, to: "") }, .separator()]
            + model.assignees.map { person in MenuCommand(person.name) { [model] in model.assign(ticket, to: person.id) } }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let ticket else { return nil }
        let move = NSMenuItem(title: String(localized: "Move To"), action: nil, keyEquivalent: "")
        move.submenu = NSMenu(items: moves())
        return NSMenu(items: pageRowItems(hasSession: model.sessionMark(ticket) != nil, url: model.browserURL(ticket)) { [model] in model.open(ticket) } + [.separator(), move])
    }
    override func mouseEntered(with event: NSEvent) { hover(true) }
    override func mouseExited(with event: NSEvent) { hover(false) }
    override func prepareForReuse() { super.prepareForReuse(); hover(false) }
    private func hover(_ on: Bool) {
        mover.isHidden = !on
        face.border = on ? Theme.palette.textTertiary.nsColor : Theme.palette.border.nsColor
    }
    override func layout() {
        super.layout()
        summary.frame = NSRect(x: 10, y: 11, width: max(0, bounds.width - 38), height: Self.summaryHeight)
        foot.frame = NSRect(x: 12, y: bounds.height - 31, width: max(0, bounds.width - 24), height: 20)
        mover.frame = NSRect(x: bounds.width - 26, y: 6, width: 20, height: 20)
    }
}

/// Initials in a circle; a dashed "+" when unassigned; accent-tinted when the ticket is mine. Pressed, it offers who to give it to.
private final class BoardAvatar: HoverTile {
    private let name: String, mine: Bool
    private let items: () -> [NSMenuItem]

    init(name: String?, mine: Bool, items: @escaping () -> [NSMenuItem]) {
        self.name = (name ?? "").trimmingCharacters(in: .whitespaces)
        self.mine = mine
        self.items = items
        super.init(radius: 10)
        rest = self.name.isEmpty ? nil : mine ? Theme.palette.accentBackground.nsColor : Theme.palette.surfaceHover.nsColor
        over = rest ?? .clear
        let mark = Drawn { [weak self] in self?.paint($0) }
        mark.fill(self)
        toolTip = name.map { String(localized: "Assigned to \($0)") } ?? String(localized: "Assign")
        describe(name.map { String(localized: "Assignee \($0)") } ?? String(localized: "Assign"))
        setAccessibilityRole(.popUpButton)
    }
    static func initials(_ name: String) -> String {
        let parts = name.split(whereSeparator: \.isWhitespace)
        guard let first = parts.first else { return "?" }
        let second = parts.count > 1 ? parts[parts.count - 1].prefix(1) : first.dropFirst().prefix(1)
        return (first.prefix(1) + second).uppercased()
    }
    private func paint(_ rect: NSRect) {
        let tint = name.isEmpty ? Theme.palette.textTertiary.nsColor : mine ? Theme.palette.accent.nsColor : Theme.palette.textSecondary.nsColor
        if name.isEmpty {
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            ring.setLineDash([2, 2], count: 2, phase: 0)
            tint.setStroke()
            ring.stroke()
        }
        let words = NSAttributedString(string: name.isEmpty ? "+" : Self.initials(name), attributes: [
            .font: NSFont.systemFont(ofSize: name.isEmpty ? 11 : 9, weight: .bold), .foregroundColor: tint])
        let size = words.size()
        words.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 20, height: 20) }
    override func press() { NSMenu(items: items()).drop(under: self) }
}

/// Stacked chevrons: three for high (red), two for medium (amber), one for low (grey).
private final class BoardPriorityMark: Drawn {
    static func level(_ priority: String?) -> Int {
        let value = (priority ?? "").lowercased()
        // Highest/lowest are checked through the high/low words they contain.
        if ["highest", "high", "blocker", "critical", "urgent", "major"].contains(where: value.contains) { return 3 }
        if ["medium", "normal"].contains(where: value.contains) { return 2 }
        if ["lowest", "low", "minor", "trivial"].contains(where: value.contains) { return 1 }
        return 0
    }
    init?(_ priority: String?) {
        let level = Self.level(priority)
        guard level > 0 else { return nil }
        // Each chevron is 6 wide by 3 tall on a 14 grid, stacked 3 apart and centred vertically.
        super.init { rect in
            let unit = min(rect.width, rect.height) / 14, top = (14 - (3 + 3 * CGFloat(level - 1))) / 2, path = NSBezierPath()
            for index in 0 ..< level {
                let y = top + 3 * CGFloat(index)
                path.move(to: NSPoint(x: 4 * unit, y: (y + 3) * unit))
                path.line(to: NSPoint(x: 7 * unit, y: y * unit))
                path.line(to: NSPoint(x: 10 * unit, y: (y + 3) * unit))
            }
            path.lineWidth = 1.7
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            (level == 3 ? Theme.palette.danger : level == 2 ? Theme.palette.warn : Theme.palette.textTertiary).nsColor.setStroke()
            path.stroke()
        }
        let said = String(localized: "\(priority ?? "") priority")
        toolTip = said
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(said)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: 13, height: 13) }
}

/// A small mark drawn by a closure, from its top left.
private class Drawn: NSView {
    private let paint: (NSRect) -> Void
    override var isFlipped: Bool { true }
    init(_ paint: @escaping (NSRect) -> Void) {
        self.paint = paint
        super.init(frame: .zero)
        setAccessibilityElement(false)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ dirty: NSRect) { paint(bounds) }
}
