import AppKit

/// The one session workspace on screen. What a page shows lives in models, which the coordinator keeps, and so do its
/// terminal's surface (`TerminalSession`) and its web views (`BrowserPage`). The screen's page is made once and given the
/// next session's model (`SessionWorkspaceController.show`), as a table's cell is given another row; a pane's, which differs
/// with its tabs, is taken down and the next one's built. Pages kept hidden cost memory for every session gone through.
///
/// The window has two decks of the same workspaces: the screen's column shows the workspace, and
/// the inspector column its context pane (`MainSplitViewController`).
@MainActor final class SessionWorkspaceDeck: NSViewController {
    /// What of a workspace a deck's page shows.
    enum Part {
        /// The workspace: its terminal, or its page when it has none.
        case workspace
        /// The context pane beside its terminal: the one the column is open for. With none, the deck
        /// keeps the pane it has, so a column that closes, or has closed, shows the pane that was
        /// open — never the hidden pane of a session just switched to, drawn until the column shuts.
        case pane
    }

    final class Container: NSView {
        weak var shown: NSView?
        override func resizeSubviews(withOldSize oldSize: NSSize) { shown?.frame = bounds }
    }

    private var page: NSViewController?
    private var shownID: ObjectIdentifier?
    /// A pane deck's pane on screen, kept while no pane is open (`Part.pane`). Always nil in the
    /// screen's deck.
    private weak var keptPane: SessionWorkspaceCoordinator?
    private let container = Container()
    /// The size each workspace's page last had (`add`).
    private var sizes: [ObjectIdentifier: NSSize] = [:]
    private let part: Part

    init(part: Part = .workspace) {
        self.part = part
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The page on screen, for tests.
    var shownPage: NSView? { page?.view }

    override func loadView() { view = container }

    func update(workspaces: [SessionWorkspaceCoordinator], shown: SessionWorkspaceCoordinator?) {
        let live = Set(workspaces.map(ObjectIdentifier.init))
        sizes = sizes.filter { live.contains($0.key) }
        if let keptPane, !live.contains(ObjectIdentifier(keptPane)) { self.keptPane = nil }
        let next = (shown ?? keptPane).flatMap { live.contains(ObjectIdentifier($0)) ? $0 : nil }
        keptPane = part == .pane ? next : nil
        let nextID = next.map(ObjectIdentifier.init)
        guard nextID != shownID else { return }
        let last = page
        if let last, let shownID, live.contains(shownID) { sizes[shownID] = last.view.frame.size }
        shownID = nextID
        if let next, let page = last as? SessionWorkspaceController {
            leaveKeyboard(of: page)
            // Its size goes with the session: the last one's terminal is out before anything is laid out.
            page.view.frame = startingFrame(of: next)
            page.show(context: next.context, model: next.model)
            settleFrame(of: page)
            return WorkspaceSwitchSignpost.endAfterCommit()
        }
        page = next.map { add($0) }
        // After the next one is in the window, so nothing empty is drawn between them.
        if let last { release(last) }
        if page != nil { WorkspaceSwitchSignpost.endAfterCommit() }
    }

    private func add(_ coordinator: SessionWorkspaceCoordinator) -> NSViewController {
        let page: NSViewController = switch part {
        case .workspace: SessionWorkspaceController(context: coordinator.context, model: coordinator.model)
        case .pane: SessionWorkspacePane(context: coordinator.context, model: coordinator.model)
        }
        addChild(page)
        page.view.frame = startingFrame(of: coordinator)
        view.addSubview(page.view)
        container.shown = page.view
        settleFrame(of: page)
        return page
    }

    /// One gone back to starts at the size it had: the column may be about to change width for it, as
    /// the context pane opens or closes for this session, and sized now its terminal would take the last
    /// session's width for a moment and its agent redraw. The column's resize sizes it, and what is
    /// still off once the column has settled is set then (`settleFrame`).
    private func startingFrame(of coordinator: SessionWorkspaceCoordinator) -> NSRect {
        NSRect(origin: .zero, size: sizes[ObjectIdentifier(coordinator)] ?? view.bounds.size)
    }
    private func settleFrame(of page: NSViewController) {
        DispatchQueue.main.async { [weak self, weak page] in
            guard let self, let page, container.shown === page.view, page.view.frame != container.bounds else { return }
            page.view.frame = container.bounds
        }
    }

    /// Keys must not reach a session nobody can see: the keyboard goes back to the window.
    private func leaveKeyboard(of page: NSViewController) {
        if let window = view.window, let responder = window.firstResponder as? NSView,
           responder.isDescendant(of: page.view) {
            window.makeFirstResponder(nil)
        }
    }
    private func release(_ page: NSViewController) {
        leaveKeyboard(of: page)
        page.view.removeFromSuperview()
        page.removeFromParent()
    }
}
