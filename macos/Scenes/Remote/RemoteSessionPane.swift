import AppKit

/// The context pane of a paired Mac's session, in the window's inspector column as a session's own is
/// (`SessionWorkspacePane`): that Mac's tabs in the strip, and the picked one's live picture under it.
/// The tabs are that Mac's: picked, opened and closed here as there, and ordered there, with a "+" after them. A page has its address over it.
final class RemoteSessionPane: NSViewController {
    private let model: RemoteTerminalModel
    private let track = TabTrack()
    private let add = BarButton(String(localized: "New Tab"), symbol: "plus", identifier: "remote-new-tab")
    private lazy var adding = BarCluster([add], inset: (CompactTabMetrics.pillHeight - BarButton.side) / 2)
    private var picture: NSView?
    private var address: RemoteAddressRow?
    private var note: PaneNote?
    private var observing: [Observing] = []

    init(model: RemoteTerminalModel) {
        self.model = model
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
        [track, adding].forEach(root.addSubview)
        add.press = { [model, weak add] in
            guard let add else { return }
            NSMenu(items: model.newTabKinds.map { kind in MenuCommand(kind.title, symbol: kind.symbol) { model.newTab(kind) } }).drop(under: add)
        }
        track.select = { [model] in
            model.setNewPage(false)
            model.browser.select($0)
        }
        track.close = { [model] in model.closeTab($0) }
        observing = [
            // Before the picture is made: it reads the tab picked.
            Observing(changed: { [model] in Self.watches(model) }) { [model] in if $0 { model.checkTab() } },
            Observing(changed: { [model] in model.agentState()?.tabs ?? [] }) { [model] _ in model.settleTabs() },
            Observing(changed: { [model] in model.browser.tabs }) { [model] _ in model.settleTabs() },
            Observing { [weak self] in self?.update() },
        ]
    }

    private func update() {
        let closable = model.canChangeTabs
        let tabs = model.tabs.map { tab in
            TabTrack.Tab(id: tab.id, title: tab.title, icon: NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular)), closable: closable)
        }
        track.show(tabs, active: model.browser.tab, scope: model.sessionID, edits: model.tabEdits)
        adding.isHidden = !closable
        add.show(String(localized: "New Tab"), symbol: "plus", enabled: !model.openingTab)
        showAddress(model.showsPane && model.showsAddress)
        showNote(model.showsPane && model.showsNoTab)
        view.needsLayout = true
        // Only while the pane is open: that Mac's panel is this viewer's for as long as it is watched.
        let shown = Self.watches(model), simulator = shown && model.showsSimulator
        guard shown != (picture != nil) || simulator != (picture is RemoteSimulatorView) else { return }
        picture?.removeFromSuperview()
        picture = nil
        guard shown, let read = model.browserRead else { return }
        let page = { [model] in RemoteBrowserView(task: model.sessionID, model: model.browser, read: read) }
        let made = if simulator, let open = model.simulator { RemoteSimulatorView(task: model.sessionID, open: open, panel: page) } else { page() as NSView }
        view.addSubview(made)
        picture = made
    }

    private func showAddress(_ shown: Bool) {
        guard shown != (address != nil) else { return }
        address?.removeFromSuperview()
        address = shown ? RemoteAddressRow(model: model) : nil
        address.map(view.addSubview)
    }
    private func showNote(_ shown: Bool) {
        guard shown != (note != nil) else { return }
        note?.removeFromSuperview()
        note = shown ? PaneNote(title: String(localized: "Nothing open in this panel"), hint: String(localized: "Use ＋ to open a tab on \(model.macName).")) : nil
        note.map(view.addSubview)
    }

    private static func watches(_ model: RemoteTerminalModel) -> Bool { model.showsPane && model.browserRead != nil && !model.showsNoTab }

    private func layout() {
        let bounds = view.bounds, top = view.safeAreaInsets.top
        let size = adding.intrinsicContentSize, plus = adding.isHidden ? 0 : size.width + 8
        track.frame = NSRect(x: 12, y: 0, width: max(0, bounds.width - 12 - PaneControls.toggleInset - plus), height: top)
        adding.frame = NSRect(x: track.frame.maxX + 8, y: (top - size.height) / 2, width: size.width, height: size.height)
        let row = address == nil ? 0 : CompactTabMetrics.rowHeight
        address?.frame = NSRect(x: 0, y: top, width: bounds.width, height: row)
        for body in [picture, note] { body?.frame = NSRect(x: 0, y: top + row, width: bounds.width, height: max(0, bounds.height - top - row)) }
    }

    isolated deinit { observing.forEach { $0.end() } }

    private final class Root: PaintedView {
        weak var controller: RemoteSessionPane?
        override func layout() { super.layout(); controller?.layout() }
    }
}
