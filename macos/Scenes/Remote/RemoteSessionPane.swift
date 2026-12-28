import AppKit

/// The context pane of a paired Mac's session, in the window's inspector column as a session's own is
/// (`SessionWorkspacePane`): that Mac's tabs in the strip, and the picked one's live picture under it.
/// The tabs are that Mac's: they are opened, closed and ordered there, and picked here.
final class RemoteSessionPane: NSViewController {
    private let model: RemoteTerminalModel
    private let track = TabTrack()
    private var picture: NSView?
    private var observing: [Observing] = []

    /// What the pane's toggle, alone in the toolbar's section, takes of the strip's end, and a gap before it
    /// (measured as `SessionWorkspacePane.toggleInset` is).
    private static let toggleInset: CGFloat = 45 + 8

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
        root.addSubview(track)
        track.select = { [model] in model.browser.select($0) }
        observing = [
            // Before the picture is made: it reads the tab picked.
            Observing(changed: { [model] in Self.watches(model) }) { [model] in if $0 { model.checkTab() } },
            Observing { [weak self] in self?.update() },
        ]
    }

    private func update() {
        let tabs = model.tabs.map { tab in
            TabTrack.Tab(id: tab.id, title: tab.title, icon: NSImage(systemSymbolName: tab.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular)), closable: false)
        }
        track.show(tabs, active: model.browser.tab, scope: model.sessionID, edits: 0)
        // Only while the pane is open: that Mac's panel is this viewer's for as long as it is watched.
        let shown = Self.watches(model)
        guard shown != (picture != nil) else { return }
        picture?.removeFromSuperview()
        picture = nil
        guard shown, let read = model.browserRead else { return }
        let page = RemoteBrowserView(task: model.sessionID, model: model.browser, read: read)
        view.addSubview(page)
        picture = page
        view.needsLayout = true
    }

    private static func watches(_ model: RemoteTerminalModel) -> Bool { model.showsPane && model.browserRead != nil }

    private func layout() {
        let bounds = view.bounds, top = view.safeAreaInsets.top
        track.frame = NSRect(x: 12, y: 0, width: max(0, bounds.width - 12 - Self.toggleInset), height: top)
        picture?.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    }

    isolated deinit { observing.forEach { $0.end() } }

    private final class Root: PaintedView {
        weak var controller: RemoteSessionPane?
        override func layout() { super.layout(); controller?.layout() }
    }
}
