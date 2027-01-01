import AppKit

/// A session's context pane, beside its terminal: the window's inspector column, which reaches the
/// window's top (`MainSplitViewController`). The pane draws its strip of icons, one a kind, in the title-bar zone, as
/// Xcode's inspector does — AppKit reports the zone as the safe area — clear of the toolbar's pane
/// toggle at its trailing end. The strip is part of the column, so it slides with it, and showing
/// or hiding the pane changes no toolbar item. Under it is one row and no more:
/// web pages' tabs, the selected one the address, its suggestions hanging under it over the page (`AddressRow`); or the tabs of a
/// kind that may have several (`PaneTabRow`). Code's Changes tab alone has a second: its review controls (`ReviewBar`).
///
/// A workspace with no terminal has its pages and tools on the screen itself, the strip in a row of its own there.
@MainActor final class SessionWorkspacePane: NSViewController {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private let onScreen: Bool
    private let content: WorkspaceBodyController

    /// The row under the strip. One left is kept, hidden, as the body's views are (`WorkspaceBodyController`).
    private enum Row { case review, address }
    private var row: Row?
    private var rows: [Row: NSView] = [:]
    private var rowView: NSView? { row.flatMap { rows[$0] } }
    private let strip: PaneTabStrip
    private var suggestions: AddressSuggestionList?
    private var tabs: PaneTabRow?
    private let zone = NSView()
    /// The pane's lines are the colour of its line against the screen (`PaneColumnController`'s edge).
    private let rule = PaintedView(Theme.palette.border.nsColor)
    private let topRule = PaintedView(Theme.palette.border.nsColor)
    private var observing: [Observing] = []

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel, onScreen: Bool = false) {
        self.context = context
        self.model = model
        self.onScreen = onScreen
        content = WorkspaceBodyController(context: context, model: model)
        strip = PaneTabStrip(context: context, model: model, trailing: onScreen ? 12 : PaneControls.inset)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = Root()
        root.controller = self
        view = root
        addChild(content)
        [content.view, strip, rule, topRule].forEach(root.addSubview)
        topRule.isHidden = !onScreen
        if !onScreen {
            // The title-bar zone, which lays the pane out again as it changes.
            zone.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(zone)
            NSLayoutConstraint.activate([zone.topAnchor.constraint(equalTo: root.topAnchor), zone.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                                         zone.widthAnchor.constraint(equalToConstant: 0),
                                         zone.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor)])
        }
        observing = [
            Observing { [weak self] in self?.update() },
            Observing(reading: { [context] in PaneTabRow.shows(context) }) { [weak self] in self?.showTabs($0) },
            Observing(reading: { [model] in model.simulator == nil }) { [model] ended in if ended { model.leaveEnded(.simulator) } },
            Observing(reading: { [model] in model.buildTerminal == nil }) { [model] ended in if ended { model.leaveEnded(.output) } },
        ]
    }

    private func update() {
        // Code's one view has its controls in its own panel (`CodeController`).
        let next: Row? = if model.showsChanges { nil } else if let page = context.activePage, page !== context.emptyPage { .address } else { nil }
        guard next != row else { return }
        rowView?.isHidden = true
        row = next
        rowView?.isHidden = false
        view.needsLayout = true
        guard let next, rowView == nil else { return }
        let made: NSView = switch next {
        case .review: ReviewBar(context: context, model: model)
        case .address: AddressRow(context: context, model: model)
        }
        rows[next] = made
        view.addSubview(made)
        if next == .address {
            // It shows and hides itself, with the address being typed.
            let list = AddressSuggestionList(context: context, model: model)
            list.resized = { [weak self] in self?.view.needsLayout = true }
            view.addSubview(list)
            suggestions = list
        }
    }

    private func showTabs(_ on: Bool) {
        if on, tabs == nil {
            let row = PaneTabRow(context: context, model: model)
            view.addSubview(row)
            tabs = row
        }
        tabs?.isHidden = !on
        view.needsLayout = true
    }

    fileprivate func layout() {
        let bounds = view.bounds, hairline = Theme.Size.hairline
        var top: CGFloat = 0
        if onScreen {
            topRule.frame = NSRect(x: 0, y: 0, width: bounds.width, height: hairline)
            strip.frame = NSRect(x: 0, y: hairline, width: bounds.width, height: CompactTabMetrics.barHeight)
        } else {
            strip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: zone.frame.height)
        }
        top = strip.frame.maxY
        let tabs = tabs.flatMap { $0.isHidden ? nil : $0 }
        rule.isHidden = row == nil && tabs == nil
        // Code's tabs stand over its Changes tab's review controls.
        if let tabs {
            tabs.frame = NSRect(x: 0, y: top, width: bounds.width, height: TabRow.height)
            top = tabs.frame.maxY
        }
        if let rowView {
            rowView.frame = NSRect(x: 0, y: top, width: bounds.width, height: TabRow.height)
            if row == .address, let suggestions {
                let width = min(560, bounds.width)
                suggestions.frame = NSRect(x: (bounds.width - width) / 2, y: top + TabRow.height - 4, width: width, height: suggestions.height)
            }
            top = rowView.frame.maxY
        }
        if !rule.isHidden {
            rule.frame = NSRect(x: 0, y: top, width: bounds.width, height: hairline)
            top = rule.frame.maxY
        }
        content.view.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }

    isolated deinit { observing.forEach { $0.end() } }

    private final class Root: NSView {
        weak var controller: SessionWorkspacePane?
        override var isFlipped: Bool { true }
        override func layout() { super.layout(); controller?.layout() }
    }
}
