import AppKit

/// Projects' home. A tab bar at the top of the page picks what the page lists: Overview,
/// the totals across every project and a table with one row per project, whose name opens that
/// project's page; Tickets, every ticket; Board, the picked project's Jira sprint board.
/// Only the tab on show has views.
final class ProjectsHomeController: NSViewController {
    private let model: ProjectsHomeViewModel
    private let shell: ShellStore
    private let tabs = PillBar(label: String(localized: "Dashboard"), identifier: "dashboard-tabs")
    private lazy var project = MenuTag(.bare, identifier: "dashboard-project") { [weak self] in self?.projects() ?? [] }
    private lazy var bar = NSStackView.bar([tabs], [project], spacing: 12)
    private var shown: (tab: ProjectsHomeViewModel.Tab, page: NSView)?
    private var observing: Observing?

    init(model: ProjectsHomeViewModel, shell: ShellStore) {
        self.model = model
        self.shell = shell
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        view = NSView()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityIdentifier("native-dashboard")
        tabs.select = { [weak self] id in ProjectsHomeViewModel.Tab(rawValue: id).map { self?.model.selectTab($0) } }
        observing = Observing { [weak self] in self?.update() }
    }
    override func viewDidDisappear() {
        super.viewDidDisappear()
        model.cancelActions()
        model.board?.cancelActions()
    }

    private func update() {
        let tab = model.tab
        if shown?.tab != tab {
            if shown?.tab == .board { model.board?.cancelActions() }
            shown?.page.removeFromSuperview()
            let page = switch tab {
            case .overview: DashboardOverviewPage(bar: bar, model: model, shell: shell) as NSView
            case .tickets: DashboardTicketsPage(bar: bar, model: model)
            case .board: DashboardBoardPage(bar: bar, model: model)
            }
            page.fill(view)
            shown = (tab, page)
        }
        tabs.show(model.tabs.map { .init(id: $0.id, title: $0.title) }, selection: tab.id)
        let picked = model.prs.projects.first { $0.id == model.project }
        project.show(picked?.name ?? String(localized: "All Projects"), active: picked != nil)
        project.isEnabled = !model.prs.projects.isEmpty
    }

    /// The project every tab narrows to, All Projects first.
    private func projects() -> [NSMenuItem] {
        let model = model, picked = model.project
        return [MenuCommand(String(localized: "All Projects"), on: picked == nil) { model.selectProject(nil) }, .separator()]
            + model.prs.projects.map { project in MenuCommand(project.name, on: project.id == picked) { model.selectProject(project.id) } }
    }
}

/// A dashboard page that scrolls: the tabs, what could not be done, then `body`.
class DashboardPage: ColumnPage {
    private let warnings = ColumnStack(spacing: 12)
    let body = ColumnStack()
    private var said: [String] = []

    init(bar: NSView) {
        super.init(insets: NSEdgeInsets(top: 12, left: 28, bottom: 40, right: 28))
        content.add(bar, after: 20)
        content.add(warnings, after: 12)
        content.add(body)
        warnings.isHidden = true
    }
    /// `retry` goes on the first of them, where it can be tried again.
    func warn(_ texts: [String], retrying: String? = nil, retry: @escaping () -> Void = {}) {
        guard texts != said else { return }
        said = texts
        warnings.removeAll()
        warnings.isHidden = texts.isEmpty
        for text in texts { warnings.add(WarningBar(text, retry: text == retrying ? retry : nil)) }
    }
}

/// Every project at a glance: the totals across them, then one row each.
private final class DashboardOverviewPage: DashboardPage {
    private enum State: Equatable { case waiting(loading: Bool), empty, projects }
    private let model: ProjectsHomeViewModel
    private let shell: ShellStore
    private var state: State?
    private var sessions: DashboardSessionsSection?
    private var observing: Observing?
    /// Below this width the totals pair up.
    static let splitWidth: CGFloat = 900

    init(bar: NSView, model: ProjectsHomeViewModel, shell: ShellStore) {
        self.model = model
        self.shell = shell
        super.init(bar: bar)
        body.spacing = 24
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end() }

    override func layout() {
        super.layout()
        sessions?.wide = bounds.width - 56 >= Self.splitWidth
    }

    private func update() {
        let model = model
        warn([model.navigation.error, model.prs.error].compactMap { $0 }
            + (model.prs.unreachable ? [String(localized: "GitHub is not answering. Showing saved pull requests.")] : []) + model.prs.warnings,
             retrying: model.prs.error) { model.prs.refresh(look: true) }
        let next: State = model.prs.updated == nil ? .waiting(loading: model.prs.loading) : model.projectSummaries.isEmpty ? .empty : .projects
        guard next != state else { return }
        state = next
        sessions = nil
        body.removeAll()
        switch next {
        case .waiting(let loading):
            body.add(NSTextField.note(loading ? String(localized: "Loading pull requests…") : String(localized: "Connect to load pull requests."), color: .secondaryLabelColor))
        case .empty:
            // Usage is the agents', not a project's: it shows before there is a project too.
            body.add(DashboardUsageSection(shell: shell))
            body.add(noProjects())
        case .projects:
            body.add(DashboardTotals(model: model))
            body.add(DashboardUsageSection(shell: shell))
            let section = DashboardSessionsSection(model: model)
            sessions = section
            body.add(section)
            needsLayout = true
        }
    }

    private func noProjects() -> NSView {
        let tile = PaintedView(), icon = NSImageView()
        tile.radius = 12
        tile.border = Theme.palette.hairline.nsColor
        icon.image = .glyph("folder", size: 17)
        icon.contentTintColor = Theme.palette.ink2.nsColor
        icon.fill(tile)
        icon.setAccessibilityElement(false)
        NSLayoutConstraint.activate([tile.widthAnchor.constraint(equalToConstant: 44), tile.heightAnchor.constraint(equalToConstant: 44)])
        let title = NSTextField.note(String(localized: "No projects yet"), font: .systemFont(ofSize: 13, weight: .semibold), color: Theme.palette.ink2.nsColor)
        let hint = NSTextField.note(String(localized: "Add one with New Project to track its pull requests and tickets."), font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
        for label in [title, hint] { label.alignment = .center; label.preferredMaxLayoutWidth = 260 }
        let stack = NSStackView(views: [tile, title, hint])
        stack.orientation = .vertical
        stack.spacing = 5
        stack.setCustomSpacing(14, after: tile)
        stack.edgeInsets = NSEdgeInsets(top: 40, left: 0, bottom: 40, right: 0)
        return stack
    }
}

/// The headline numbers, each the size of the list it opens: the user's own pull requests, the
/// ones waiting on them, their own failing, and their tickets once a tracker answers. One ruled
/// strip, a cell each; a narrow page puts them two to a row.
private final class DashboardTotals: WidthPlaced {
    private let model: ProjectsHomeViewModel
    private var cells: [DashboardTotal] = []
    private var rules: [PaintedView] = []
    private var observing: Observing?

    init(model: ProjectsHomeViewModel) {
        self.model = model
        super.init()
        // Automation's table: a lightly filled box with a hairline edge.
        color = .wash(0.015)
        radius = 10
        border = Theme.palette.hairline.nsColor
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end() }

    private func update() {
        let model = model, prs = model.prs, tickets = model.tickets.available
        if cells.count != (tickets ? 4 : 3) {
            cells.forEach { $0.removeFromSuperview() }
            cells = [
                DashboardTotal(String(localized: "Your open pull requests"), id: "dashboard-total-open") { model.showPullRequests(.authored) },
                DashboardTotal(String(localized: "Waiting on you"), tag: (String(localized: "Needs you"), ProjectsHomePalette.stageChip(.needsYou)),
                               id: "dashboard-total-waiting") { model.showPullRequests(.assigned) },
                DashboardTotal(String(localized: "Your failing checks"), tag: (String(localized: "Failing"), ProjectsHomePalette.criticalChip),
                               id: "dashboard-total-failing") { model.showPullRequests(.authored) }]
            if tickets { cells.append(DashboardTotal(String(localized: "Tickets assigned"), id: "dashboard-total-tickets") { model.showTickets() }) }
            cells.forEach(addSubview)
        }
        cells[0].show(prs.distinct(prs.mine))
        cells[1].show(prs.waiting)
        cells[2].show(prs.distinct(prs.mine.filter { $0.checks == .failing }))
        if tickets {
            cells[3].show(model.project.map { id in model.projectSummaries.first { $0.id == id }?.tickets ?? 0 } ?? model.tickets.rows.count)
        }
        needsLayout = true
    }

    override func place(in width: CGFloat) -> CGFloat {
        let perRow = width >= DashboardOverviewPage.splitWidth ? cells.count : 2, each = (width - CGFloat(perRow - 1)) / CGFloat(perRow)
        var y: CGFloat = 0, lines: [NSRect] = []
        for start in stride(from: 0, to: cells.count, by: perRow) {
            let row = cells[start ..< min(start + perRow, cells.count)], height = row.map { $0.height(for: each) }.max() ?? 0
            if start > 0 { lines.append(NSRect(x: 0, y: y, width: width, height: 1)); y += 1 }
            for (index, cell) in row.enumerated() { cell.frame = NSRect(x: CGFloat(index) * (each + 1), y: y, width: each, height: height) }
            // A short last row keeps its cells the width of the ones above.
            for index in 1 ..< perRow { lines.append(NSRect(x: CGFloat(index) * (each + 1) - 1, y: y, width: 1, height: height)) }
            y += height
        }
        while rules.count > lines.count { rules.removeLast().removeFromSuperview() }
        while rules.count < lines.count { let rule = PaintedView(Theme.palette.hairline.nsColor); rules.append(rule); addSubview(rule) }
        zip(rules, lines).forEach { $0.frame = $1 }
        return y
    }
}

/// An Overview total: what it counts and how many, a cell of the totals strip that opens that list,
/// washed under the pointer. A critical count above zero says it needs a look.
private final class DashboardTotal: HoverTile {
    private let open: () -> Void
    private let name: NSTextField
    private let figure = NSTextField.line()
    private let badge: TintTag?
    private let id_: String

    /// `tag` is what a count above zero is tagged with: a failure in red, a wait on the user in amber.
    init(_ title: String, tag: (text: String, tint: TagTint)? = nil, id: String, open: @escaping () -> Void) {
        self.open = open
        id_ = id
        // A long translation wraps rather than truncating; the strip keeps a row one height.
        name = .note(title, font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
        name.maximumNumberOfLines = 2
        badge = tag.map { tag in let view = TintTag(); view.show(tag.text, tag.tint); return view }
        super.init(radius: 0)
        over = Theme.palette.surfaceHover.nsColor.faded(0.6)
        for part in [name, figure, badge].compactMap({ $0 as NSView? }) { part.setAccessibilityElement(false); addSubview(part) }
        show(0)
    }
    func show(_ value: Int) {
        let base = NSFont.monospacedDigitSystemFont(ofSize: 26, weight: .semibold)
        let font = base.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: 26) } ?? base
        figure.attributedStringValue = NSAttributedString(string: value.formatted(), attributes: [.font: font, .foregroundColor: NSColor.labelColor, .kern: -0.5])
        badge?.isHidden = value == 0
        describe([name.stringValue, badge?.isHidden == false ? badge?.accessibilityLabel() : nil, value.formatted()].compactMap { $0 }.joined(separator: ", "), identifier: id_)
        needsLayout = true
    }
    private func nameSize(_ width: CGFloat) -> NSSize {
        let tagged = badge?.isHidden == false ? (badge?.intrinsicContentSize.width ?? 0) + 8 : 0
        return name.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: max(20, width - 36 - tagged), height: 34)) ?? .zero
    }
    func height(for width: CGFloat) -> CGFloat {
        32 + max(ceil(nameSize(width).height), 20) + 6 + ceil(figure.fittingSize.height)
    }
    override func layout() {
        super.layout()
        let size = nameSize(bounds.width), number = figure.fittingSize
        name.frame = NSRect(x: 18, y: 16, width: ceil(size.width), height: ceil(size.height))
        if let badge { let width = badge.intrinsicContentSize.width; badge.frame = NSRect(x: bounds.width - 20 - width, y: 16, width: width, height: 20) }
        figure.frame = NSRect(x: 18, y: 16 + max(ceil(size.height), 20) + 6, width: max(0, bounds.width - 36), height: ceil(number.height))
    }
    override func press() { open() }
}

/// The picked project's sprint board, the whole team's, to move and assign; with no project
/// picked, or one without a board, the projects that have one. The board fills the page rather than scrolling with it: each column
/// scrolls on its own.
private final class DashboardBoardPage: NSView {
    private let model: ProjectsHomeViewModel
    private let place = NSView()
    private var board: (model: WebBoardViewModel, sprint: NSTextField, refresh: OutlineButton)?
    private var asked: [String]?
    private var observing: Observing?

    init(bar: NSView, model: ProjectsHomeViewModel) {
        self.model = model
        super.init(frame: .zero)
        for view in [bar, place] { view.translatesAutoresizingMaskIntoConstraints = false; addSubview(view) }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 28), trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: 28).belowRequired,
            bar.topAnchor.constraint(equalTo: topAnchor, constant: 12), place.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 20),
            place.leadingAnchor.constraint(equalTo: bar.leadingAnchor), place.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            bottomAnchor.constraint(equalTo: place.bottomAnchor, constant: 20).belowRequired])
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    private func update() {
        if let board = model.board {
            if self.board?.model !== board { show(board) }
            self.board?.sprint.stringValue = board.sprintTitle ?? ""
            self.board?.refresh.busy = board.loading
            return
        }
        board = nil
        let model = model, projects = model.projectShowsBoard ? [] : model.prs.projects.filter { model.boardProjectIDs.contains($0.id) }
        let words = model.projectShowsBoard ? String(localized: "Connect to load the board.")
            : model.project != nil ? String(localized: "This project has no sprint board. Turn on Show board in its Settings.")
            : String(localized: "Pick a project to see its sprint board.")
        let next = [words] + projects.flatMap { [$0.id, $0.name] }
        guard asked != next else { return }
        asked = next
        place.subviews.forEach { $0.removeFromSuperview() }
        let column = ColumnStack(spacing: 12, insets: NSEdgeInsets(top: 4, left: 0, bottom: 0, right: 0)), chips = FlowBar(gap: 4, lineGap: 6)
        column.add(NSTextField.note(words, font: .systemFont(ofSize: 13), color: Theme.palette.ink3.nsColor))
        chips.show(projects.map { project in ChipButton(project.name, identifier: "dashboard-board-project-\(project.id)") { model.selectProject(project.id) } })
        column.add(chips)
        place.addSubview(column)
        NSLayoutConstraint.activate([column.leadingAnchor.constraint(equalTo: place.leadingAnchor), column.trailingAnchor.constraint(equalTo: place.trailingAnchor),
                                     column.topAnchor.constraint(equalTo: place.topAnchor)])
    }

    private func show(_ board: WebBoardViewModel) {
        asked = nil
        place.subviews.forEach { $0.removeFromSuperview() }
        let sprint = NSTextField.line(font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
        let refresh = OutlineButton.refresh(String(localized: "Sprint board"), id: "board") { board.reload() }
        let bar = NSStackView.bar([BoardFilters(board: board)], [sprint, refresh], spacing: 12), columns = WebBoardView(model: board)
        for view in [bar, columns] { view.translatesAutoresizingMaskIntoConstraints = false; place.addSubview(view) }
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: place.leadingAnchor), bar.trailingAnchor.constraint(equalTo: place.trailingAnchor), bar.topAnchor.constraint(equalTo: place.topAnchor),
            columns.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 20), columns.leadingAnchor.constraint(equalTo: place.leadingAnchor),
            columns.trailingAnchor.constraint(equalTo: place.trailingAnchor), columns.bottomAnchor.constraint(equalTo: place.bottomAnchor)])
        self.board = (board, sprint, refresh)
    }
}
