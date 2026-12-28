import AppKit

/// How Overview lays out the sessions: one list grouped by project, or a board by stage.
enum DashboardSessionLayout: String, CaseIterable, Identifiable {
    case list, board
    var id: String { rawValue }
    var title: String {
        switch self {
        case .list: String(localized: "List")
        case .board: String(localized: "Board")
        }
    }
    static let key = "dashboard.sessions.layout"
}

/// Overview under its totals: what waits on the user, in an amber box of its own, then every
/// session, either listed under its project or on the board by what it needs next. Every box is at
/// `SessionCorner.box` and anything inside one at `SessionCorner.card`. Everything shown is what the
/// app already holds (`DashboardSession`); a click on a session shows it. A session that only changes what it does is written over in
/// its row; the rows are made again when there are others.
final class DashboardSessionsSection: ColumnStack {
    /// Wide enough for the board's columns in one row; narrower, they pair up.
    var wide = true { didSet { if wide != oldValue, layout == .board { DispatchQueue.main.async { [weak self] in self?.update() } } } }

    private struct Shape: Equatable {
        struct Lane: Equatable { let id: String, name: String, symbol: String, error: String?, active: Int, rows: [String], chats: [String] }
        let layout: DashboardSessionLayout, wide: Bool, lanes: [Lane], waiting: [String], columns: [[String]]
    }
    private let model: ProjectsHomeViewModel
    private let defaults: UserDefaults
    private var layout: DashboardSessionLayout
    private var chips: [ChipButton] = []
    private let place = ColumnStack(spacing: 16)
    private var shape: Shape?
    private var shownRows: [any SessionShowing] = []
    private var chats: [DashboardChatRowView] = []
    private var timer: Timer?
    private var observing: Observing?

    init(model: ProjectsHomeViewModel, defaults: UserDefaults = .standard) {
        self.model = model
        self.defaults = defaults
        layout = defaults.string(forKey: DashboardSessionLayout.key).flatMap(DashboardSessionLayout.init) ?? .list
        super.init(spacing: 16)
        // The tabs' own chips, so the choice reads as one of the page's controls.
        chips = DashboardSessionLayout.allCases.map { choice in
            ChipButton(choice.title, identifier: "dashboard-sessions-layout-\(choice.id)") { [weak self] in self?.choose(choice) }
        }
        let switches = NSStackView(views: chips)
        switches.spacing = 2
        add(NSStackView.bar([NSTextField.line(String(localized: "Sessions"), font: .systemFont(ofSize: 14, weight: .medium))], [switches], spacing: 12))
        add(place)
        observing = Observing { [weak self] in self?.update() }
    }
    isolated deinit { observing?.end(); timer?.invalidate() }

    private func choose(_ choice: DashboardSessionLayout) {
        layout = choice
        defaults.set(choice.rawValue, forKey: DashboardSessionLayout.key)
        update()
    }

    private func update() {
        let lanes = model.shownSessionLanes, columns = model.sessionColumns(lanes)
        let waiting = lanes.flatMap(\.rows).filter { $0.stage == .needsYou }
        for (chip, choice) in zip(chips, DashboardSessionLayout.allCases) { chip.show(choice.title, count: nil, active: layout == choice) }
        let next = Shape(layout: layout, wide: wide || layout == .list, lanes: lanes.map { lane in
            .init(id: lane.id, name: lane.summary.name, symbol: lane.symbol, error: lane.summary.syncError,
                  active: lane.rows.filter { $0.stage == .needsYou || $0.stage == .working }.count, rows: lane.rows.map(\.id), chats: lane.chats.map(\.id))
        }, waiting: waiting.map(\.id), columns: layout == .board ? columns.map { $0.rows.map(\.id) } : [])
        if next != shape {
            shape = next
            shownRows = []
            chats = []
            place.removeAll()
            if !waiting.isEmpty { place.add(needsYou(waiting)) }
            switch layout {
            case .list: place.add(list(lanes))
            // An empty board is four empty columns: one line says it instead.
            case .board where lanes.contains { !$0.rows.isEmpty }: place.add(board(columns))
            case .board: place.add(Self.nothing())
            }
        }
        let rows = Dictionary(lanes.flatMap { lane in lane.rows.map { ($0.id, (row: $0, project: lane.summary.name)) } }, uniquingKeysWith: { first, _ in first })
        for view in shownRows { if let found = rows[view.session] { view.show(found.row, project: found.project) } }
        let talks = Dictionary(lanes.flatMap(\.chats).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for view in chats { if let chat = talks[view.chat] { view.show(chat) } }
        tick(every: rows.isEmpty ? nil : rows.values.contains { $0.row.ticksBySecond } ? 5 : 60)
    }

    /// How long each call and agent have run is the one part of a row that changes with time: written
    /// again every few seconds while a call is under way, every minute otherwise.
    private func tick(every interval: TimeInterval?) {
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        timer = interval.map { interval in
            let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.shownRows.forEach { $0.timing.tell() } }
            }
            timer.tolerance = interval / 10
            return timer
        }
    }

    static func nothing() -> NSView {
        let words = NSTextField.note(String(localized: "No sessions yet"), font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
        words.alignment = .center
        let column = ColumnStack(insets: NSEdgeInsets(top: 24, left: 16, bottom: 24, right: 16))
        column.add(words)
        return column
    }

    /// The sessions waiting on an answer, across every shown project, ahead of the rest.
    private func needsYou(_ rows: [DashboardSessionRow]) -> NSView {
        let box = PaintedView(Theme.palette.attention.nsColor), column = ColumnStack(spacing: 6), ink = Theme.palette.attentionText.nsColor
        box.radius = SessionCorner.box
        box.border = Theme.palette.attentionRule.nsColor
        box.setAccessibilityElement(true)
        box.setAccessibilityRole(.group)
        box.setAccessibilityIdentifier("dashboard-needs-you")
        let title = IconWords(gap: 7, font: .monospacedDigitSystemFont(ofSize: 13, weight: .medium), color: ink)
        title.show(.glyph("exclamationmark.circle", size: 13, weight: .medium), "\(String(localized: "Needs you"))  \(rows.count.formatted())", tint: ink)
        let head = NSStackView.bar([title])
        head.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        head.heightAnchor.constraint(equalToConstant: 26).isActive = true
        column.add(head)
        for row in rows { shownRows.append(column.add(DashboardNeedsYouRow(row.id) { [model] in model.openSession(row.id) })) }
        column.pin(to: box, insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8))
        return box
    }

    // MARK: List

    /// Every shown project, a table each in Automation's look: its name above, then quiet column
    /// titles on the tinted strip and its sessions as ruled rows, in a lightly filled box.
    private func list(_ lanes: [DashboardSessionLane]) -> NSView {
        let column = ColumnStack(spacing: 20)
        for lane in lanes {
            let part = ColumnStack(spacing: 8)
            part.setAccessibilityElement(true)
            part.setAccessibilityRole(.group)
            part.setAccessibilityIdentifier("dashboard-lane-\(lane.id)")
            part.add(title(lane))
            part.add(table(lane))
            column.add(part)
        }
        return column
    }

    /// The project's icon and name, which open it, and how many of its sessions are under way. A
    /// sync that failed says so, with the reason on hover; one that worked says nothing.
    private func title(_ lane: DashboardSessionLane) -> NSView {
        let summary = lane.summary, count = lane.rows.count
        let active = lane.rows.filter { $0.stage == .needsYou || $0.stage == .working }.count
        var leading: [NSView] = [ProjectNameButton(summary.name, symbol: lane.symbol, id: summary.id) { [model] in model.openProject(summary.id) }]
        if count > 0 {
            let words = active > 0 ? AttributedString(localized: "\(active) active · ^[\(count) session](inflect: true)") : AttributedString(localized: "^[\(count) session](inflect: true)")
            leading.append(NSTextField.line(String(words.characters), font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: Theme.palette.ink3.nsColor))
        }
        var trailing: [NSView] = []
        if let error = summary.syncError {
            let failed = NSTextField.line(String(localized: "Sync failed"), font: .systemFont(ofSize: 12), color: Theme.palette.criticalText.nsColor)
            failed.toolTip = error
            trailing = [failed]
        }
        let bar = NSStackView.bar(leading, trailing, spacing: 10)
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2)
        return bar
    }

    private func table(_ lane: DashboardSessionLane) -> NSView {
        let box = RuledBox()
        if lane.rows.isEmpty {
            box.add(Self.nothing())
        } else {
            box.add(ColumnTitles([(String(localized: "Status"), SessionColumn.status), (String(localized: "Session"), nil), (String(localized: "Doing now"), nil),
                                  (String(localized: "Pull request"), SessionColumn.pullRequest), (String(localized: "Agent"), SessionColumn.agent)], gap: SessionColumn.spacing))
            for row in lane.rows { shownRows.append(box.add(DashboardSessionRowView(row.id) { [model] in model.openSession(row.id) })) }
        }
        if !lane.chats.isEmpty {
            box.add(ColumnTitles([(String(localized: "Chats"), nil)], gap: 0))
            for chat in lane.chats { chats.append(box.add(DashboardChatRowView(chat.id) { [model] in model.openChat(chat.id) })) }
        }
        return box
    }

    // MARK: Board

    /// Every stage, a column each sharing the page's width; one with no session says so.
    private func board(_ columns: [(stage: DashboardSessionStage, rows: [DashboardSessionRow])]) -> NSView {
        let grid = ColumnStack(spacing: 16), perRow = wide ? columns.count : 2
        for start in stride(from: 0, to: columns.count, by: perRow) {
            let row = NSStackView(views: columns[start ..< min(start + perRow, columns.count)].map(well))
            row.alignment = .top
            row.distribution = .fillEqually
            row.spacing = 16
            grid.add(row)
        }
        return grid
    }

    private func well(_ column: (stage: DashboardSessionStage, rows: [DashboardSessionRow])) -> NSView {
        // A grey well, so the white cards stand off it.
        let well = PaintedView(.wash(0.03)), stack = ColumnStack(spacing: 8), chip = TintTag()
        well.radius = SessionCorner.box
        well.setAccessibilityElement(true)
        well.setAccessibilityRole(.group)
        well.setAccessibilityIdentifier("dashboard-stage-\(column.stage.id)")
        chip.show(column.stage.title, ProjectsHomePalette.stageChip(column.stage))
        let count = NSTextField.line(column.rows.count.formatted(), font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: Theme.palette.ink3.nsColor)
        let head = NSStackView.bar([chip], [count])
        head.edgeInsets = NSEdgeInsets(top: 2, left: 2, bottom: 4, right: 2)
        stack.add(head)
        if column.rows.isEmpty { stack.add(DashedNote(String(localized: "No sessions"))) }
        for row in column.rows { shownRows.append(stack.add(DashboardSessionCard(row.id) { [model] in model.openSession(row.id) })) }
        stack.pin(to: well, insets: NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10))
        return well
    }
}

/// The list's columns: fixed widths for the short ones, the session and what it is doing sharing
/// the rest.
private enum SessionColumn {
    /// Wide enough for the longest stage tag, so every tag starts and the session after it lines up.
    static let status: CGFloat = 84
    static let pullRequest: CGFloat = 150
    static let agent: CGFloat = 92
    static let spacing: CGFloat = 14
    /// A box's inner edge, for its headers and rows alike.
    static let inset: CGFloat = 16
}

/// The section's corners: a box's, as Automation's table and the totals strip have, and anything
/// nested in one.
private enum SessionCorner {
    static let box: CGFloat = 10
    static let card: CGFloat = 8
}

/// A row's columns across `width`: those with no width of their own share what is left.
func columnFrames(_ widths: [CGFloat?], gap: CGFloat, inset: CGFloat = 16, in width: CGFloat) -> [(x: CGFloat, width: CGFloat)] {
    let fixed = widths.compactMap { $0 }.reduce(0, +), open = widths.filter { $0 == nil }.count
    let share = max(0, (width - 2 * inset - fixed - gap * CGFloat(widths.count - 1)) / CGFloat(max(1, open)))
    var x = inset
    return widths.map { column in
        let size = column ?? share
        defer { x += size + gap }
        return (x, size)
    }
}

/// A table's quiet column titles, on a tinted strip.
final class ColumnTitles: PaintedView {
    private let labels: [NSTextField]
    private let widths: [CGFloat?]
    private let gap: CGFloat

    init(_ columns: [(title: String, width: CGFloat?)], gap: CGFloat) {
        labels = columns.map { column in
            let label = NSTextField.line()
            label.attributedStringValue = NSAttributedString(string: column.title.localizedUppercase, attributes: [
                .font: NSFont.systemFont(ofSize: 10.5, weight: .medium), .foregroundColor: Theme.palette.ink3.nsColor, .kern: 0.5])
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
            return label
        }
        widths = columns.map(\.width)
        self.gap = gap
        super.init(.wash(0.025))
        labels.forEach(addSubview)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 36) }
    override func layout() {
        super.layout()
        for (label, column) in zip(labels, columnFrames(widths, gap: gap, in: bounds.width)) {
            let height = ceil(label.fittingSize.height)
            label.frame = NSRect(x: column.x - 2, y: (bounds.height - height) / 2, width: column.width + 4, height: height)
        }
    }
}

/// A line of text in a dashed outline.
private final class DashedNote: NSView {
    private let words: NSTextField
    init(_ text: String) {
        words = .line(text, font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
        super.init(frame: .zero)
        words.translatesAutoresizingMaskIntoConstraints = false
        addSubview(words)
        NSLayoutConstraint.activate([words.centerXAnchor.constraint(equalTo: centerXAnchor), words.centerYAnchor.constraint(equalTo: centerYAnchor),
                                     heightAnchor.constraint(equalToConstant: 56)])
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func draw(_ dirty: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: SessionCorner.card, yRadius: SessionCorner.card)
        path.setLineDash([4, 3], count: 2, phase: 0)
        Theme.palette.hairline.nsColor.setStroke()
        path.stroke()
    }
}

/// A project's icon and name, which open its page.
private final class ProjectNameButton: HoverTile {
    private let words = IconWords(gap: 8, font: .systemFont(ofSize: 14, weight: .medium))
    private let open: () -> Void
    init(_ name: String, symbol: String, id: String, open: @escaping () -> Void) {
        self.open = open
        super.init(radius: 4)
        over = .clear
        words.show(.project(symbol, size: 14), name, tint: Theme.palette.ink3.nsColor)
        words.pin(to: self)
        toolTip = String(localized: "Open \(name)")
        describe(name, identifier: "dashboard-project-\(id)")
    }
    override var intrinsicContentSize: NSSize { words.fittingSize }
    override func press() { open() }
}

// MARK: - Rows

/// Shows one session, and is told of its changes.
@MainActor private protocol SessionShowing: NSView {
    var session: String { get }
    var timing: SessionTiming { get }
    func show(_ row: DashboardSessionRow, project: String)
}

/// How long the session's call and agent have run.
@MainActor private final class SessionTiming {
    let label = NSTextField.line(font: .monospacedDigitSystemFont(ofSize: 12, weight: .regular), color: Theme.palette.ink3.nsColor)
    var row: DashboardSessionRow? { didSet { tell() } }
    func tell() {
        let text = row?.timing(now: Date()) ?? ""
        if label.stringValue != text { label.stringValue = text; label.superview?.needsLayout = true }
    }
}

/// A session's tile: the whole of it shows the session.
private class SessionTile: HoverTile {
    let session: String
    let timing = SessionTiming()
    private let open: () -> Void

    init(_ session: String, radius: CGFloat, border: NSColor? = nil, open: @escaping () -> Void) {
        self.session = session
        self.open = open
        super.init(radius: radius, border: border)
        translatesAutoresizingMaskIntoConstraints = false
    }
    override func press() { open() }
    /// Puts a label on its own line of the tile, `x` where its letters start.
    func put(_ label: NSTextField, x: CGFloat, y: CGFloat, width: CGFloat) {
        label.frame = NSRect(x: x - 2, y: y, width: max(0, width + 4), height: ceil(label.fittingSize.height))
    }
}

/// One session waiting on the user: its name, its project and branch, and how long it has waited.
private final class DashboardNeedsYouRow: SessionTile, SessionShowing {
    private let name = NSTextField.line(font: .systemFont(ofSize: 13, weight: .medium))
    private let detail = NSTextField.line(font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
    private let chevron = NSImageView()

    init(_ id: String, open: @escaping () -> Void) {
        super.init(id, radius: SessionCorner.card, border: Theme.palette.attentionRule.nsColor, open: open)
        rest = .windowBackgroundColor
        chevron.image = .glyph("chevron.right", size: 11, weight: .semibold)
        chevron.contentTintColor = Theme.palette.ink3.nsColor
        for part in [name, detail, timing.label, chevron] as [NSView] { part.setAccessibilityElement(false); addSubview(part) }
    }
    func show(_ row: DashboardSessionRow, project: String) {
        name.stringValue = row.session.title
        detail.stringValue = [project, row.detail].filter { !$0.isEmpty }.joined(separator: " · ")
        timing.row = row
        toolTip = String(localized: "Show \(row.session.title)")
        describe([row.session.title, detail.stringValue, timing.label.stringValue].joined(separator: ", "), identifier: "dashboard-needs-you-\(row.id)")
        needsLayout = true
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 50) }
    override func layout() {
        super.layout()
        let time = timing.label.fittingSize.width, mark = chevron.image?.size ?? .zero
        chevron.frame = NSRect(x: bounds.width - 12 - mark.width, y: (bounds.height - mark.height) / 2, width: mark.width, height: mark.height)
        put(timing.label, x: chevron.frame.minX - 12 - time + 4, y: (bounds.height - ceil(timing.label.fittingSize.height)) / 2, width: time - 4)
        let room = timing.label.frame.minX - 24
        put(name, x: 12, y: 9, width: room)
        put(detail, x: 12, y: 26, width: room)
    }
}

/// A session's row: its stage's tag, name over branch and ticket, what it is doing over how long,
/// its pull request and its agent. The whole row shows the session.
private final class DashboardSessionRowView: SessionTile, SessionShowing {
    private let badge = TintTag()
    private let name = NSTextField.line(font: .systemFont(ofSize: 13, weight: .medium))
    private let detail = NSTextField.line(font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
    private let activity = NSTextField.line(cut: .byTruncatingMiddle)
    private let pull = PullRequestWords()
    private let agent = IconWords()

    init(_ id: String, open: @escaping () -> Void) {
        super.init(id, radius: 0, open: open)
        over = .wash(0.04)
        for part in [badge, name, detail, activity, timing.label, pull, agent] as [NSView] { part.setAccessibilityElement(false); addSubview(part) }
    }
    func show(_ row: DashboardSessionRow, project: String) {
        badge.show(row.stateLabel, ProjectsHomePalette.stageChip(row.stage))
        name.stringValue = row.session.title
        detail.stringValue = row.detail
        detail.isHidden = row.detail.isEmpty
        // The tool, a little heavier, then what it acted on.
        let parts = row.activityParts, words = NSMutableAttributedString(string: parts.lead, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: NSColor.labelColor])
        if !parts.rest.isEmpty { words.append(NSAttributedString(string: " \(parts.rest)", attributes: [.font: NSFont.systemFont(ofSize: 12.5), .foregroundColor: NSColor.labelColor])) }
        let line = NSMutableParagraphStyle()
        line.lineBreakMode = .byTruncatingMiddle
        words.addAttribute(.paragraphStyle, value: line, range: NSRange(location: 0, length: words.length))
        activity.attributedStringValue = words
        timing.row = row
        pull.show(row.pr)
        agent.show(agent: row.session.cli)
        toolTip = String(localized: "Show \(row.session.title)")
        describe([row.stateLabel, row.session.title, row.detail, words.string, timing.label.stringValue, pull.said, agent.words.stringValue].filter { !$0.isEmpty }.joined(separator: ", "),
                 identifier: "dashboard-session-\(row.id)")
        needsLayout = true
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 46) }
    override func layout() {
        super.layout()
        let columns = columnFrames([SessionColumn.status, nil, nil, SessionColumn.pullRequest, SessionColumn.agent], gap: SessionColumn.spacing, in: bounds.width)
        badge.frame = NSRect(x: columns[0].x, y: (bounds.height - 20) / 2, width: min(badge.intrinsicContentSize.width, SessionColumn.status), height: 20)
        func pair(_ top: NSTextField, _ under: NSTextField, _ column: (x: CGFloat, width: CGFloat)) {
            let first = ceil(top.fittingSize.height), second = under.isHidden || under.stringValue.isEmpty ? 0 : ceil(under.fittingSize.height) + 1
            let y = (bounds.height - first - second) / 2
            put(top, x: column.x, y: y, width: column.width)
            put(under, x: column.x, y: y + first + 1, width: column.width)
        }
        pair(name, detail, columns[1])
        pair(activity, timing.label, columns[2])
        for (view, column) in [(pull, columns[3]), (agent, columns[4])] as [(NSView, (x: CGFloat, width: CGFloat))] {
            view.frame = NSRect(x: column.x, y: (bounds.height - 18) / 2, width: column.width, height: 18)
        }
    }
}

/// A chat session's row in its project's lane, in the session rows' columns: its state, its title,
/// its agent. The whole row opens the chat.
private final class DashboardChatRowView: SessionTile {
    var chat: String { session }
    private let badge = TintTag()
    private let name = IconWords(gap: 6, font: .systemFont(ofSize: 13, weight: .medium))
    private let agent = IconWords()

    init(_ id: String, open: @escaping () -> Void) {
        super.init(id, radius: 0, open: open)
        over = .wash(0.04)
        for part in [badge, name, agent] as [NSView] { part.setAccessibilityElement(false); addSubview(part) }
    }
    func show(_ chat: DashboardChat) {
        badge.show(chat.stateLabel, ProjectsHomePalette.stageChip(chat.stage))
        name.show(.glyph("bubble.left", size: 11), chat.title, tint: Theme.palette.ink3.nsColor)
        agent.show(agent: chat.cli)
        toolTip = String(localized: "Show \(chat.title)")
        describe([chat.stateLabel, chat.title, agent.words.stringValue].joined(separator: ", "), identifier: "dashboard-chat-\(chat.id)")
        needsLayout = true
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 44) }
    override func layout() {
        super.layout()
        let columns = columnFrames([SessionColumn.status, nil, SessionColumn.agent], gap: SessionColumn.spacing, in: bounds.width)
        badge.frame = NSRect(x: columns[0].x, y: 12, width: min(badge.intrinsicContentSize.width, SessionColumn.status), height: 20)
        name.frame = NSRect(x: columns[1].x, y: 13, width: columns[1].width, height: 18)
        agent.frame = NSRect(x: columns[2].x, y: 13, width: columns[2].width, height: 18)
    }
}

/// A session on the board: its project and ticket, its name, what it waits on or does, then its
/// agent, its pull request and how long it has run.
private final class DashboardSessionCard: SessionTile, SessionShowing {
    private let place = NSTextField.line(font: .systemFont(ofSize: 11.5), color: Theme.palette.ink3.nsColor)
    private let name = NSTextField.note(font: .systemFont(ofSize: 13, weight: .medium))
    private let activity = NSTextField.line(cut: .byTruncatingMiddle)
    private let agent = IconWords()
    private let checks = IconWords(gap: 4, font: .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular), color: Theme.palette.ink3.nsColor)
    // Wraps rather than cuts off: a narrow card puts the run time on a line of its own.
    private let foot = FlowBar(gap: 12, lineGap: 4)

    init(_ id: String, open: @escaping () -> Void) {
        super.init(id, radius: SessionCorner.card, border: Theme.palette.hairline.nsColor, open: open)
        rest = .windowBackgroundColor
        name.maximumNumberOfLines = 2
        name.cell?.truncatesLastVisibleLine = true
        let column = ColumnStack(spacing: 5)
        column.add(place)
        column.add(name)
        column.add(activity, after: 9)
        column.add(foot)
        foot.show([agent, checks, timing.label])
        column.pin(to: self, insets: NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12))
        setContentHuggingPriority(.init(1), for: .vertical)
    }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric) }
    func show(_ row: DashboardSessionRow, project: String) {
        place.stringValue = [project, row.session.ticket ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        name.stringValue = row.session.title
        let parts = row.activityParts, waiting = row.stage == .needsYou
        activity.stringValue = waiting ? String(localized: "Waiting for your answer") : "\(parts.lead) \(parts.rest)"
        activity.font = .systemFont(ofSize: 12, weight: waiting ? .medium : .regular)
        activity.textColor = waiting ? Theme.palette.attentionText.nsColor : Theme.palette.ink2.nsColor
        agent.show(agent: row.session.cli)
        checks.isHidden = row.pr == nil
        if let pr = row.pr { checks.show(pr.checks.sessionMark, pr.number, tint: pr.checks.sessionTint) }
        timing.row = row
        timing.label.isHidden = timing.label.stringValue.isEmpty
        foot.needsLayout = true
        describe([place.stringValue, row.session.title, activity.stringValue, agent.words.stringValue, row.pr?.number ?? "", timing.label.stringValue].filter { !$0.isEmpty }.joined(separator: ", "),
                 identifier: "dashboard-session-card-\(row.id)")
    }
}

/// The open pull request on the session's branch: its checks as a circled mark, grey while they pass or run, red when one fails, its number
/// and its review state.
private final class PullRequestWords: NSStackView {
    private let mark = IconWords(gap: 6, font: .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular))
    private let review = NSTextField.line(font: .systemFont(ofSize: 12), color: Theme.palette.ink3.nsColor)
    private(set) var said = ""

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        spacing = 4
        detachesHiddenViews = true
        clips()
        mark.words.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        addArrangedSubview(mark)
        addArrangedSubview(review)
        review.setContentHuggingPriority(.init(1), for: .horizontal)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func show(_ pr: DashboardRow?) {
        mark.isHidden = pr == nil
        review.textColor = pr == nil ? Theme.palette.ink3.nsColor.faded(0.75) : Theme.palette.ink3.nsColor
        review.stringValue = pr.map { $0.reviewLabel ?? String(localized: "Open") } ?? String(localized: "No pull request")
        if let pr { mark.show(pr.checks.sessionMark, pr.number, tint: pr.checks.sessionTint) }
        mark.toolTip = pr?.checks.sessionLabel
        said = [pr?.checks.sessionLabel, pr?.number, review.stringValue].compactMap { $0 }.joined(separator: ", ")
    }
}

private extension DashboardRow.Checks {
    /// The checks in the lanes' words.
    var sessionLabel: String {
        switch self {
        case .passing: String(localized: "Checks passing")
        case .running: String(localized: "Checks running")
        case .failing: String(localized: "Checks failing")
        case .unknown: String(localized: "No checks")
        }
    }
    var sessionMark: NSImage? {
        let symbol = switch self {
        case .passing: "checkmark.circle"
        case .running: "circle.dotted"
        case .failing: "xmark.circle"
        case .unknown: "circle"
        }
        return .glyph(symbol, size: 12, weight: .medium, label: sessionLabel)
    }
    @MainActor var sessionTint: NSColor { self == .failing ? Theme.palette.criticalText.nsColor : Theme.palette.ink3.nsColor }
}
