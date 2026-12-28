import AppKit

/// Automation: every pipeline as a row of a table across the page, in a section per category under
/// tabs by state and a search, or the open one as a page of its own. The toolbar
/// (`Destination.windowToolbar`) carries the page's name, the way back from a pipeline and New. Webhook forwarding is under Settings → Integrations.
final class AutomationController: NSViewController {
    private enum Page: Equatable { case schedule, event, loading, table }
    private let model: AutomationViewModel
    private var shown: (page: Page, view: NSView)?
    private var observing: Observing?

    init(model: AutomationViewModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        // No ground of its own: it stands on the screen column's, as New Session and a project do.
        view = NSView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityIdentifier("automation-screen")
        observing = Observing { [weak self] in self?.update() }
    }
    override func viewDidAppear() { super.viewDidAppear(); model.setVisible(true) }
    override func viewDidDisappear() { super.viewDidDisappear(); model.setVisible(false) }

    private func update() {
        let page: Page = switch model.draft?.kind {
        case .schedule: .schedule
        case .event: .event
        case nil: model.loading ? .loading : .table
        }
        guard shown?.page != page else { return }
        shown?.view.removeFromSuperview()
        let next: NSView = switch page {
        case .schedule: AutomationScheduleEditorView(model: model)
        case .event: AutomationEditorView(model: model)
        case .loading: Self.waiting()
        case .table: AutomationTablePage(model: model)
        }
        next.fill(view)
        shown = (page, next)
    }
    private static func waiting() -> NSView {
        let place = NSView(), spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.startAnimation(nil)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        place.addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: place.centerXAnchor), spinner.centerYAnchor.constraint(equalTo: place.centerYAnchor)])
        return place
    }
}

/// Every pipeline as a row: what it is called, what sets it off, where, how it last ran and
/// whether it is on. A row opens the pipeline; its menu switches it or deletes it.
private final class AutomationTablePage: ColumnPage {
    private struct Shape: Equatable {
        struct Section: Equatable { let id: String, title: String, rows: [AutomationRow.Content] }
        let empty: Bool, sections: [Section], hint: String, templates: [String], failed: Bool
    }
    private let model: AutomationViewModel
    private var tabs: [StateTab] = []
    /// Under the tabs and across the page.
    private let search = IconField(symbol: "magnifyingglass", size: 13, placeholder: String(localized: "Search automations"), font: 13, identifier: "automation-search",
                                   height: 34, lit: Theme.palette.accent.nsColor.faded(0.6), idle: Theme.palette.hairline.nsColor, clears: true)
    private let paused = PaintedView(Theme.palette.warn.nsColor.faded(0.08))
    private let error = NSTextField.note(font: .systemFont(ofSize: 12.5), color: Theme.palette.warn.nsColor, selectable: true)
    private let place = ColumnStack()
    private var shape: Shape?
    private var observing: Observing?

    init(model: AutomationViewModel) {
        self.model = model
        super.init(spacing: 12, insets: NSEdgeInsets(top: 16, left: 20, bottom: 40, right: 20))
        tabs = AutomationStateFilter.allCases.map { tab in StateTab(tab.title, identifier: "automation-state-\(tab.rawValue)") { model.stateFilter = tab } }
        let row = NSStackView.bar(tabs, spacing: 4)
        content.add(row)
        search.color = .wash(0.02)
        search.field.typed = { model.query = $0 }
        content.add(search)
        // Automations were paused with the switch earlier versions had: say so, and offer the way back.
        let words = IconWords(gap: 6, font: .systemFont(ofSize: 12.5))
        words.tell("pause.circle.fill", String(localized: "Automatic runs are paused. Manual runs are still available."), Theme.palette.warn.nsColor)
        let resume = PressButton(String(localized: "Resume")) { Task { await model.setPaused(false) } }
        resume.controlSize = .small
        resume.setAccessibilityIdentifier("automation-resume")
        paused.radius = 8
        NSStackView.bar([words], [resume]).pin(to: paused, insets: NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12))
        content.add(paused)
        content.add(error)
        content.add(place)
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end() }

    private func update() {
        for (tab, filter) in zip(tabs, AutomationStateFilter.allCases) { tab.selected = model.stateFilter == filter }
        search.show(model.query)
        paused.isHidden = model.settings?.paused != true
        error.stringValue = model.error ?? ""
        error.isHidden = model.error == nil
        let empty = model.automations.isEmpty && model.newKeys.isEmpty
        let sections = empty ? [] : model.sections.map { section in
            Shape.Section(id: section.id, title: section.title, rows: section.rows.map { AutomationRow.content($0.automation, key: $0.key, isNew: $0.isNew, model: model) })
        }
        let templates = empty ? model.templateSections : []
        let next = Shape(empty: empty, sections: sections, hint: model.query.isEmpty ? model.stateFilter.emptyHint : model.query,
                         templates: templates.flatMap { [$0.id] + $0.templates.map(\.id) }, failed: model.error != nil)
        guard next != shape else { return }
        shape = next
        place.removeAll()
        if empty { offer(templates) } else { place.add(table(sections)) }
    }

    private func table(_ sections: [Shape.Section]) -> NSView {
        let box = RuledBox(identifier: "automation-list")
        box.add(ColumnTitles(zip([String(localized: "Name"), String(localized: "Runs"), String(localized: "Project"), String(localized: "Next Run"),
                                  String(localized: "Last Run"), String(localized: "Status"), ""], AutomationRow.widths).map { ($0, $1) }, gap: AutomationRow.gap))
        for section in sections {
            // A category's band across the table: its name and how many of its automations are shown.
            let band = PaintedView(.wash(0.015)), title = NSTextField.line(section.title, font: .systemFont(ofSize: 12, weight: .semibold), color: Theme.palette.ink2.nsColor)
            let count = NSTextField.line(section.rows.count.formatted(), font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: Theme.palette.ink3.nsColor)
            title.setAccessibilityIdentifier("automation-section-\(section.id)")
            NSStackView.bar([title, count], spacing: 2).pin(to: band, insets: NSEdgeInsets(top: 0, left: 14, bottom: 0, right: 16))
            band.heightAnchor.constraint(equalToConstant: 30).isActive = true
            box.add(band)
            // A new pipeline is last in its section, where it lands once saved.
            for row in section.rows { box.add(AutomationRow(row, model: model)) }
        }
        if sections.isEmpty {
            let hint = NSTextField.note(model.query.isEmpty ? model.stateFilter.emptyHint : String(localized: "No automations match “\(model.query)”."),
                                        font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
            hint.alignment = .center
            let place = ColumnStack(insets: NSEdgeInsets(top: 24, left: 16, bottom: 24, right: 16))
            place.add(hint)
            box.add(place)
        }
        return box
    }

    /// No automations yet, under the tabs and the search: a line saying so, then the templates the
    /// search matches under their own title, a section per category with its cards side by side. A blank one is New's, in the toolbar.
    private func offer(_ sections: [(id: String, title: String, templates: [AutomationCatalog.Template])]) {
        let model = model, quiet = Theme.palette.ink3.nsColor, small = NSFont.systemFont(ofSize: 12)
        // Only when the list loaded: after a failure the page's error says what happened.
        if model.error == nil {
            let words = NSTextField.note(String(localized: "No automations yet"), font: small, color: quiet)
            words.setAccessibilityIdentifier("automation-empty")
            place.add(words, after: 32)
        }
        // The templates are a part of their own, under their own title, not the empty list's.
        guard !sections.isEmpty || (!model.query.isEmpty && !(model.catalog?.templates ?? []).isEmpty) else { return }
        place.add(NSTextField.line(String(localized: "Templates"), font: .systemFont(ofSize: 15, weight: .semibold)), after: 16)
        for section in sections {
            place.add(NSTextField.line(section.title, font: .systemFont(ofSize: 12, weight: .semibold), color: Theme.palette.ink2.nsColor), after: 10)
            let grid = CardGrid(section.templates.map { template in
                AutomationTemplateCard(category: model.category(of: template), name: template.localizedName, summary: template.localizedSummary,
                                       identifier: "automation-template-\(template.id)") { model.create(from: template) }
            })
            grid.setAccessibilityElement(true)
            grid.setAccessibilityRole(.group)
            grid.setAccessibilityIdentifier("automation-template-section-\(section.id)")
            place.add(grid, after: 24)
        }
        if sections.isEmpty { place.add(NSTextField.note(String(localized: "No templates match “\(model.query)”."), font: small, color: quiet)) }
    }
}

/// One of the table's tabs, above its search: the automations that are on, those that are off, or every
/// one. The chosen tab stands on a soft plate; the others are its quieter text.
private final class StateTab: HoverTile {
    private let label: NSTextField
    private let select: () -> Void
    var selected = false { didSet { show() } }

    init(_ title: String, identifier: String, select: @escaping () -> Void) {
        label = .line(title, font: .systemFont(ofSize: 14))
        self.select = select
        super.init(radius: 15)
        label.setAccessibilityElement(false)
        addSubview(label)
        describe(title, identifier: identifier)
        show()
    }
    private func show() {
        rest = selected ? .wash(0.06) : nil
        over = rest ?? .clear
        label.textColor = selected ? .labelColor : hovering ? Theme.palette.ink2.nsColor : Theme.palette.ink3.nsColor
        cell?.setAccessibilitySelected(selected)
    }
    override func hover(_ on: Bool) { super.hover(on); show() }
    override var intrinsicContentSize: NSSize { NSSize(width: ceil(label.fittingSize.width) + 20, height: 30) }
    override func layout() {
        super.layout()
        let height = ceil(label.fittingSize.height)
        label.frame = NSRect(x: 10, y: (bounds.height - height) / 2, width: bounds.width - 20, height: height)
    }
    override func press() { select() }
}

/// A row of the table. The whole of it opens the automation, but for its menu.
private final class AutomationRow: NSView {
    struct Content: Equatable {
        var key = "", name = "", symbol = "", kind = "", runs = "", projects = "", nextRun = ""
        var last: String?, lastStatus = "", lastSaid = ""
        var isNew = false, edited = false, live = false
    }
    /// The table's columns, shared by its header and every row so they line up.
    static let widths: [CGFloat?] = [nil, nil, 130, 140, 150, 90, 28]
    static let gap: CGFloat = 16

    private final class Tile: HoverTile {
        let open: () -> Void
        init(open: @escaping () -> Void) {
            self.open = open
            super.init(radius: 0)
            over = .wash(0.04)
        }
        override func press() { open() }
    }
    private let tile: Tile
    private var cells: [NSView] = []
    private let more: GlyphButton
    override var isFlipped: Bool { true }

    static func content(_ automation: Automation, key: String, isNew: Bool, model: AutomationViewModel) -> Content {
        var row = Content(key: key, name: automation.name.isEmpty ? String(localized: "Untitled automation") : automation.name)
        (row.symbol, row.kind) = automation.isProjectRun ? ("checklist", String(localized: "Project automation"))
            : automation.kind == .schedule ? ("clock", String(localized: "Scheduled terminal session")) : ("bolt", String(localized: "Runs on an event"))
        row.runs = automation.kind == .schedule ? automation.schedule.summary : automation.triggerSummary(model.catalog)
        row.projects = projects(automation, model)
        row.nextRun = nextRun(automation)
        row.last = automation.lastRun.map { AutomationStatus.relative($0.finishedAt) }
        row.lastStatus = automation.lastRun?.status ?? ""
        row.lastSaid = automation.lastRun.map(AutomationStatus.lastRun) ?? ""
        row.isNew = isNew
        row.edited = !isNew && model.hasUnsavedEdits(automation.id)
        row.live = automation.mode == .live
        return row
    }
    /// When a scheduled one that is on runs next; an event one has no next run.
    private static func nextRun(_ automation: Automation) -> String {
        guard automation.kind == .schedule else { return "—" }
        guard let next = automation.nextRun else { return automation.mode == .live ? "—" : String(localized: "Off") }
        guard let date = backendTimestamp(next) else { return next }
        return date.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }
    private static func projects(_ automation: Automation, _ model: AutomationViewModel) -> String {
        if automation.kind == .schedule { return model.projects.first { $0.id == automation.schedule.project }?.name ?? "—" }
        let ids = automation.trigger.projects
        if ids.isEmpty { return String(localized: "All projects") }
        let names = ids.compactMap { id in model.projects.first { $0.id == id }?.name }
        return names.isEmpty ? String(localized: "\(ids.count) projects") : names.joined(separator: ", ")
    }

    init(_ row: Content, model: AutomationViewModel) {
        tile = Tile { model.select(row.key) }
        var items: () -> [NSMenuItem] = { [] }
        weak var button: NSView?
        more = GlyphButton("ellipsis", size: 13, weight: .regular, side: 28, label: String(localized: "More"), identifier: "automation-row-menu-\(row.key)") {
            if let button { NSMenu(items: items()).drop(under: button) }
        }
        super.init(frame: .zero)
        button = more
        items = { [weak self] in self?.items(row, model) ?? [] }
        more.contentTintColor = Theme.palette.ink3.nsColor
        tile.fill(self)

        let name = IconWords(gap: 6, font: .systemFont(ofSize: 13, weight: .medium))
        name.show(.glyph(row.symbol, size: 11, weight: .medium), row.name, tint: Theme.palette.ink3.nsColor)
        name.icon.widthAnchor.constraint(equalToConstant: 14).isActive = true
        if row.edited { name.addArrangedSubview(Self.dot(Theme.palette.accent.nsColor)) }
        let last: NSView
        if let time = row.last {
            let words = IconWords(gap: 5, font: .systemFont(ofSize: 12.5))
            words.tell(AutomationStatus.symbol(row.lastStatus), time, AutomationStatus.tint(row.lastStatus))
            last = words
        } else {
            last = Self.cell(row.isNew ? "—" : String(localized: "Never"))
        }
        let status: NSView
        if row.isNew {
            status = StatusTag(String(localized: "Unsaved"), tone: .accent)
        } else {
            let words = NSStackView(views: [Self.dot(row.live ? Theme.palette.success.nsColor : Theme.palette.ink3.nsColor), Self.cell(row.live ? String(localized: "On") : String(localized: "Off"))])
            words.spacing = 4
            words.clips()
            status = words
        }
        cells = [name, Self.cell(row.runs), Self.cell(row.projects), Self.cell(row.nextRun), last, status, more]
        for cell in cells { cell.translatesAutoresizingMaskIntoConstraints = true; (cell === more ? self : tile).addSubview(cell) }
        tile.toolTip = row.last.map { _ in row.lastSaid }
        tile.describe([row.kind, row.name, row.edited ? String(localized: "Edited, not saved") : "", row.runs, row.projects, row.nextRun, row.lastSaid,
                       row.isNew ? String(localized: "Unsaved") : row.live ? String(localized: "On") : String(localized: "Off")].filter { !$0.isEmpty }.joined(separator: ", "),
                      identifier: "automation-row-\(row.key)")
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func cell(_ text: String) -> NSTextField { .line(text, font: .systemFont(ofSize: 12.5), color: Theme.palette.ink2.nsColor) }
    private static func dot(_ color: NSColor) -> NSView {
        let dot = PaintedView(color)
        dot.radius = 3
        NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 6), dot.heightAnchor.constraint(equalToConstant: 6)])
        return dot
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 44) }
    override func layout() {
        super.layout()
        for (cell, column) in zip(cells, columnFrames(Self.widths, gap: Self.gap, in: bounds.width)) {
            let size = cell.fittingSize, label: CGFloat = cell is NSTextField ? 2 : 0
            cell.frame = NSRect(x: column.x - label, y: (bounds.height - ceil(size.height)) / 2, width: min(ceil(size.width), column.width + 2 * label), height: ceil(size.height))
        }
    }

    private func items(_ row: Content, _ model: AutomationViewModel) -> [NSMenuItem] {
        let open = MenuCommand(String(localized: "Open")) { model.select(row.key) }
        // The window's, taken as the menu opens: the row may be made again while it is open.
        let page = window?.contentView
        if row.isNew { return [open, .separator(), MenuCommand(String(localized: "Discard")) { model.discard(row.key) }] }
        return [open, MenuCommand(row.live ? String(localized: "Turn Off") : String(localized: "Turn On")) { Task { await model.setMode(row.live ? .off : .live, of: row.key) } },
                .separator(), MenuCommand(String(localized: "Delete…")) { [weak page] in
                    guard let page else { return }
                    NSAlert.ask(String(localized: "Delete this automation?"), String(localized: "Existing Activity entries are kept."),
                                confirm: String(localized: "Delete"), over: page) { Task { await model.delete(id: row.key) } }
                }]
    }
}

/// Cards side by side, as many to a row as there is room for.
private final class CardGrid: WidthPlaced {
    private let cards: [AutomationTemplateCard]
    init(_ cards: [AutomationTemplateCard]) {
        self.cards = cards
        super.init()
        cards.forEach(addSubview)
    }
    override func place(in width: CGFloat) -> CGFloat {
        let perRow = max(1, Int((width + 12) / (260 + 12))), each = (width - 12 * CGFloat(perRow - 1)) / CGFloat(perRow), tall = AutomationTemplateCard.height
        for (index, card) in cards.enumerated() {
            card.frame = NSRect(x: CGFloat(index % perRow) * (each + 12), y: CGFloat(index / perRow) * (tall + 12), width: each, height: tall)
        }
        let rows = (cards.count + perRow - 1) / perRow
        return CGFloat(rows) * (tall + 12) - 12
    }
}

/// A template as a card: what sets it off as a small kicker, its name, and what it does.
private final class AutomationTemplateCard: HoverTile {
    /// Two lines are kept whatever the summary's length, so the cards of a row are one height.
    static let height: CGFloat = 92
    private let open: () -> Void
    private let labels: [NSTextField]

    init(category: String, name: String, summary: String, identifier: String, open: @escaping () -> Void) {
        self.open = open
        let kicker = NSTextField.line(), words = NSTextField.note(summary, font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
        kicker.attributedStringValue = NSAttributedString(string: category.uppercased(), attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: Theme.palette.ink3.nsColor, .kern: 0.4])
        words.maximumNumberOfLines = 2
        words.cell?.truncatesLastVisibleLine = true
        labels = [kicker, .line(name, font: .systemFont(ofSize: 13.5, weight: .medium)), words]
        super.init(radius: 8, border: Theme.palette.hairline.nsColor)
        rest = .wash(0.015)
        over = .wash(0.04)
        labels.forEach { $0.setAccessibilityElement(false); addSubview($0) }
        describe([category, name, summary].filter { !$0.isEmpty }.joined(separator: ", "), identifier: identifier)
    }
    override func layout() {
        super.layout()
        for (label, line) in zip(labels, [(11, 14), (29, 17), (50, 32)] as [(CGFloat, CGFloat)]) {
            label.frame = NSRect(x: 12, y: line.0, width: max(0, bounds.width - 24), height: line.1)
        }
    }
    override func press() { open() }
}

/// How run and step statuses read and look, shared by the list, the dry run and history.
enum AutomationStatus {
    static func symbol(_ status: String) -> String {
        switch status {
        case "passed", "completed": "checkmark.circle.fill"
        case "done": "checkmark.seal.fill"
        case "planned": "arrow.right.circle"
        case "failed", "filtered": "line.3.horizontal.decrease.circle"
        case "skipped": "minus.circle"
        case "cancelled": "stop.circle"
        case "limited": "hourglass"
        case "launching", "running": "clock.arrow.circlepath"
        default: "exclamationmark.triangle.fill"
        }
    }
    @MainActor static func tint(_ status: String) -> NSColor {
        switch status {
        case "passed", "completed", "done": Theme.palette.success.nsColor
        case "planned", "launching", "running": Theme.palette.accent.nsColor
        case "failed", "filtered", "skipped", "cancelled": Theme.palette.ink3.nsColor
        default: Theme.palette.warn.nsColor
        }
    }
    static func title(_ status: String) -> String {
        switch status {
        case "passed": String(localized: "Passed")
        case "failed": String(localized: "Stopped here")
        case "planned": String(localized: "Would run")
        case "done": String(localized: "Done")
        case "skipped": String(localized: "Skipped")
        case "completed": String(localized: "Completed")
        case "filtered": String(localized: "Filtered out")
        case "limited": String(localized: "Rate limited")
        case "launching": String(localized: "Starting the agent")
        case "running": String(localized: "Running")
        case "cancelled": String(localized: "Stopped")
        default: String(localized: "Error")
        }
    }
    static func lastRun(_ run: Automation.RunSummary) -> String {
        "\(title(run.status)) \(relative(run.finishedAt))"
    }
    static func relative(_ timestamp: String) -> String {
        guard let date = backendTimestamp(timestamp) else { return timestamp }
        return RelativeDateTimeFormatter().localizedString(for: date, relativeTo: Date())
    }
}
