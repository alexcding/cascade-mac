import AppKit

/// A session's context pane, beside its terminal: the window's inspector column, which reaches the
/// window's top (`MainSplitViewController`). The pane draws its tab strip in the title-bar zone, as
/// Xcode's inspector does — AppKit reports the zone as the safe area — clear of the toolbar's pane
/// toggle at its trailing end. The strip is part of the column, so it slides with it, and showing
/// or hiding the pane changes no toolbar item. Over a web page the next row is its navigation and
/// address, the field's suggestions hanging under it over the page; a new tab has none until it is
/// made a web page, as Raycast Agents' panel has no address. Over Diff, its review controls.
///
/// A workspace with no terminal has its pages and tools on the screen itself, the strip in a row of its own there.
@MainActor final class SessionWorkspacePane: NSViewController {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private let onScreen: Bool
    private let content: WorkspaceBodyController

    /// The row under the strip.
    private enum Row { case review, address }
    private var row: Row?
    private var rowView: NSView?
    private let strip: PaneTabStrip
    private var suggestions: AddressSuggestionList?
    private let zone = NSView()
    private let rule = PaintedView(.separatorColor)
    private let topRule = PaintedView(.separatorColor)
    private var observing: [Observing] = []

    /// What the toolbar's pane section takes of the zone's trailing end — New Tab, Maximize Panel
    /// and the pane's toggle — and a gap before it, so the track's end stays in sight. No item has a
    /// view to measure: the three end 6pt from the window's edge, the first's leading edge 122pt in
    /// (measured from a capture of the window).
    private static let toggleInset: CGFloat = 122 + 8

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel, onScreen: Bool = false) {
        self.context = context
        self.model = model
        self.onScreen = onScreen
        content = WorkspaceBodyController(context: context, model: model)
        strip = PaneTabStrip(context: context, model: model, trailing: onScreen ? 12 : Self.toggleInset)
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
            Observing(reading: { [model] in model.simulator == nil }) { [model] ended in if ended { model.leaveEndedSimulator() } },
        ]
    }

    private func update() {
        let next: Row? = if model.showsChanges { .review } else if context.activePage?.controls.showsAddressRow == true { .address } else { nil }
        guard next != row else { return }
        row = next
        rowView?.removeFromSuperview()
        suggestions?.removeFromSuperview()
        suggestions = nil
        rowView = switch next {
        case .review: ReviewBar(context: context, model: model)
        case .address: AddressRow(context: context, model: model)
        case nil: nil
        }
        if let rowView { view.addSubview(rowView) }
        if next == .address {
            let list = AddressSuggestionList(context: context, model: model)
            list.resized = { [weak self] in self?.view.needsLayout = true }
            view.addSubview(list)
            suggestions = list
        }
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
        rule.isHidden = row == nil
        if let rowView {
            rowView.frame = NSRect(x: 0, y: top, width: bounds.width, height: row == .review ? ReviewBar.height : CompactTabMetrics.barHeight)
            if let suggestions {
                let width = min(560, bounds.width)
                suggestions.frame = NSRect(x: (bounds.width - width) / 2, y: top + 52, width: width, height: suggestions.height)
            }
            rule.frame = NSRect(x: 0, y: rowView.frame.maxY, width: bounds.width, height: hairline)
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
