import AppKit

/// What the context pane shows under its bars: the selected tab. One tab's view is there at a time, made as the tab is
/// shown and freed as another is; what it shows is its models'.
@MainActor final class WorkspaceBodyController: NSViewController {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    /// Keeps a paired device's view on its chosen tab even if someone opens another here.
    private let pinned: WorkspaceTab?

    /// Which view is up. A page and a file are one view each for every tab of their kind: another identity would move
    /// the web views to another host, or lose the tree's place.
    private enum Content: Equatable {
        case remote(ObjectIdentifier), review, file, page, simulator(ObjectIdentifier), files(String), shell(String, ObjectIdentifier?), chat(String), output(ObjectIdentifier?), blank
    }
    private var shown: Content?
    private var part: NSViewController?
    private var partView: NSView?
    private var observing: Observing?

    private struct ShellRequest: Equatable { let tab: WorkspaceToolTab, missing: Bool, removing: Bool }
    private var shellRequest: ShellRequest?
    private var preparing: Task<Void, Never>?

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel, pinned: WorkspaceTab? = nil) {
        self.context = context
        self.model = model
        self.pinned = pinned
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView()
        observing = Observing { [weak self] in self?.update() }
    }

    private var selected: WorkspaceTab? { pinned ?? context.activeID.flatMap(context.tab) }

    private var content: Content {
        if pinned == nil, let viewport = context.remotePanel, viewport.tab == context.activeID { return .remote(ObjectIdentifier(viewport)) }
        if pinned == nil, model.showsChanges { return .review }
        switch selected {
        case .file: return .file
        case .page: return .page
        case .tool(let tab):
            switch tab.tool {
            case .changes: return pinned == nil ? .blank : .review
            case .simulator: return model.simulator.map { .simulator(ObjectIdentifier($0)) } ?? .blank
            case .files: return .files(tab.id)
            case .terminal: return .shell(tab.id, model.shell(for: tab).map(ObjectIdentifier.init))
            case .chat: return .chat(tab.id)
            case .output: return .output(model.buildOutput.map(ObjectIdentifier.init))
            }
        case nil: return .blank
        }
    }

    private func update() {
        let next = content
        if next != shown { shown = next; replace(with: next) }
        prepareShell(for: next)
    }

    private func replace(with next: Content) {
        let last = part, lastView = partView
        part = nil
        partView = nil
        switch (next, selected) {
        case (.remote, _): partView = context.remotePanel.map(LockedPanelView.init)
        case (.review, _): part = ReviewBody(context: context, model: model)
        case (.file, _): part = FileBrowserController(context: context, model: model) { [context, pinned] in
            if case .file(let document) = pinned ?? context.activeID.flatMap(context.tab) { document } else { nil }
        }
        case (.page, _): part = BrowserPaneController(context: context, workspace: model)
        case (.simulator, _): partView = model.simulator.map(DevicePageView.init)
        case (.files, .tool(let tab)): part = FileBrowserController(context: context, model: model, filesTab: tab)
        case (.shell, .tool(let tab)): part = model.shell(for: tab).map(TerminalPaneController.init)
        case (.chat, .tool(let tab)): part = PaneChatController(tab: tab, workspace: model)
        case (.output(_?), _): part = model.buildOutput.map(TerminalPaneController.init)
        case (.output(nil), _): partView = PaneNote(title: String(localized: "Starting…"), hint: "")
        default:
            partView = PaneNote(title: String(localized: "Nothing open in this panel"), hint: "")
        }
        if let part { addChild(part); partView = part.view }
        partView?.fill(view)
        // After the next one is in the window, so nothing empty is drawn between them.
        lastView?.removeFromSuperview()
        last?.removeFromParent()
    }

    /// Asked again whenever the tab has no shell and may get one: a removal that failed after ending the session's
    /// shells leaves its tabs to start new ones.
    private func prepareShell(for content: Content) {
        var next: ShellRequest?
        if pinned == nil, case .shell(_, let shell) = content, case .tool(let tab) = selected {
            next = ShellRequest(tab: tab, missing: shell == nil, removing: model.removingSession)
        }
        guard next != shellRequest else { return }
        shellRequest = next
        preparing?.cancel()
        preparing = next.map { request in Task { [model] in await model.prepareShell(request.tab) } }
    }

    isolated deinit {
        observing?.end()
        preparing?.cancel()
    }
}
