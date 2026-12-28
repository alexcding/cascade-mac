import AppKit

/// The branch's commits over the chosen one's diff: a search field and Refresh, the commits in the top third, and the diff.
final class GitHistoryPane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private enum Row { case heading(String), commit(GitCommit), older }
    private let model: GitHistoryViewModel
    private let search = SearchCapsule(String(localized: "Search loaded commits"))
    private lazy var refresh = BarButton(String(localized: "Refresh History"), symbol: "arrow.clockwise") { [model] in model.refresh() }
    private let refreshing = NSGlassEffectView()
    private let problem = NSTextField.note(font: .preferredFont(forTextStyle: .callout), color: .systemOrange)
    private let table = NSTableView(), scroll = NSScrollView()
    private let detail: GitCommitPane
    private lazy var split = StackedSplitView(top: scroll, bottom: detail, fraction: 0.3, minTop: 130, minBottom: 160)
    private lazy var empty = EmptyHistory { [model] in model.loadMore() }
    private var rows: [Row] = []
    private var applying = false
    private var observing: [Observing] = []

    init(model: GitHistoryViewModel) {
        self.model = model
        detail = GitCommitPane(model: model)
        super.init(frame: .zero)
        search.field.delegate = self
        refreshing.cornerRadius = BarButton.side / 2
        refreshing.contentView = refresh
        table.addTableColumn(NSTableColumn(identifier: .init("commit")))
        table.headerView = nil
        table.style = .inset
        table.floatsGroupRows = true
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityIdentifier("git-history-list")
        table.setAccessibilityLabel(String(localized: "History"))
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        [search, refreshing, problem, split, empty].forEach(addSubview)
        observing = [
            Observing { [weak self] in self?.update() },
            Observing(reading: { (model.rows, model.hasMore, model.loading, model.loadingMore, model.contextLabel) }) { [weak self] rows, more, _, _, label in
                self?.list(rows.isEmpty ? [] : [.heading(label)] + rows.map(Row.commit) + (more ? [.older] : []))
            },
            Observing(reading: { model.selectedSHA }) { [weak self] _ in self?.mark() },
        ]
        var asked = model.findRequest
        observing.append(Observing(reading: { model.findRequest }) { [weak self] request in
            guard request != asked else { return }
            asked = request
            self.map { _ = $0.window?.makeFirstResponder($0.search.field) }
        })
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func update() {
        let none = model.rows.isEmpty
        search.show(model.search, busy: model.loading && !none)
        refresh.show(String(localized: "Refresh History"), symbol: "arrow.clockwise", enabled: !model.loading)
        problem.stringValue = model.error ?? ""
        problem.isHidden = model.error == nil
        // Nothing to list, so nothing to choose: one state for the whole pane.
        split.isHidden = none
        empty.isHidden = !none
        if none { empty.show(model) }
        needsLayout = true
    }
    func controlTextDidChange(_ notification: Notification) { model.search = search.field.stringValue }

    override func layout() {
        super.layout()
        let side = BarButton.side
        refreshing.frame = NSRect(x: bounds.width - 10 - side, y: 8, width: side, height: side)
        search.frame = NSRect(x: 10, y: 8, width: max(0, refreshing.frame.minX - 18), height: side)
        var top = side + 16
        if !problem.isHidden {
            problem.preferredMaxLayoutWidth = bounds.width - 24
            let tall = ceil(problem.fittingSize.height)
            problem.frame = NSRect(x: 12, y: top, width: bounds.width - 24, height: tall)
            top += tall + 6
        }
        let rest = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        split.frame = rest
        empty.frame = rest
    }

    // MARK: The commits

    /// The branch's commits, then — as the list asks for more — the history it grew from.
    private func list(_ rows: [Row]) {
        self.rows = rows
        applying = true
        table.reloadData()
        applying = false
        mark()
    }
    private func mark() {
        let row = rows.firstIndex { if case .commit(let commit) = $0 { commit.sha == model.selectedSHA } else { false } } ?? -1
        guard row != table.selectedRow else { return }
        applying = true
        if row < 0 { table.deselectAll(nil) } else { table.selectRowIndexes([row], byExtendingSelection: false) }
        applying = false
    }
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { if case .heading = rows[row] { true } else { false } }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { if case .commit = rows[row] { true } else { false } }
    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        switch rows[row] {
        case .heading: 26
        case .commit(let commit): commit.refs.isEmpty ? 42 : 57
        case .older: 44
        }
    }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        switch rows[row] {
        case .heading(let words):
            let cell = NSTableCellView(), label = NSTextField.line(words, font: .systemFont(ofSize: 11, weight: .semibold), color: .secondaryLabelColor)
            label.frame = NSRect(x: 4, y: 5, width: 0, height: 15)
            label.autoresizingMask = .width
            cell.addSubview(label)
            cell.textField = label
            return cell
        case .commit(let commit):
            let id = NSUserInterfaceItemIdentifier("commit"), cell = tableView.makeView(withIdentifier: id, owner: nil) as? CommitCell ?? CommitCell(id)
            cell.show(commit)
            return cell
        case .older:
            // The last row, so it scrolls with the commits instead of covering them.
            return OlderCommits(loading: model.loadingMore, enabled: !model.loading && !model.loadingMore) { [model] in model.loadMore() }
        }
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        if rows.indices.contains(table.selectedRow), case .commit(let commit) = rows[table.selectedRow] { model.select(commit.sha) } else { model.select(nil) }
    }

    isolated deinit { observing.forEach { $0.end() } }
}

/// A field in a capsule, with a glass ahead of what is typed and a spinner after it while its list is read.
final class SearchCapsule: PaintedView {
    let field = NSTextField()
    private let icon = NSImageView()
    private let spinner = NSProgressIndicator.small()

    init(_ placeholder: String) {
        super.init(Theme.palette.surfaceHover.nsColor)
        border = Theme.palette.border.nsColor
        icon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        icon.contentTintColor = Theme.palette.textTertiary.nsColor
        icon.setAccessibilityElement(false)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        [icon, field, spinner].forEach(addSubview)
    }
    func show(_ text: String, busy: Bool) {
        if field.stringValue != text { field.stringValue = text }
        spinner.turn(busy)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        radius = bounds.height / 2
        icon.frame = NSRect(x: 12, y: bounds.midY - 8, width: 16, height: 16)
        spinner.frame = NSRect(x: bounds.width - 28, y: bounds.midY - 8, width: 16, height: 16)
        let tall = ceil(field.fittingSize.height), end = bounds.width - (spinner.isHidden ? 12 : 34)
        field.frame = NSRect(x: 34, y: bounds.midY - tall / 2, width: max(0, end - 34), height: tall)
    }
}

private final class OlderCommits: NSView {
    private let glass = NSGlassEffectView()
    private let button: BarWords
    init(loading: Bool, enabled: Bool, press: @escaping () -> Void) {
        button = BarWords(loading ? String(localized: "Loading Older Commits…") : String(localized: "Load Older Commits"),
                          symbol: "clock.arrow.circlepath", identifier: "load-older-commits", press: press)
        super.init(frame: .zero)
        button.isEnabled = enabled
        glass.contentView = button
        glass.cornerRadius = BarButton.side / 2
        addSubview(glass)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var intrinsicContentSize: NSSize { NSSize(width: button.intrinsicContentSize.width + 8, height: BarButton.side) }
    override func layout() {
        super.layout()
        let size = intrinsicContentSize
        glass.frame = NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
    }
}

/// No commits: still being read, none, or none that match.
private final class EmptyHistory: NSView {
    private let spinner = NSProgressIndicator(), icon = NSImageView()
    private let label = NSTextField.note(font: .systemFont(ofSize: 13, weight: .semibold), color: Theme.palette.textSecondary.nsColor)
    private var older: OlderCommits?
    private let load: () -> Void
    init(load: @escaping () -> Void) {
        self.load = load
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.isDisplayedWhenStopped = false
        label.alignment = .center
        icon.contentTintColor = Theme.palette.textTertiary.nsColor
        icon.setAccessibilityElement(false)
        [spinner, icon, label].forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    func show(_ model: GitHistoryViewModel) {
        if model.loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        icon.image = NSImage(systemSymbolName: model.search.isEmpty ? "arrow.triangle.branch" : "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 28, weight: .light))
        label.stringValue = model.emptyLabel
        for view in [icon, label] { view.isHidden = model.loading }
        older?.removeFromSuperview()
        older = model.hasMore && !model.loading ? OlderCommits(loading: model.loadingMore, enabled: !model.loadingMore, press: load) : nil
        older.map(addSubview)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        spinner.frame = NSRect(x: bounds.midX - 16, y: bounds.midY - 16, width: 32, height: 32)
        let width = max(0, bounds.width - 48)
        label.preferredMaxLayoutWidth = width
        let words = ceil(label.fittingSize.height), more = older?.intrinsicContentSize.height ?? 0
        var y = bounds.midY - (36 + 12 + words + (more > 0 ? 12 + more : 0)) / 2
        icon.frame = NSRect(x: bounds.midX - 20, y: y, width: 40, height: 36)
        y += 48
        label.frame = NSRect(x: 24, y: y, width: width, height: words)
        older?.frame = NSRect(x: 0, y: y + words + 12, width: bounds.width, height: more)
    }
}

private final class CommitCell: NSTableCellView {
    private let disc = PaintedView(Theme.palette.surfaceHover.nsColor)
    private let initials = NSTextField(labelWithString: "")
    private let subject = NSTextField.line(font: .systemFont(ofSize: 13, weight: .medium))
    private let refs = NSTextField.line(font: .systemFont(ofSize: 10), color: .controlAccentColor)
    private let about = NSTextField.line(font: .systemFont(ofSize: 10), color: .secondaryLabelColor)

    init(_ id: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        identifier = id
        disc.radius = 12
        initials.font = .systemFont(ofSize: 10, weight: .semibold)
        initials.textColor = Theme.palette.textSecondary.nsColor
        initials.alignment = .center
        initials.setAccessibilityElement(false)
        [disc, initials, subject, refs, about].forEach(addSubview)
        textField = subject
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { refs.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : .controlAccentColor }
    }

    func show(_ commit: GitCommit) {
        initials.stringValue = commit.initials
        subject.stringValue = commit.subject
        refs.stringValue = commit.refs.map(\.name).joined(separator: " · ")
        refs.isHidden = commit.refs.isEmpty
        about.stringValue = "\(commit.author) · \(commit.dateLabel) · \(commit.short)"
        setAccessibilityIdentifier("history-commit-\(commit.sha)")
        needsLayout = true
    }
    override func layout() {
        super.layout()
        disc.frame = NSRect(x: 0, y: bounds.midY - 12, width: 24, height: 24)
        initials.frame = NSRect(x: 0, y: bounds.midY - 7, width: 24, height: 14)
        let width = max(0, bounds.width - 34)
        subject.frame = NSRect(x: 34, y: 4, width: width, height: 17)
        refs.frame = NSRect(x: 34, y: 22, width: width, height: 14)
        about.frame = NSRect(x: 34, y: refs.isHidden ? 23 : 38, width: width, height: 14)
    }
}

/// The chosen commit. This region never changes size: selecting a commit swaps what is in it, and the previous commit stays up
/// until the next one arrives. The diff is what it is for, so the commit takes two lines, the subject and who and when; a longer
/// message opens on demand.
private final class GitCommitPane: NSView {
    private let model: GitHistoryViewModel
    private var showsMessage = false
    private lazy var unfold = GlyphButton("chevron.right", size: 10, side: 16, label: String(localized: "Show Commit Message")) { [weak self] in
        self?.showsMessage.toggle()
        self?.update()
    }
    private let subject = NSTextField.line(font: .systemFont(ofSize: 13, weight: .semibold))
    private let spinner = NSProgressIndicator.small()
    private lazy var copy = GlyphButton("doc.on.doc", size: 13, weight: .regular, side: 20, label: String(localized: "Copy Commit SHA")) { [model] in model.copySHA() }
    private let author = NSTextField.line(font: .systemFont(ofSize: 10), color: .secondaryLabelColor)
    private let message = NSTextView.scrollableTextView()
    private let rule = PaintedView(.separatorColor)
    private let problem = NSTextField.note(color: .systemOrange)
    private lazy var retry = PressButton(String(localized: "Retry Commit")) { [model] in model.retryDetail() }
    private var note: NSView?, noted = ""
    private var patch: (model: DiffViewModel, view: DiffPane)?
    private var observing: Observing?

    init(model: GitHistoryViewModel) {
        self.model = model
        super.init(frame: .zero)
        for label in [subject, author] { label.isSelectable = true }
        problem.alignment = .center
        message.drawsBackground = false
        message.autohidesScrollers = true
        if let text = message.documentView as? NSTextView {
            text.isEditable = false
            text.drawsBackground = false
            text.font = .preferredFont(forTextStyle: .callout)
            text.textColor = .labelColor
            text.textContainer?.lineFragmentPadding = 0
        }
        [unfold, subject, spinner, copy, author, message, rule, problem, retry].forEach(addSubview)
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func update() {
        let failed = model.detailError, detail = failed == nil ? model.detail : nil
        let long = detail.map { $0.meta.message != $0.meta.subject } == true
        problem.stringValue = failed ?? ""
        for view in [problem, retry] { view.isHidden = failed == nil }
        for view in [subject, author, copy, rule] as [NSView] { view.isHidden = detail == nil }
        spinner.turn(detail != nil && model.loadingDetail)
        unfold.isHidden = !long
        message.isHidden = !long || !showsMessage
        if let meta = detail?.meta {
            subject.stringValue = meta.subject
            author.stringValue = meta.authorLabel
            if let text = message.documentView as? NSTextView, text.string != meta.message { text.string = meta.message }
            let words = showsMessage ? String(localized: "Hide Commit Message") : String(localized: "Show Commit Message")
            unfold.image = NSImage(systemSymbolName: showsMessage ? "chevron.down" : "chevron.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
            unfold.toolTip = words
            unfold.describe(words)
        }
        let shown = detail == nil ? nil : model.patch
        if shown !== patch?.model {
            patch?.view.removeFromSuperview()
            patch = shown.map { ($0, DiffPane(model: $0)) }
            if let view = patch?.view { addSubview(view) }
        }
        let state = failed != nil || detail != nil ? "" : model.loadingDetail ? "loading" : "none"
        if state != noted {
            noted = state
            note?.removeFromSuperview()
            note = switch state {
            case "loading": ProgressNote(String(localized: "Loading commit…"))
            case "none": PaneNote(symbol: "clock.arrow.circlepath", title: String(localized: "Select a commit"), hint: "")
            default: nil
            }
            if let note { addSubview(note) }
        }
        needsLayout = true
    }

    override func layout() {
        super.layout()
        note?.frame = bounds
        let button = retry.fittingSize, width = max(0, bounds.width - 32)
        problem.preferredMaxLayoutWidth = width
        let words = ceil(problem.fittingSize.height), start = bounds.midY - (words + 8 + button.height) / 2
        problem.frame = NSRect(x: 16, y: start, width: width, height: words)
        retry.frame = NSRect(x: bounds.midX - button.width / 2, y: start + words + 8, width: button.width, height: button.height)

        copy.frame = NSRect(x: bounds.width - 32, y: 7, width: 20, height: 20)
        spinner.frame = NSRect(x: copy.frame.minX - 22, y: 9, width: 16, height: 16)
        unfold.frame = NSRect(x: 12, y: 9, width: 16, height: 16)
        let lead: CGFloat = unfold.isHidden ? 12 : 34
        subject.frame = NSRect(x: lead, y: 8, width: max(0, (spinner.isHidden ? copy.frame.minX : spinner.frame.minX) - 6 - lead), height: 17)
        author.frame = NSRect(x: 12, y: 27, width: max(0, bounds.width - 24), height: 14)
        var top: CGFloat = 49
        if !message.isHidden, let text = message.documentView as? NSTextView, let container = text.textContainer, let manager = text.layoutManager {
            message.frame = NSRect(x: 12, y: 45, width: max(0, bounds.width - 24), height: 120)
            manager.ensureLayout(for: container)
            message.frame.size.height = min(120, ceil(manager.usedRect(for: container).height))
            top = message.frame.maxY + 8
        }
        rule.frame = NSRect(x: 0, y: top, width: bounds.width, height: Theme.Size.hairline)
        patch?.view.frame = NSRect(x: 0, y: rule.frame.maxY, width: bounds.width, height: max(0, bounds.height - rule.frame.maxY))
    }

    isolated deinit { observing?.end() }
}
