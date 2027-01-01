import AppKit

/// What `/` and `@` offer, over the box. It is drawn there, not a window: the text keeps the keyboard, whose
/// arrows, Return and Tab the menu's owner answers with the row they are on.
final class ComposerSuggestions: NSView, NSTableViewDataSource, NSTableViewDelegate {
    typealias Menu = ChatPageComposer.Menu
    private enum Line: Equatable { case heading(String), row(Menu.Row) }

    private let highlight: (Menu.Row) -> Void, pick: (Menu.Row) -> Void
    private let face = PanelFace(radius: 14)
    private let scroll = NSScrollView(), table = Rows()
    private let status = NSTextField.line(font: .systemFont(ofSize: 12), color: Theme.palette.chatPanelMuted.nsColor)
    private let footer = NSTextField.line(font: .systemFont(ofSize: 11), color: Theme.palette.chatPanelMuted.nsColor)
    private let rule = PaintedView(Theme.palette.chatPanelBorder.nsColor)
    private var lines: [Line] = []
    private var active: String?
    private var applying = false
    /// Where the pointer was last: rows moving under a still one highlight nothing.
    private var pointer: NSPoint?
    private static let tallest: CGFloat = 288, rowHeight: CGFloat = 31, headingHeight: CGFloat = 23

    init(highlight: @escaping (Menu.Row) -> Void, pick: @escaping (Menu.Row) -> Void) {
        self.highlight = highlight
        self.pick = pick
        super.init(frame: .zero)
        isHidden = true
        table.addTableColumn(NSTableColumn(identifier: .init("row")))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.refusesFirstResponder = true
        table.dataSource = self
        table.delegate = self
        table.moved = { [weak self] row, place in self?.moved(to: row, at: place) }
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        face.fill(self)
        [scroll, status, rule, footer].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("chat-composer-menu")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ menu: Menu?) {
        isHidden = menu == nil
        guard let menu else { lines = []; active = nil; pointer = nil; table.reloadData(); return }
        let next = menu.groups.flatMap { group in (group.label.map { [Line.heading($0)] } ?? []) + group.rows.map(Line.row) }
        status.stringValue = menu.status ?? ""
        status.isHidden = menu.status == nil
        scroll.isHidden = menu.status != nil
        footer.stringValue = menu.footer ?? ""
        footer.isHidden = menu.footer == nil
        rule.isHidden = menu.footer == nil
        let moved = active != menu.activeId, changed = next != lines
        active = menu.activeId
        if changed {
            lines = next
            applying = true
            table.reloadData()
            applying = false
        } else if moved {
            table.enumerateAvailableRowViews { _, row in (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? Cell).map { fill($0, row) } }
        }
        superview?.needsLayout = true
        needsLayout = true
        guard moved || changed, let row = lines.firstIndex(where: { if case .row(let row) = $0 { row.id == active } else { false } }) else { return }
        layoutSubtreeIfNeeded()
        table.scrollRowToVisible(row)
    }

    private var listHeight: CGFloat {
        guard status.isHidden else { return 40 }
        let rows = lines.reduce(12) { height, line in if case .heading = line { height + Self.headingHeight } else { height + Self.rowHeight } }
        return min(rows, Self.tallest)
    }
    var height: CGFloat { listHeight + (footer.isHidden ? 0 : 30) }

    override func layout() {
        super.layout()
        let list = NSRect(x: 0, y: 0, width: bounds.width, height: listHeight)
        scroll.frame = list
        table.tableColumns[0].width = list.width
        let tall = ceil(status.fittingSize.height), foot = ceil(footer.fittingSize.height)
        status.frame = NSRect(x: 14, y: list.midY - tall / 2, width: max(0, bounds.width - 28), height: tall)
        rule.frame = NSRect(x: 0, y: list.maxY, width: bounds.width, height: 1)
        footer.frame = NSRect(x: 14, y: list.maxY + 15 - foot / 2, width: max(0, bounds.width - 28), height: foot)
    }

    private func moved(to row: Int, at place: NSPoint) {
        defer { pointer = place }
        guard let pointer, pointer != place, lines.indices.contains(row), case .row(let row) = lines[row] else { return }
        highlight(row)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { lines.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { if case .heading = lines[row] { Self.headingHeight } else { Self.rowHeight } }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { if case .row = lines[row] { true } else { false } }
    /// Choosing a row, with a press or as voice control does, is picking it: nothing stays selected.
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying, lines.indices.contains(table.selectedRow), case .row(let row) = lines[table.selectedRow] else { return }
        applying = true
        table.deselectAll(nil)
        applying = false
        pick(row)
    }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        switch lines[row] {
        case .heading(let text):
            let holder = NSView(), label = NSTextField.line(text, font: .systemFont(ofSize: 11, weight: .medium), color: Theme.palette.chatPanelMuted.nsColor)
            label.translatesAutoresizingMaskIntoConstraints = false
            holder.addSubview(label)
            NSLayoutConstraint.activate([label.leadingAnchor.constraint(equalTo: holder.leadingAnchor, constant: 16), label.bottomAnchor.constraint(equalTo: holder.bottomAnchor, constant: -2),
                                         label.trailingAnchor.constraint(lessThanOrEqualTo: holder.trailingAnchor, constant: -16)])
            return holder
        case .row(let item):
            let id = NSUserInterfaceItemIdentifier("row"), cell = tableView.makeView(withIdentifier: id, owner: nil) as? Cell ?? Cell(id)
            cell.show(item)
            fill(cell, row)
            return cell
        }
    }
    private func fill(_ cell: Cell, _ row: Int) {
        guard lines.indices.contains(row), case .row(let item) = lines[row] else { return }
        cell.face.color = item.id == active ? Theme.palette.surfaceHover.nsColor : nil
        cell.setAccessibilitySelected(item.id == active)
    }

    private final class Rows: NSTableView {
        var moved: (Int, NSPoint) -> Void = { _, _ in }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.filter { $0.owner === self && $0.options.contains(.mouseMoved) }.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        }
        override func mouseMoved(with event: NSEvent) { tell(event) }
        override func mouseEntered(with event: NSEvent) { tell(event) }
        private func tell(_ event: NSEvent) { moved(row(at: convert(event.locationInWindow, from: nil)), event.locationInWindow) }
    }

    private final class Cell: NSTableCellView {
        let face = PaintedView()
        private let icon = NSImageView()
        private let title = NSTextField.line(font: .systemFont(ofSize: 13), color: Theme.palette.chatPanelText.nsColor)
        private let detail = NSTextField.line(font: .systemFont(ofSize: 12), color: Theme.palette.chatPanelMuted.nsColor)
        private let trailing = NSTextField.line(font: .systemFont(ofSize: 12), color: Theme.palette.chatPanelMuted.nsColor, cut: .byTruncatingHead)

        init(_ id: NSUserInterfaceItemIdentifier) {
            super.init(frame: .zero)
            identifier = id
            face.radius = 8
            icon.setAccessibilityElement(false)
            [face, icon, title, detail, trailing].forEach(addSubview)
            textField = title
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override var isFlipped: Bool { true }

        func show(_ row: Menu.Row) {
            title.stringValue = row.title
            detail.stringValue = row.detail ?? ""
            trailing.stringValue = row.trailing ?? ""
            toolTip = row.notice ?? row.detail ?? row.title
            let file = row.kind == "path" && row.folder != true
            if file, let image = FileIconStore.shared.image(forFile: ((row.name ?? row.title) as NSString).lastPathComponent, light: !effectiveAppearance.isDark) {
                icon.image = image
                icon.imageScaling = .scaleProportionallyUpOrDown
                icon.contentTintColor = nil
            } else {
                icon.image = NSImage(systemSymbolName: file ? "doc" : ComposerSuggestions.symbol(row), accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 12, weight: .regular))
                icon.imageScaling = .scaleNone
                icon.contentTintColor = Theme.palette.chatPanelMuted.nsColor
            }
            needsLayout = true
        }
        override func layout() {
            super.layout()
            face.frame = NSRect(x: 6, y: 0, width: max(0, bounds.width - 12), height: bounds.height - 1)
            icon.frame = NSRect(x: 17, y: face.frame.midY - 7.5, width: 16, height: 15)
            func place(_ label: NSTextField, _ x: CGFloat, _ width: CGFloat) {
                let tall = ceil(label.fittingSize.height)
                label.frame = NSRect(x: x, y: face.frame.midY - tall / 2, width: max(0, width), height: tall)
            }
            let start: CGFloat = 42, end = bounds.width - 16
            let name = min(ceil(title.fittingSize.width), end - start)
            place(title, start, name)
            // The place a file is in keeps to its half, and what is said of a row takes the rest.
            let rest = max(0, end - start - name - 16)
            let far = trailing.stringValue.isEmpty ? 0 : min(ceil(trailing.fittingSize.width), detail.stringValue.isEmpty ? rest : rest / 2)
            place(trailing, end - far, far)
            place(detail, start + name + 8, rest - far)
        }
    }

    private static func symbol(_ row: Menu.Row) -> String {
        switch row.kind {
        case "path", "local-root": "folder"
        case "slash-command", "provider-native-command", ComposerCompletion.chatCommandKind:
            switch row.name {
            case "clear": "eraser"
            case "compact": "arrow.down.right.and.arrow.up.left"
            case "model": "cpu"
            case "fast": "bolt"
            case "plan": "checklist"
            case "debug": "ladybug"
            case "review": "eye"
            case "fork": "arrow.triangle.branch"
            case "status": "info.circle"
            default: "command"
            }
        case "fork-target": "arrow.triangle.branch"
        case "review-target": "eye"
        case "model": "cpu"
        case "plugin", "connector": "puzzlepiece.extension"
        case "thread": "bubble.left"
        case "skill": "sparkles"
        case "agent", "mate": "person"
        default: "circle"
        }
    }
}
