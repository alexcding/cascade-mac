import AppKit
import Observation

/// The main window's columns, as AppKit lays out Xcode's: the sidebar, the screen
/// (`ScreenColumnController`), and the shown workspace's context pane as the inspector. The toolbar tracks
/// both dividers, so each column has its own section of it (`MainToolbarController`). AppKit keeps
/// each column to its minimum width, so no drag or window resize can squeeze one to nothing.
///
/// The pane column follows the workspace on show: open while its pane is (`showsInspector`), and
/// the other way round, a pane the user collapses or opens from the divider or a menu is told to
/// its workspace.
@MainActor final class MainSplitViewController: NSSplitViewController {
    private let coordinator: AppCoordinator
    private let sidebarItem: NSSplitViewItem
    private let contentItem: NSSplitViewItem
    private let paneItem: NSSplitViewItem
    /// The pane state last asked of the column; a collapse that differs came from the user.
    private var expectedCollapsed = true
    /// The workspace on show when the pane was last set, to tell a toggle from a switch.
    private var shownWorkspace: ObjectIdentifier?
    private var collapseObservation: NSKeyValueObservation?
    private var sidebarObservation: NSKeyValueObservation?
    private var contentObservation: NSKeyValueObservation?
    /// No widths saved yet: the first time the window shows, the sidebar opens at its ideal width.
    private var needsInitialWidths = false
    private static let autosaveName = "CascadeMainColumns"

    init(model: AppViewModel) {
        let coordinator = model.coordinator
        self.coordinator = coordinator
        let sidebar = MainSidebarController(coordinator: coordinator)
        let content = ScreenColumnController(model: model)
        // The pane draws its own tab strip under the toolbar, clear of the toolbar's pane toggle.
        let pane = PaneColumnController(coordinator: coordinator)
        sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebar)
        sidebarItem.minimumThickness = MainWindowMetrics.sidebarMin
        sidebarItem.maximumThickness = MainWindowMetrics.sidebarMax
        contentItem = NSSplitViewItem(viewController: content)
        contentItem.minimumThickness = MainWindowMetrics.contentMin
        paneItem = NSSplitViewItem(inspectorWithViewController: pane)
        paneItem.minimumThickness = MainWindowMetrics.paneMin
        paneItem.maximumThickness = NSSplitViewItem.unspecifiedDimension
        paneItem.canCollapse = true
        // Full height, as Xcode's inspector is: the column reaches the window's top, under the
        // toolbar's pane section, which holds the pane toggle and tracks the divider
        // (`SessionWorkspaceToolbar`); the pane draws its own bar in that zone (`SessionWorkspacePane`).
        // Equal holding priorities: a window resize is shared between the screen and the pane in
        // proportion, as it was between the terminal and the pane before.
        paneItem.holdingPriority = contentItem.holdingPriority
        paneItem.isCollapsed = true
        // Folded while the pane is maximized, so the pane takes the screen's column too.
        contentItem.canCollapse = true
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addSplitViewItem(sidebarItem)
        addSplitViewItem(contentItem)
        addSplitViewItem(paneItem)
        // AppKit's own key for the widths it saves under `autosaveName`.
        needsInitialWidths = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames \(Self.autosaveName)") == nil
        splitView.autosaveName = Self.autosaveName
        // AppKit changes the column on the main thread: from the divider, a menu, or `observePane`.
        collapseObservation = paneItem.observe(\.isCollapsed) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.paneCollapsedChanged(self.paneItem.isCollapsed)
            }
        }
        // The toolbar shows the sidebar's toggle alone while the sidebar is collapsed.
        // The screen's column folds only for a maximized pane; dragged shut by the divider, it
        // comes back, as the workspace was not maximized.
        contentObservation = contentItem.observe(\.isCollapsed) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, self.contentItem.isCollapsed,
                      self.coordinator.inspectorWorkspace?.model.paneMaximized != true else { return }
                // On the next turn: not from inside AppKit's own change of the property.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.coordinator.inspectorWorkspace?.model.paneMaximized != true else { return }
                    self.contentItem.isCollapsed = false
                }
            }
        }
        sidebarObservation = sidebarItem.observe(\.isCollapsed, options: [.initial]) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let collapsed = self.sidebarItem.isCollapsed
                if self.coordinator.sidebarCollapsed != collapsed { self.coordinator.sidebarCollapsed = collapsed }
            }
        }
        observePane()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        applyTitlebar()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard needsInitialWidths else { return }
        needsInitialWidths = false
        splitView.setPosition(MainWindowMetrics.sidebarIdeal, ofDividerAt: 0)
    }

    private func observePane() {
        let (open, folded, shown) = withObservationTracking {
            _ = coordinator.shownDeckWorkspace?.model.showsTerminal
            return (coordinator.showsPaneColumn, coordinator.inspectorWorkspace?.model.paneMaximized == true, coordinator.paneOwner)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observePane() }
        }
        applyTitlebar()
        // Shown or hidden in its own workspace, the pane slides, as an inspector does. Anything
        // else — another workspace, a screen with no pane — switches at once, as the toolbar does.
        let animated = shown != nil && shown == shownWorkspace && view.window?.isVisible == true
        shownWorkspace = shown
        let collapsed = !open
        expectedCollapsed = collapsed
        // The screen's column folds for a maximized pane and comes back with it restored or shut.
        if contentItem.isCollapsed != folded {
            if animated && paneItem.isCollapsed == collapsed { slide { contentItem.animator().isCollapsed = folded } }
            else { contentItem.isCollapsed = folded; settle() }
        }
        guard paneItem.isCollapsed != collapsed else { return }
        if animated {
            slide { paneItem.animator().isCollapsed = collapsed }
        } else {
            paneItem.isCollapsed = collapsed
            settle()
            // The deck has already sized the workspace it just showed to the column as it was, and
            // AppKit lays the columns out again only on its next pass: a frame of the new session at
            // the last one's width, which its chat visibly jumps from. Lay them out before it draws.
            if view.window?.isVisible == true { splitView.layoutSubtreeIfNeeded() }
        }
    }

    /// Slides a column open or shut with the screen's terminals held at one size, so that each is given its new one once.
    private func slide(_ change: () -> Void) {
        let content = contentItem.viewController.view
        // All the room there is up to the window's edge, which a pane that shuts leaves it.
        let widening = splitView.bounds.maxX - content.convert(content.bounds, to: splitView).maxX
        terminals(in: content).forEach { $0.hold(widening: widening) }
        slides += 1
        let slide = slides
        NSAnimationContext.runAnimationGroup { _ in change() } completionHandler: { [weak self] in
            // Another begun meanwhile ends them both.
            MainActor.assumeIsolated { if let self, slide == self.slides { self.settle() } }
        }
    }
    private var slides = 0
    /// Not while the screen's column is folded: its terminal, with no room at all, stays as it was until the column is back.
    private func settle() {
        guard !contentItem.isCollapsed else { return }
        terminals(in: contentItem.viewController.view).forEach { $0.letGo() }
    }
    private func terminals(in view: NSView) -> [WorkspaceTerminalView] {
        (view as? WorkspaceTerminalView).map { [$0] } ?? view.subviews.flatMap(terminals)
    }

    /// The toolbar over a terminal and its pane is the window's own backdrop in both sections. AppKit
    /// gives the screen's section a scroll-edge effect that the pane's section cannot have, so the
    /// two would not match; a workspace scrolls nothing under the toolbar — the terminal and the pane
    /// both start below it — so it has no use for the effect. Every other screen keeps it.
    private func applyTitlebar() {
        view.window?.titlebarAppearsTransparent = coordinator.shownDeckWorkspace?.model.showsTerminal == true
            || coordinator.shownRemoteSession != nil
    }

    /// The pane's divider stops where the screen's column reaches its minimum. Past that point AppKit
    /// carries the drag on into the sidebar, shrinking it to its own minimum, and then collapses the
    /// screen's column (it may collapse, for Maximize Panel), which `contentObservation` opens again:
    /// dragged further, the columns jumped between the two. Stop the drag before it shrinks
    /// the sidebar. AppKit asks the controller for this limit during a drag.
    override func splitView(_ splitView: NSSplitView, constrainSplitPosition proposed: CGFloat,
                            ofSubviewAt index: Int) -> CGFloat {
        guard index == 1, !contentItem.isCollapsed else { return proposed }
        let sidebar = sidebarItem.viewController.view
        let start = sidebarItem.isCollapsed ? 0
            : sidebar.convert(sidebar.bounds, to: splitView).maxX + splitView.dividerThickness
        return max(proposed, start + contentItem.minimumThickness)
    }

    /// A collapse the column was not asked for came from the divider or a menu: the workspace hears
    /// of it, and its model then asks for the state the column is already in.
    private func paneCollapsedChanged(_ collapsed: Bool) {
        guard collapsed != expectedCollapsed else { return }
        expectedCollapsed = collapsed
        if let remote = coordinator.shownRemoteSession { return remote.setPaneShown(!collapsed) }
        guard let workspace = coordinator.shownDeckWorkspace, workspace.model.canToggleContext else {
            // Nothing to show: the column goes back.
            paneItem.isCollapsed = true
            expectedCollapsed = true
            return
        }
        workspace.model.setContextPresented(!collapsed)
    }
}

enum MainWindowMetrics {
    static let sidebarMin: CGFloat = 230
    static let sidebarMax: CGFloat = 420
    static let sidebarIdeal: CGFloat = 250
    /// The least a screen, and the terminal beside an open pane, can be and still be used.
    static let contentMin: CGFloat = 360
    /// The least the context pane can be.
    static let paneMin: CGFloat = 320
}

/// The sidebar's column: its list over the backdrop, once the root model exists.
private final class MainSidebarController: NSViewController {
    private let coordinator: AppCoordinator
    private var list: SidebarView?
    private var observing: Observing?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    isolated deinit { observing?.end() }

    override func loadView() {
        view = SidebarBackdropView()
        observing = Observing(reading: { [coordinator] in coordinator.rootModel }) { [weak self] in self?.show($0) }
    }
    private func show(_ model: RootViewModel?) {
        list?.removeFromSuperview()
        list = model.map { SidebarView(viewModel: $0) }
        list?.fill(view)
    }
}

/// The context pane's column: the shown workspace's pane (`SessionWorkspaceDeck`). The pane stays while the column shuts,
/// so what closes is the pane that was open: not an empty one, nor the hidden pane of the session switched to. The
/// column reaches the window's top, under the toolbar's pane section, which AppKit reports to the
/// pane as the safe area. An opaque background covers the inspector glass while a page loads.
private final class PaneColumnController: NSViewController {
    private let coordinator: AppCoordinator
    private let deck = SessionWorkspaceDeck(part: .pane)
    /// A paired Mac's session has no workspace here: its pane stands over the deck, there while
    /// the column shuts too, so the last session's is not seen in its place.
    private var remote: (id: ObjectIdentifier, page: NSViewController)?
    /// A device pixel of the pane's own at its leading edge, against the split view's divider, which is one device pixel in the
    /// screen's last: together a point. AppKit's alone was too faint; a point of ours beside it made a point and a half.
    private let edge = PaintedView(Theme.palette.border.nsColor)
    private var observing: Observing?

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = PaintedView(.windowBackgroundColor)
        addChild(deck)
        deck.view.fill(view)
        view.addSubview(edge)
        observing = Observing { [weak self] in self?.update() }
    }

    private func update() {
        deck.update(workspaces: coordinator.deckWorkspaces, shown: coordinator.inspectorWorkspace)
        let session = coordinator.shownRemoteSession
        guard session.map(ObjectIdentifier.init) != remote?.id else { return }
        remote?.page.view.removeFromSuperview()
        remote?.page.removeFromParent()
        remote = nil
        guard let session else { return }
        let page = RemoteSessionPane(model: session)
        addChild(page)
        page.view.fill(view)
        view.addSubview(edge)
        remote = (ObjectIdentifier(session), page)
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        edge.frame = NSRect(x: 0, y: 0, width: 1 / (view.window?.backingScaleFactor ?? 2), height: view.bounds.height)
    }

    isolated deinit { observing?.end() }
}
