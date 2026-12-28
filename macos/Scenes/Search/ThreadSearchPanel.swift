import AppKit

/// The sidebar's Search, as Raycast Agents' action panel on its Threads tab: a glass card floating
/// over the window, its field with no border, chips under it for what to list, then the sections of
/// rows with a hairline between them. Return opens the highlighted row; Escape closes the panel.
final class ThreadSearchPanel: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let model: ThreadSearchViewModel
    /// It is as tall as what it lists; told when that changed.
    var resized: () -> Void = {}
    private let field: LineField
    private let card = Card(), shadow_ = Shadow()
    private let chips: [Chip]
    private let table = HoverTable(), scroll = NSScrollView()
    private let nothing = NSTextField.line(font: .systemFont(ofSize: 13), color: Theme.palette.textSecondary.nsColor)
    private let line = NSBox()
    private var rows: [Row] = []
    private var lit: SidebarDestination?
    /// What the list was last for: it goes to its top for another, and stays where it is as more comes for the same.
    private var asked: (query: String, scope: ThreadSearchViewModel.Scope)?
    private var observing: [Observing] = []

    private enum Row: Equatable { case rule, heading(String), thread(ThreadSearchItem, String?) }

    static let width: CGFloat = 500
    static let radius: CGFloat = 26
    /// Room around the card for its shadow, which it draws itself: a window's own shadow is taken
    /// from what it shows when it opens, before the glass is drawn, and came out a rectangle.
    static let shadowInset: CGFloat = 32
    private static let maxListHeight: CGFloat = 380
    /// The field, a line, the chips.
    private static let head: CGFloat = 40 + 1 + 34

    init(model: ThreadSearchViewModel) {
        self.model = model
        field = LineField(String(localized: "Search sessions and chats…"), identifier: "thread-search-field").plain()
        chips = ThreadSearchViewModel.Scope.allCases.map { scope in Chip(scope.title) { model.scope = scope } }
        super.init(frame: .zero)
        field.font = .systemFont(ofSize: 15)
        field.typed = { model.query = $0 }
        field.submitted = { model.openHighlighted() }
        field.escaped = { model.cancel() }
        field.keys = { command in
            switch command {
            case #selector(NSResponder.moveDown): model.move(1)
            case #selector(NSResponder.moveUp): model.move(-1)
            case #selector(NSResponder.insertTab):
                let all = ThreadSearchViewModel.Scope.allCases
                model.scope = all[((all.firstIndex(of: model.scope) ?? 0) + 1) % all.count]
            default: return false
            }
            return true
        }
        line.boxType = .separator
        line.alphaValue = 0.5
        setUpTable()
        ([shadow_, card] as [NSView]).forEach(addSubview)
        ([field, line, scroll, nothing] + chips).forEach(card.addSubview)
        observing = [
            Observing { [weak self] in self?.list() },
            Observing { [weak self] in self?.showChips() },
            Observing(changed: { model.highlighted }) { [weak self] in self?.light($0) },
            // Asked by the panel once it has the keyboard: asked as it appears, the field never took the cursor.
            Observing(reading: { model.focusRequests }) { [weak self] _ in self?.focus() },
        ]
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing.forEach { $0.end() } }
    override var isFlipped: Bool { true }
    /// The margin's clicks close the panel; the card takes its own, gaps included.
    override func mouseDown(with event: NSEvent) { model.cancel() }

    private func focus() { if window != nil { window?.makeFirstResponder(field) } }
    private func showChips() { for (chip, scope) in zip(chips, ThreadSearchViewModel.Scope.allCases) { chip.chosen = model.scope == scope } }

    // MARK: Its list

    private func setUpTable() {
        let column = NSTableColumn(identifier: .init("thread"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(String(localized: "Search"))
        table.over = { [weak self] row in
            guard let self, case .thread(let item, _)? = rows.indices.contains(row) ? rows[row] : nil else { return }
            model.highlighted = item.id
        }
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
    }

    private func list() {
        let sections = model.sections
        nothing.isHidden = !sections.isEmpty
        scroll.isHidden = sections.isEmpty
        nothing.stringValue = model.query.isEmpty ? String(localized: "No sessions or chats yet") : model.searchingContent ? String(localized: "Searching…") : String(localized: "No results")
        let next = sections.enumerated().flatMap { place, section in
            (place == 0 ? [] : [Row.rule]) + (section.title.map { [.heading($0)] } ?? []) + section.items.map { .thread($0, model.snippet(for: $0)) }
        }
        guard next != rows || rows.isEmpty else { return }
        rows = next
        let place = scroll.contentView.bounds.origin, same = asked.map { $0 == (model.query, model.scope) } ?? false
        asked = (model.query, model.scope)
        table.reloadData()
        layout_()
        // Where the person left it, if there is still that much of it: only another row lit scrolls it (`light`).
        let clip = scroll.contentView
        clip.scroll(to: same ? clip.constrainBoundsRect(NSRect(origin: place, size: clip.bounds.size)).origin : NSPoint(x: 0, y: -8))
        resized()
    }
    private func light(_ id: SidebarDestination?) {
        lit = id
        table.enumerateAvailableRowViews { row, index in
            guard let cell = row.view(atColumn: 0) as? ThreadCell, rows.indices.contains(index), case .thread(let item, _) = rows[index] else { return }
            cell.lit = item.id == id
        }
        guard let place = rows.firstIndex(where: { if case .thread(let item, _) = $0 { item.id == id } else { false } }) else { return }
        table.scrollRowToVisible(place)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .rule: 13
        case .heading: 25
        case .thread(_, let snippet): snippet == nil ? 36 : 50
        }
    }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .rule:
            let holder = NSView(), rule = NSBox()
            rule.boxType = .separator
            rule.alphaValue = 0.5
            rule.pin(to: holder, insets: NSEdgeInsets(top: 6, left: 16, bottom: 6, right: 16))
            return holder
        case .heading(let title):
            let holder = NSView()
            NSTextField.line(title, font: .systemFont(ofSize: 12), color: Theme.palette.textSecondary.nsColor)
                .pin(to: holder, insets: NSEdgeInsets(top: 4, left: 14, bottom: 6, right: 14))
            return holder
        case .thread(let item, let snippet):
            let cell = ThreadCell(item, snippet: snippet)
            cell.lit = item.id == lit
            return cell
        }
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { if case .thread = rows[row] { true } else { false } }
    /// Picked by a click, or by whoever works the app without one.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard rows.indices.contains(table.selectedRow), case .thread(let item, _) = rows[table.selectedRow] else { return }
        table.deselectAll(nil)
        model.open(item.destination)
    }

    // MARK: Its places

    private var listHeight: CGFloat {
        rows.isEmpty ? 52 : min(rows.indices.reduce(16) { $0 + tableView(table, heightOfRow: $1) }, Self.maxListHeight)
    }
    override var fittingSize: NSSize {
        NSSize(width: Self.width + 2 * Self.shadowInset, height: Self.head + listHeight + 2 * Self.shadowInset)
    }
    override func layout() { super.layout(); layout_() }
    private func layout_() {
        let size = fittingSize
        card.frame = NSRect(x: Self.shadowInset, y: Self.shadowInset, width: Self.width, height: size.height - 2 * Self.shadowInset)
        shadow_.frame = NSRect(origin: .zero, size: size)
        shadow_.card = card.frame
        let tall = ceil(field.fittingSize.height)
        field.frame = NSRect(x: 14, y: (40 - tall) / 2, width: Self.width - 28, height: tall)
        line.frame = NSRect(x: 0, y: 40, width: Self.width, height: 1)
        var x: CGFloat = 8
        for chip in chips {
            chip.frame = NSRect(x: x, y: 49, width: chip.intrinsicContentSize.width, height: 24)
            x = chip.frame.maxX + 4
        }
        scroll.frame = NSRect(x: 0, y: Self.head, width: Self.width, height: listHeight)
        table.tableColumns.first?.width = Self.width
        nothing.frame = NSRect(x: 14, y: Self.head + 17, width: Self.width - 28, height: 18)
    }

    /// Liquid Glass, the card the panel floats as.
    private final class Card: NSView {
        override var isFlipped: Bool { true }
        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.cornerRadius = ThreadSearchPanel.radius
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = true
            let glass = NSGlassEffectView()
            glass.cornerRadius = ThreadSearchPanel.radius
            glass.fill(self)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func mouseDown(with event: NSEvent) {}
    }

    /// The card's shadow, all round it and none under its glass.
    private final class Shadow: NSView {
        private let hole = CAShapeLayer()
        var card = NSRect.zero { didSet { if card != oldValue { show() } } }
        override var isFlipped: Bool { true }
        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.shadowColor = .black
            layer?.shadowOpacity = 0.22
            layer?.shadowRadius = 20
            layer?.shadowOffset = CGSize(width: 0, height: 10)
            hole.fillRule = .evenOdd
            layer?.mask = hole
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        private func show() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let shape = CGPath(roundedRect: card, cornerWidth: ThreadSearchPanel.radius, cornerHeight: ThreadSearchPanel.radius, transform: nil)
            layer?.shadowPath = shape
            let round = CGMutablePath()
            round.addRect(bounds)
            round.addPath(shape)
            hole.frame = bounds
            hole.path = round
            CATransaction.commit()
        }
    }

    private final class Chip: NSButton {
        private let press: () -> Void
        private let face = PaintedView()
        var chosen = false { didSet { show() } }
        private let words: String

        init(_ words: String, press: @escaping () -> Void) {
            self.words = words
            self.press = press
            super.init(frame: .zero)
            isBordered = false
            setButtonType(.momentaryChange)
            refusesFirstResponder = true
            face.radius = 12
            face.fill(self)
            target = self
            action = #selector(pressed)
            show()
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        @objc private func pressed() { press() }
        override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
        override var intrinsicContentSize: NSSize { NSSize(width: ceil(attributedTitle.size().width) + 16, height: 24) }
        private func show() {
            face.color = chosen ? .wash(0.08) : nil
            attributedTitle = NSAttributedString(string: words, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: chosen ? NSColor.labelColor : Theme.palette.textSecondary.nsColor])
            describe(words)
            for element in [self, cell].compactMap({ $0 as? any NSAccessibilityProtocol }) { element.setAccessibilityValue(chosen ? 1 : 0) }
        }
    }

    /// Tells which row the pointer is over as it moves, and not as rows move under it.
    private final class HoverTable: NSTableView {
        var over: (Int) -> Void = { _ in }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            guard !trackingAreas.contains(where: { $0.options.contains(.mouseMoved) }) else { return }
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        }
        override func mouseMoved(with event: NSEvent) { over(row(at: convert(event.locationInWindow, from: nil))) }
    }
}

private final class ThreadCell: NSTableCellView {
    private let plate = PaintedView()
    var lit = false { didSet { plate.color = lit ? .wash(0.08) : nil } }

    /// `snippet` is what its conversation said, with the words typed, when that is what matched.
    init(_ item: ThreadSearchItem, snippet: String?) {
        super.init(frame: .zero)
        plate.radius = 10
        plate.layer?.cornerCurve = .continuous
        plate.pin(to: self, insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: item.kind == .chat ? "bubble.left" : "terminal", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        icon.contentTintColor = .labelColor
        icon.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let words = NSStackView(views: [NSTextField.line(item.title, font: .systemFont(ofSize: 13))]), quiet = Theme.palette.textSecondary.nsColor
        words.orientation = .vertical
        words.alignment = .leading
        words.spacing = 2
        if let snippet { words.addArrangedSubview(NSTextField.line(snippet, font: .systemFont(ofSize: 12), color: quiet, cut: .byTruncatingMiddle)) }
        let project = NSTextField.line(item.project, font: .systemFont(ofSize: 12), color: quiet)
        project.setContentHuggingPriority(.required, for: .horizontal)
        project.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        project.isHidden = item.project.isEmpty
        let row = NSStackView(views: [icon, words, project])
        row.spacing = 8
        row.setCustomSpacing(12, after: words)
        row.detachesHiddenViews = true
        row.give(words)
        row.pin(to: plate, insets: NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8))
        setAccessibilityIdentifier("thread-search-row")
        setAccessibilityLabel([item.title, snippet, item.project].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

extension ThreadSearchViewModel.Scope {
    var title: String {
        switch self {
        case .all: String(localized: "All")
        case .sessions: String(localized: "Sessions")
        case .chats: String(localized: "Chats")
        }
    }
}
