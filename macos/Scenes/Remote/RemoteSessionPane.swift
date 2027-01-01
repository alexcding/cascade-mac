import AppKit

/// The context pane of a paired Mac's session, in the window's inspector column as a session's own is
/// (`SessionWorkspacePane`), and looking as that does: an icon for each kind of thing on Liquid Glass, the kind's tabs in one row under it
/// (`RemoteTabRow`), and the picked tab's live picture. The tabs are that Mac's: picked, opened and closed here as there, and ordered there.
final class RemoteSessionPane: NSViewController {
    private let model: RemoteTerminalModel
    private let strip = IconSwitch(label: String(localized: "Panel"), identifier: "remote-pane-kind")
    private let row: RemoteTabRow
    private let rule = PaintedView(Theme.palette.border.nsColor)
    /// What is under the row: the picture, or word of why there is none.
    private enum Body: Equatable { case picture, simulator, desktop, newPage, empty(PaneKind), nothing }
    private var shown: Body?
    private var part: NSView?
    private var observing: [Observing] = []

    init(model: RemoteTerminalModel) {
        self.model = model
        row = RemoteTabRow(model: model)
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = Root(.windowBackgroundColor)
        root.controller = self
        view = root
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
        view.setAccessibilityIdentifier("remote-session-pane")
        [strip, row, rule].forEach(root.addSubview)
        strip.select = { [model] id in
            if id == DesktopShare.tab { return model.showDesktop() }
            PaneKind(rawValue: id).map(model.showKind)
        }
        observing = [
            // Before the picture is made: it reads the tab picked.
            Observing(changed: { [model] in Self.watches(model) }) { [model] in if $0 { model.checkTab() } },
            Observing(changed: { [model] in model.agentState()?.tabs ?? [] }) { [model] _ in model.settleTabs() },
            Observing(changed: { [model] in model.browser.tabs }) { [model] _ in model.settleTabs() },
            Observing { [weak self] in self?.update() },
        ]
    }

    private func update() {
        let desktop = model.showsDesktop && model.offersDesktop
        // Remote Access last, as it is no kind of that Mac's pane.
        let items = model.kinds.map { PillBar.Segment(id: $0.rawValue, title: $0.title, symbol: $0.symbol) }
            + (model.offersDesktop ? [PillBar.Segment(id: DesktopShare.tab, title: String(localized: "Remote Access"), symbol: "display")] : [])
        strip.show(items, selection: desktop ? DesktopShare.tab : model.kind?.rawValue ?? "", of: model.sessionID)
        row.isHidden = desktop || !RemoteTabRow.shows(model)
        rule.isHidden = row.isHidden
        view.needsLayout = true
        // Only while the pane is open: that Mac's panel is this viewer's for as long as it is watched.
        let next: Body? = if !model.showsPane { nil } else if desktop { model.browserRead == nil ? nil : .desktop } else if model.newPage { .newPage } else if let kind = model.asking { .empty(kind) } else if model.showsNoTab { .nothing }
            else if model.browserRead == nil { nil } else { model.showsSimulator ? .simulator : .picture }
        guard next != shown else { return }
        shown = next
        part?.removeFromSuperview()
        part = next.flatMap(make)
        part.map(view.addSubview)
    }

    private func make(_ body: Body) -> NSView? {
        switch body {
        case .picture, .simulator:
            guard let read = model.browserRead else { return nil }
            let page = { [model] in RemoteBrowserView(task: model.sessionID, model: model.browser, read: read) }
            guard body == .simulator, let open = model.simulator else { return page() }
            return RemoteSimulatorView(task: model.sessionID, open: open, panel: page)
        case .desktop:
            guard let read = model.browserRead else { return nil }
            return RemoteBrowserView(task: model.sessionID, model: model.desktop, read: read)
        case .newPage: return PaneNote(symbol: PaneKind.web.symbol, title: String(localized: "No page open"), hint: String(localized: "Search, or enter an address above."))
        case .empty(.web): return PaneNote.web { [model] in model.newTab(.web) }
        case .empty(.simulator): return PaneNote.simulator { [model] in model.newTab(.simulator) }
        case .empty:
            return PaneNote.terminal(String(localized: "Opens a shell in \(model.folder).")) { [model] in model.newTab(.terminal) }
        case .nothing: return PaneNote(title: String(localized: "Nothing open in this panel"), hint: "")
        }
    }

    private static func watches(_ model: RemoteTerminalModel) -> Bool {
        model.showsPane && model.browserRead != nil && !model.showsDesktop && !model.showsNoTab && !model.newPage && model.asking == nil
    }

    private func layout() {
        let bounds = view.bounds, size = strip.intrinsicContentSize
        var top = view.safeAreaInsets.top
        strip.frame = NSRect(x: 12, y: (top - size.height) / 2, width: max(0, min(size.width, bounds.width - 12 - PaneControls.toggleInset)), height: size.height)
        if !row.isHidden {
            row.frame = NSRect(x: 0, y: top, width: bounds.width, height: TabRow.height)
            rule.frame = NSRect(x: 0, y: row.frame.maxY, width: bounds.width, height: Theme.Size.hairline)
            top = rule.frame.maxY
        }
        part?.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }

    isolated deinit { observing.forEach { $0.end() } }

    private final class Root: PaintedView {
        weak var controller: RemoteSessionPane?
        override func layout() { super.layout(); controller?.layout() }
    }
}
