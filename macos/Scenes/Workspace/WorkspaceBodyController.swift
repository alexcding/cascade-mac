import AppKit

/// What the context pane shows under its bars: the selected tab. Diff, the web pages, and Files are kept in the window, hidden, as another is
/// shown, so going back to one builds nothing: a file tree or a diff made anew held the app for up to a tenth of a second at each switch, and a web
/// page that left the window came back blank. The rest are made as they are shown and freed as another is; what they show is their models'.
@MainActor final class WorkspaceBodyController: NSViewController {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    /// Keeps a paired device's view on its chosen tab even if someone opens another here.
    private let pinned: WorkspaceTab?

    /// Which view is up. A page and a file are one view each for every tab of their kind: another identity would move
    /// the web views to another host, or lose the tree's place.
    private enum Content: Hashable {
        case remote(ObjectIdentifier), code, review, file, page, simulator(ObjectIdentifier), files(String), device, shell(String, ObjectIdentifier?), prompt(String), chat(String), output(ObjectIdentifier?), blank
        /// Its view costs more to make than to keep.
        var stays: Bool {
            switch self { case .code, .review, .file, .page, .files: true; default: false }
        }
    }
    private var shown: Content?
    private var part: NSViewController?
    private var partView: NSView?
    /// Those left, hidden, the last one left at the end.
    private var kept: [(content: Content, part: NSViewController)] = []
    /// Diff, web pages, a file and one Files tab.
    private static let most = 4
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
        // Code is one view here, its changes, history and files alike; a paired device's view keeps a tab's own.
        if pinned == nil, model.showsChanges { return .code }
        switch selected {
        case .file: return pinned == nil ? .code : .file
        case .page: return .page
        case .tool(let tab):
            switch tab.tool {
            case .changes: return pinned == nil ? .blank : .review
            case .simulator: return model.simulator.map { $0.isEmpty ? .device : .simulator(ObjectIdentifier($0)) } ?? .blank
            // The explorer is Code's too: its files in the panel, with Changes and History on the switch over them.
            case .files: return pinned == nil ? .code : .files(tab.id)
            case .terminal:
                let shell = model.shell(for: tab)
                return shell == nil && !model.startsShell(tab) ? .prompt(tab.id) : .shell(tab.id, shell.map(ObjectIdentifier.init))
            case .chat: return .chat(tab.id)
            case .output: return .output(model.buildOutput.map(ObjectIdentifier.init))
            }
        case nil: return .blank
        }
    }

    private func update() {
        let next = content
        // A paired device's view of a tab takes the tab's own views with it (`BrowserViewport`), so none is held here for it.
        let watched = context.remotePanel != nil
        if watched { drop { _ in true } }
        if next != shown { let last = shown; shown = next; replace(with: next, last: watched ? nil : last) }
        let tabs = Set(context.tabOrder)
        drop { if case .files(let id) = $0 { !tabs.contains(id) } else { false } }
        // Code's view goes with the last of its tabs, as a Files tab's did.
        if context.tabs(of: .code).isEmpty { drop { $0 == .code } }
        prepareShell(for: next)
    }

    private func drop(_ gone: (Content) -> Bool) {
        for each in kept where gone(each.content) { release(each.part) }
        kept.removeAll { gone($0.content) }
    }
    private func release(_ part: NSViewController) {
        part.view.removeFromSuperview()
        part.removeFromParent()
    }

    private func replace(with next: Content, last left: Content?) {
        let last = part, lastView = partView
        if let at = kept.firstIndex(where: { $0.content == next }) {
            let back = kept.remove(at: at).part
            part = back
            partView = back.view
            back.view.frame = view.bounds
            back.view.isHidden = false
            return leave(last, lastView, as: left)
        }
        part = nil
        partView = nil
        switch (next, selected) {
        case (.remote, _): partView = context.remotePanel.map(LockedPanelView.init)
        case (.code, _): part = CodeController(context: context, model: model)
        case (.review, _): part = ReviewBody(context: context, model: model)
        case (.file, _):
            // Kept while another tab is shown, it stays on its file.
            weak var document: EditorDocumentViewModel?
            part = FileBrowserController(context: context, model: model) { [context, pinned] in
                if case .file(let shown) = pinned ?? context.activeID.flatMap(context.tab) { document = shown }
                return document.flatMap { document in pinned != nil || context.documents.contains { $0 === document } ? document : nil }
            }
        case (.page, _): part = BrowserPaneController(context: context, workspace: model)
        case (.simulator, _): partView = model.simulator.map(DevicePageView.init)
        case (.device, _): partView = PaneNote.simulator { [model] in model.simulator?.choose() }
        case (.files, .tool(let tab)): part = FileBrowserController(context: context, model: model, filesTab: tab)
        case (.shell, .tool(let tab)): part = model.shell(for: tab).map(TerminalPaneController.init)
        case (.prompt, .tool(let tab)):
            partView = PaneNote.terminal(model.terminalPrompt) { [model] in model.startShell(tab) }
        case (.chat, .tool(let tab)): part = PaneChatController(tab: tab, workspace: model)
        case (.output(_?), _): part = model.buildOutput.map(TerminalPaneController.init)
        case (.output(nil), _): partView = PaneNote(title: String(localized: "Starting…"), hint: "")
        default:
            partView = PaneNote(title: String(localized: "Nothing open in this panel"), hint: "")
        }
        if let part { addChild(part); partView = part.view }
        partView?.fill(view)
        // After the next one is in the window, so nothing empty is drawn between them.
        leave(last, lastView, as: left)
    }

    private func leave(_ part: NSViewController?, _ partView: NSView?, as content: Content?) {
        guard let part, let partView, let content, content.stays else {
            partView?.removeFromSuperview()
            part?.removeFromParent()
            return
        }
        // Hidden, it would keep the keyboard.
        if let focus = view.window?.firstResponder as? NSView, focus.isDescendant(of: partView) { view.window?.makeFirstResponder(nil) }
        partView.isHidden = true
        // One Files tab: each has a tree of its own.
        if case .files = content { drop { if case .files = $0 { true } else { false } } }
        kept.append((content, part))
        if kept.count > Self.most { release(kept.removeFirst().part) }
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
