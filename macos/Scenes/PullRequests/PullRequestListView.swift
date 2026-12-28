import AppKit

private func words(_ size: CGFloat, _ weight: NSFont.Weight = .regular, _ color: NSColor, lines: Int = 1) -> NSTextField {
    let label = lines == 1 ? NSTextField(labelWithString: "") : NSTextField(wrappingLabelWithString: "")
    label.font = .systemFont(ofSize: size, weight: weight)
    label.textColor = color
    label.isSelectable = false
    label.maximumNumberOfLines = lines
    if lines == 1 { label.lineBreakMode = .byTruncatingTail } else { label.cell?.truncatesLastVisibleLine = true }
    return label
}

extension NSTextField {
    /// How tall its words are in `width`.
    func tall(in width: CGFloat) -> CGFloat {
        ceil(cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(1, width), height: .greatestFiniteMagnitude)).height ?? 0)
    }
}

/// The Pull Requests page's list: its tabs, search and filters, and the pull requests under them.
final class PullRequestListView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum Row: Equatable { case heading(String), pull(ListedPullRequest, place: String?) }

    private let model: PullRequestsViewModel
    private let tabs = PillBar(label: String(localized: "Pull Requests"), identifier: "pull-requests-tabs")
    private let field = NSSearchField()
    private lazy var sort = glyph("arrow.up.arrow.down", String(localized: "Sort"), "pull-requests-sort") { [weak self] in self?.sortMenu() }
    private lazy var filter = glyph("line.3.horizontal.decrease", String(localized: "Filter"), "pull-requests-filter") { [weak self] in self?.filterMenu() }
    private lazy var more = glyph("ellipsis", String(localized: "More"), "pull-requests-more") { [weak self] in self?.moreMenu() }
    private var chips: [CapsuleButton] = []
    private var chipNames: [String] = []
    private let warning = PullRequestWarning()
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let note = PullRequestNote()
    private let spinner = NSProgressIndicator()
    private var rows: [Row] = []
    private var measured: CGFloat = 0
    private var showing = false
    private var opening: DispatchWorkItem?
    private var observing: Observing?

    static let top: CGFloat = 61
    private static let left: CGFloat = 28, right: CGFloat = 16

    init(model: PullRequestsViewModel) {
        self.model = model
        super.init(frame: .zero)
        tabs.select = { [model] in PullRequestsFilter(rawValue: $0).map { model.select($0) } }
        field.placeholderString = String(localized: "Search or paste a PR link")
        field.controlSize = .large
        field.sendsSearchStringImmediately = true
        field.delegate = self
        // Its clear button tells the action alone.
        field.target = self
        field.action = #selector(searched)
        field.setAccessibilityIdentifier("pull-requests-search")
        table.addTableColumn(NSTableColumn(identifier: .init("pull")))
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(String(localized: "Pull Requests"))
        table.setAccessibilityIdentifier("pull-requests-list")
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 40, right: 0)
        scroll.documentView = table
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        [tabs, field, sort, filter, more, warning, scroll, note, spinner].forEach(addSubview)
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end(); opening?.cancel() }
    override var isFlipped: Bool { true }

    private func glyph(_ symbol: String, _ label: String, _ identifier: String, press: @escaping () -> Void) -> GlyphButton {
        GlyphButton(symbol, size: 14, weight: .medium, side: 28, label: label, identifier: identifier, press: press)
    }

    // MARK: What it shows

    private func update() {
        let counts = model.counts
        tabs.show(PullRequestsFilter.allCases.map { .init(id: $0.rawValue, title: $0.title, count: counts[$0]) }, selection: model.filter.rawValue)
        if field.stringValue != model.search { field.stringValue = model.search }
        filter.contentTintColor = model.options.narrows ? Theme.palette.accent.nsColor : nil

        let listed = model.listed, trouble = model.trouble
        let several = model.projects.count > 1 && model.chosenProjects.count != 1
        func row(_ item: ListedPullRequest) -> Row {
            let contexts = item.projectContexts
            return .pull(item, place: !several ? nil : contexts.count > 1 ? contexts.map(\.projectTitle).joined(separator: ", ") : item.projectTitle)
        }
        let pinned = listed.filter(\.isPinned), others = listed.filter { !$0.isPinned }
        var next = pinned.isEmpty ? [] : [Row.heading(String(localized: "Pinned"))] + pinned.map(row)
        if !pinned.isEmpty, !others.isEmpty { next.append(.heading(String(localized: "All"))) }
        next += others.map(row)
        showing = true
        if next != rows { rows = next; table.reloadData() }
        choose(model.opened?.pull)
        showing = false

        showChips()
        warning.text = [
            model.outdated ? String(localized: "The latest background refresh failed. Showing the last loaded items.") : nil,
            model.unavailable > 0 ? String(localized: "GitHub did not answer for every project. The rest are listed.") : nil,
            model.truncated > 0 && !listed.isEmpty ? String(localized: "Only the latest closed pull requests are listed. GitHub has more.") : nil,
        ].compactMap { $0 }.joined(separator: "\n")
        let waits = !model.loaded && trouble == nil && !model.projects.isEmpty
        if waits { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        note.isHidden = !listed.isEmpty || waits
        if !note.isHidden { showNote(trouble) }
        scroll.isHidden = listed.isEmpty
        needsLayout = true
    }

    private func showNote(_ trouble: PullRequestsViewModel.Trouble?) {
        let again = (String(localized: "Try Again"), { [model] in model.retry() })
        switch trouble {
        case _ where model.projects.isEmpty:
            note.show(String(localized: "No pull requests found"), String(localized: "Add a project with a GitHub repository to see its pull requests."))
        case .noCLI:
            note.show(String(localized: "GitHub CLI is required"), String(localized: "Pull requests are read through the gh CLI. Install it, then try again."), command: "brew install gh",
                      buttons: [(String(localized: "Install Guide"), { [model] in model.onAction(.openLink(URL(string: "https://cli.github.com/")!)) }), again])
        case .signedOut:
            note.show(String(localized: "Sign in to GitHub CLI"), String(localized: "Authenticate the GitHub CLI in a terminal, then retry."), command: "gh auth login", buttons: [again])
        case .rateLimited:
            note.show(String(localized: "GitHub rate limit reached"), String(localized: "GitHub answers again once its limit resets."), buttons: [again])
        case .other(let message):
            note.show(String(localized: "Pull requests could not be loaded"), message, buttons: [again])
        case nil where model.isFiltered:
            note.show(String(localized: "No pull requests found"), String(localized: "Try another filter, or clear them."),
                      buttons: [(String(localized: "Clear Filters"), { [model] in model.clearFilters() })])
        case nil:
            note.show(String(localized: "No pull requests found"), String(localized: "Nothing here in the repositories of your projects."))
        }
        note.copy = { [model] in model.onAction(.copy($0)) }
    }

    /// What narrows the list, each to take away.
    private func showChips() {
        let options = model.options, chosen = model.chosenProjects
        var wanted: [(name: String, remove: () -> Void)] = []
        if options.state != .open { wanted.append((options.state.title, { [model] in model.change { $0.state = .open } })) }
        for project in model.projects where chosen.contains(project.id) {
            wanted.append((project.name.isEmpty ? project.repo : project.name, { [model] in model.change { $0.projects.remove(project.id) } }))
        }
        for (label, _) in model.labels where options.labels.contains(label.name.lowercased()) {
            wanted.append((label.name, { [model] in model.change { $0.labels.remove(label.name.lowercased()) } }))
        }
        if !wanted.isEmpty { wanted.append((String(localized: "Clear"), { [model] in model.clearFilters() })) }
        if wanted.map(\.name) != chipNames {
            chips.forEach { $0.removeFromSuperview() }
            chipNames = wanted.map(\.name)
            chips = wanted.enumerated().map { index, chip in
                let last = index == wanted.count - 1
                let button = CapsuleButton(chip.name, symbol: last ? nil : "xmark", fontSize: 11)
                if !last { button.hint = String(localized: "Remove filter") }
                return button
            }
            chips.forEach(addSubview)
        }
        for (button, chip) in zip(chips, wanted) { button.press = chip.remove }
    }

    override func layout() {
        super.layout()
        let width = max(0, bounds.width - Self.left - Self.right)
        tabs.frame = NSRect(x: Self.left, y: 12, width: min(tabs.intrinsicContentSize.width, bounds.width - Self.left - 8), height: Theme.Size.toolbarControl)
        var y = Self.top + 4
        let buttons = [sort, filter, more], side: CGFloat = 28
        let taken = CGFloat(buttons.count) * side + 6
        let tall = max(field.intrinsicContentSize.height, 28)
        field.frame = NSRect(x: Self.left, y: y, width: max(0, width - taken), height: tall)
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: bounds.width - Self.right - CGFloat(buttons.count - index) * side, y: y + (tall - side) / 2, width: side, height: side)
        }
        y += tall + 10
        var x = Self.left
        for chip in chips {
            let wide = min(chip.intrinsicContentSize.width, width)
            if x > Self.left, x + wide > Self.left + width { x = Self.left; y += 28 }
            chip.frame = NSRect(x: x, y: y, width: wide, height: 24)
            x += wide + 6
        }
        if !chips.isEmpty { y += 32 }
        if !warning.isHidden {
            let tall = warning.tall(in: width)
            warning.frame = NSRect(x: Self.left, y: y, width: width, height: tall)
            y += tall + 8
        }
        // The rows' fill reaches a little past the words over it.
        scroll.frame = NSRect(x: Self.left - 10, y: y, width: width + 20, height: max(0, bounds.height - y))
        note.frame = NSRect(x: Self.left, y: y, width: width, height: max(0, bounds.height - y))
        spinner.frame = NSRect(x: bounds.midX - 8, y: y + 40, width: 16, height: 16)
        if measured != scroll.contentSize.width {
            measured = scroll.contentSize.width
            table.tableColumns[0].width = measured
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rows.count))
        }
    }

    // MARK: Menus

    private func sortMenu() {
        NSMenu(items: PullRequestsListOptions.Sort.allCases.map { sort in
            MenuCommand(sort.title, on: model.options.sort == sort) { [model] in model.change { $0.sort = sort } }
        }).drop(under: sort)
    }

    private func filterMenu() {
        let options = model.options
        var items: [NSMenuItem] = PullRequestsListOptions.State.allCases.map { state in
            MenuCommand(state.title, on: options.state == state) { [model] in model.change { $0.state = state } }
        }
        func submenu(_ title: String, _ symbol: String, _ under: [NSMenuItem]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.submenu = NSMenu(items: under)
            item.isEnabled = !under.isEmpty
            items.append(item)
        }
        items.append(.separator())
        submenu(String(localized: "Projects"), "folder", model.projects.map { project in
            MenuCommand(project.name.isEmpty ? project.repo : project.name, on: options.projects.contains(project.id)) { [model] in
                model.change { $0.projects.formSymmetricDifference([project.id]) }
            }
        })
        submenu(String(localized: "Labels"), "tag", model.labels.map { label, count in
            let key = label.name.lowercased()
            let item = MenuCommand(label.name, image: Self.dot(label.color), on: options.labels.contains(key)) { [model] in model.change { $0.labels.formSymmetricDifference([key]) } }
            item.badge = NSMenuItemBadge(count: count)
            return item
        })
        items += [.separator(), MenuCommand(String(localized: "Clear Filters"), enabled: model.isFiltered) { [model] in model.clearFilters() }]
        NSMenu(items: items).drop(under: filter)
    }

    private func moreMenu() {
        NSMenu(items: [
            MenuCommand(model.refreshing ? String(localized: "Refreshing…") : String(localized: "Refresh"), symbol: "arrow.clockwise",
                        enabled: !model.refreshing && model.changing == nil) { [model] in model.refresh() },
            MenuCommand(String(localized: "Clear Filters"), symbol: "xmark", enabled: model.isFiltered) { [model] in model.clearFilters() },
        ]).drop(under: more)
    }

    /// A label's colour, as GitHub names it: six hex digits.
    private static func dot(_ hex: String?) -> NSImage {
        let rgb = hex.flatMap { $0.count == 6 ? UInt32($0, radix: 16) : nil }
        let color = rgb.map { NSColor(srgbRed: CGFloat($0 >> 16 & 0xff) / 255, green: CGFloat($0 >> 8 & 0xff) / 255, blue: CGFloat($0 & 0xff) / 255, alpha: 1) } ?? .tertiaryLabelColor
        return NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
    }

    // MARK: Search

    func controlTextDidChange(_ notification: Notification) { searched() }
    @objc private func searched() { if model.search != field.stringValue { model.search = field.stringValue } }

    // MARK: The table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .heading: 28
        case .pull(let item, _): PullRequestRowView.height(of: item.title, in: max(120, measured))
        }
    }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { if case .pull = rows[row] { true } else { false } }
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { PullRequestRowFace() }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .heading(let title):
            let view = tableView.makeView(withIdentifier: PullRequestHeadingView.identifier, owner: nil) as? PullRequestHeadingView ?? PullRequestHeadingView()
            view.label.stringValue = title
            return view
        case .pull(let item, let place):
            let view = tableView.makeView(withIdentifier: PullRequestRowView.identifier, owner: nil) as? PullRequestRowView ?? PullRequestRowView()
            view.show(item, place: place, date: model.options.sort == .updated ? item.updatedAt : item.createdAt) { [model] in model.setPinned(item, !item.isPinned) }
            return view
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        // One the list makes itself, over what the arrow keys are on their way to, changes nothing of theirs.
        guard !showing else { return }
        opening?.cancel()
        opening = nil
        guard rows.indices.contains(table.selectedRow), case .pull(let item, _) = rows[table.selectedRow] else { return }
        // Each opened is read from GitHub: the arrow keys pass over those they do not stop at.
        guard NSApp.currentEvent?.type == .keyDown else { return model.select(item) }
        let open = DispatchWorkItem { [weak self] in self?.opening = nil; self?.model.select(item) }
        opening = open
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: open)
    }

    private func choose(_ pull: PullRequestPage.Pull?) {
        let row = pull.flatMap { pull in
            rows.firstIndex { if case .pull(let item, _) = $0 { item.key == ListedPullRequest.key(pull.repository, pull.number) } else { false } }
        }
        guard opening == nil else { return }
        if let row { if table.selectedRow != row { table.selectRowIndexes([row], byExtendingSelection: false) } } else if table.selectedRow >= 0 { table.deselectAll(nil) }
    }
}

/// The chosen row's grey fill.
private final class PullRequestRowFace: NSTableRowView {
    override var isEmphasized: Bool { get { false } set {} }
    override func drawSelection(in dirtyRect: NSRect) {
        guard isSelected else { return }
        Theme.palette.surfaceHover.nsColor.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }
}

private final class PullRequestHeadingView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("heading")
    let label = words(11, .semibold, Theme.palette.ink3.nsColor)
    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        textField = label
        addSubview(label)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func layout() { super.layout(); label.frame = NSRect(x: 10, y: 8, width: bounds.width - 20, height: 16) }
}

/// A pull request listed: its state, title, project, author, age and number, and a pin.
final class PullRequestRowView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("pull")
    private let state = NSImageView()
    private let title = words(13, .medium, .labelColor, lines: 2)
    private let detail = words(11, .regular, Theme.palette.ink3.nsColor)
    private let face = FaceView()
    private var pin: GlyphButton?
    private var pinned = false
    private var hovering = false { didSet { pin?.isHidden = !hovering && !pinned } }
    private static let indent: CGFloat = 34, trailing: CGFloat = 34
    private static let ruler = words(13, .medium, .labelColor, lines: 2)

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier
        textField = title
        [state, title, face, detail].forEach(addSubview)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    static func height(of title: String, in width: CGFloat) -> CGFloat {
        ruler.stringValue = title
        return 10 + ruler.tall(in: width - indent - trailing) + 4 + 16 + 10
    }

    func show(_ item: ListedPullRequest, place: String?, date: String?, togglePin: @escaping () -> Void) {
        state.image = PullRequestGlyph.image(item.standing)
        state.contentTintColor = PullRequestGlyph.color(item.standing)
        state.toolTip = item.standing.title
        state.setAccessibilityLabel(item.standing.title)
        title.stringValue = item.title
        title.toolTip = item.title
        face.login = item.author?.login
        let age = date.flatMap(backendTimestamp).map { $0.formatted(.relative(presentation: .named, unitsStyle: .abbreviated)) }
        detail.stringValue = [place, item.author?.login, age, "#\(item.number)"].compactMap { $0 }.joined(separator: " · ")
        pinned = item.isPinned
        pin?.removeFromSuperview()
        let button = GlyphButton(pinned ? "pin.fill" : "pin", size: 11, side: 22, label: pinned ? String(localized: "Unpin pull request") : String(localized: "Pin pull request"), press: togglePin)
        button.contentTintColor = Theme.palette.ink3.nsColor
        button.isHidden = !hovering && !pinned
        pin = button
        addSubview(button)
        needsLayout = true
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func prepareForReuse() { super.prepareForReuse(); hovering = false }

    override func layout() {
        super.layout()
        let width = bounds.width - Self.indent - Self.trailing
        state.frame = NSRect(x: 10, y: 11, width: 16, height: 16)
        title.frame = NSRect(x: Self.indent, y: 10, width: width, height: title.tall(in: width))
        let y = title.frame.maxY + 4
        face.frame = NSRect(x: Self.indent, y: y, width: 16, height: 16)
        detail.frame = NSRect(x: Self.indent + 20, y: y + 1, width: max(0, bounds.width - Self.indent - 30), height: 15)
        pin?.frame = NSRect(x: bounds.width - 30, y: 8, width: 22, height: 22)
    }
}

/// Something amiss with what is shown, over it.
final class PullRequestWarning: NSView {
    var text = "" { didSet { label.stringValue = text; isHidden = text.isEmpty; needsLayout = true } }
    private let face = PaintedView(Theme.palette.attention.nsColor)
    private let label = words(12, .regular, Theme.palette.attentionText.nsColor, lines: 0)
    /// Reads it again, where that is offered.
    let again = CapsuleButton(String(localized: "Try Again"), fontSize: 12)
    private var side: CGFloat { again.isHidden ? 0 : again.intrinsicContentSize.width + 10 }
    init() {
        super.init(frame: .zero)
        face.radius = 8
        face.border = Theme.palette.attentionRule.nsColor
        face.fill(self)
        addSubview(label)
        addSubview(again)
        again.isHidden = true
        isHidden = true
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    func tall(in width: CGFloat) -> CGFloat { max(label.tall(in: width - 20 - side), again.isHidden ? 0 : 24) + 16 }
    override func layout() {
        super.layout()
        let width = bounds.width - 20 - side, tall = label.tall(in: width)
        label.frame = NSRect(x: 10, y: (bounds.height - tall) / 2, width: width, height: tall)
        again.frame = NSRect(x: bounds.width - side, y: (bounds.height - 24) / 2, width: max(0, side - 10), height: 24)
    }
}

/// What stands where there is nothing to show: what is so, what to do about it, and a command to copy.
final class PullRequestNote: NSView {
    var copy: (String) -> Void = { _ in }
    private let icon = NSImageView()
    private let title = words(13, .medium, .labelColor, lines: 0)
    private let detail = words(12, .regular, Theme.palette.ink3.nsColor, lines: 0)
    private var command: CapsuleButton?
    private var buttons: [NSButton] = []
    private var shown: [String] = []

    init(symbol: NSImage? = PullRequestGlyph.image(.init(state: .open))) {
        super.init(frame: .zero)
        icon.image = symbol
        icon.contentTintColor = Theme.palette.textTertiary.nsColor
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        for label in [title, detail] { label.alignment = .center; label.isSelectable = true }
        [icon, title, detail].forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ title: String, _ detail: String, command: String? = nil, buttons: [(String, () -> Void)] = []) {
        let next = [title, detail, command ?? ""] + buttons.map(\.0)
        guard next != shown else { return }
        shown = next
        self.title.stringValue = title
        self.detail.stringValue = detail
        self.command?.removeFromSuperview()
        self.command = command.map { command in
            let button = CapsuleButton(command, symbol: "doc.on.doc", fontSize: 12)
            button.hint = String(localized: "Copy")
            button.press = { [weak self] in self?.copy(command) }
            addSubview(button)
            return button
        }
        self.buttons.forEach { $0.removeFromSuperview() }
        self.buttons = buttons.map { PressButton($0.0, press: $0.1) }
        self.buttons.forEach(addSubview)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let width = min(320, bounds.width - 16), x = (bounds.width - width) / 2
        let titleTall = title.tall(in: width), detailTall = detail.tall(in: width)
        let total = 24 + 10 + titleTall + 6 + detailTall + (command == nil ? 0 : 44) + (buttons.isEmpty ? 0 : 40)
        var y = max(24, (bounds.height - total) / 2 - 30)
        icon.frame = NSRect(x: bounds.midX - 12, y: y, width: 24, height: 24)
        y += 34
        title.frame = NSRect(x: x, y: y, width: width, height: titleTall)
        y += titleTall + 6
        detail.frame = NSRect(x: x, y: y, width: width, height: detailTall)
        y += detailTall + 12
        if let command {
            let size = command.intrinsicContentSize
            command.frame = NSRect(x: bounds.midX - size.width / 2, y: y, width: size.width, height: size.height)
            y += 44
        }
        let wide = buttons.reduce(CGFloat(buttons.count - 1) * 8) { $0 + $1.fittingSize.width }
        var at = bounds.midX - wide / 2
        for button in buttons {
            let size = button.fittingSize
            button.frame = NSRect(x: at, y: y, width: size.width, height: size.height)
            at += size.width + 8
        }
    }
}
