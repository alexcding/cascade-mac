import AppKit

/// The review's controls, in a row under the pane's tab strip while Diff's tab is shown
/// (`SessionWorkspacePane`): Changes and History on the Pull Requests page's switch, the same `PillBar` at the same size,
/// then Commit and the changed files' toggle. The same buttons over History, so switching moves nothing: Commit still commits the working changes, and
/// the changed files' toggle waits.
final class ReviewBar: NSView, NSPopoverDelegate {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private let sections = PillBar(label: String(localized: "Diff"), identifier: "review-section")
    private let spinner = NSProgressIndicator.small()
    private lazy var commit = BarWords(String(localized: "Commit…"), symbol: "checkmark.circle", identifier: "commit-changes") { [model] in model.diff?.requestActions() }
    private lazy var files = FileTreeToggle { [model] in model.diff?.filesShown.toggle() }
    private lazy var buttons = BarCluster([commit, files], inset: 4)
    /// The diff whose Commit is up, and the popover it is in.
    private var asking: (diff: DiffViewModel, popover: NSPopover)?
    private var observing: Observing?

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel) {
        self.context = context
        self.model = model
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("workspace-review-bar")
        sections.select = { id in if let section = ReviewSection(rawValue: id) { context.setReviewSection(section) } }
        [sections, buttons, spinner].forEach(addSubview)
        observing = Observing { [weak self] in self?.update() }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func update() {
        let diff = model.diff, actions = diff?.actions
        sections.show([ReviewSection.changes, .history].map { .init(id: $0.rawValue, title: $0.title) }, selection: context.reviewSection.rawValue, of: context.id)
        spinner.turn(diff?.showsProgress == true)
        buttons.isHidden = diff == nil
        commit.isHidden = actions == nil
        commit.isEnabled = actions?.busy != true
        files.show(diff?.filesShown == true, enabled: context.reviewSection == .changes && diff?.hasNoChanges != true)
        buttons.invalidateIntrinsicContentSize()
        buttons.needsLayout = true
        needsLayout = true
        ask(diff?.coordinator.showsActions == true ? diff : nil)
    }

    /// Commit and Push opens under the button that asks for it.
    private func ask(_ diff: DiffViewModel?) {
        guard diff !== asking?.diff else { return }
        if let popover = asking?.popover { asking = nil; popover.close() }
        // Kept hidden while another tab is shown: it opens once there is a button to open under.
        guard let diff, let actions = diff.actions, window != nil, !isHiddenOrHasHiddenAncestor else { return }
        layoutSubtreeIfNeeded()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.contentViewController = GitChangesController(model: actions)
        asking = (diff, popover)
        popover.show(relativeTo: commit.bounds, of: commit, preferredEdge: .maxY)
    }
    /// A click outside leaves it open mid-commit, for what comes of it to be seen.
    func popoverShouldClose(_ popover: NSPopover) -> Bool { asking?.diff.actions?.busy != true }
    /// Closed by itself, by a click outside it: the presentation is over.
    func popoverDidClose(_ notification: Notification) {
        guard let asking, notification.object as? NSPopover === asking.popover else { return }
        self.asking = nil
        asking.diff.coordinator.actionsClosed()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { asking?.popover.close() } else { arrived() }
    }
    private func arrived() { DispatchQueue.main.async { [weak self] in if self?.window != nil { self?.update() } } }
    override func viewDidUnhide() { super.viewDidUnhide(); arrived() }
    override func viewDidHide() { super.viewDidHide(); asking?.popover.close() }

    override func layout() {
        super.layout()
        let side: CGFloat = 12, gap: CGFloat = 8, height = CompactTabMetrics.pillHeight, y = (bounds.height - height) / 2
        let taken = buttons.isHidden ? 0 : buttons.intrinsicContentSize.width
        buttons.frame = NSRect(x: bounds.width - side - taken, y: y, width: taken, height: height)
        let room = bounds.width - 2 * side - (taken > 0 ? taken + gap : 0)
        let tall = Theme.Size.toolbarControl
        sections.frame = NSRect(x: side, y: ((bounds.height - tall) / 2).rounded(), width: max(0, min(sections.intrinsicContentSize.width, room)), height: tall)
        // After the sections, or over their end where there is no room for it.
        spinner.frame = NSRect(x: min(sections.frame.maxX + gap, side + room - 16), y: bounds.midY - 8, width: 16, height: 16)
    }

    isolated deinit { observing?.end() }
}

/// The button that shows or hides a file tree beside what it lists, its folder filled — in the
/// same grey — while the tree is shown: the editor's worktree files and the diff's changed files alike.
@MainActor func FileTreeToggle(press: @escaping () -> Void) -> BarButton {
    BarButton(String(localized: "Show Files"), symbol: "folder", identifier: "toggle-file-tree", press: press)
}
extension BarButton {
    func show(_ shown: Bool, enabled: Bool) {
        show(shown ? String(localized: "Hide Files") : String(localized: "Show Files"), symbol: shown ? "folder.fill" : "folder", enabled: enabled,
             hint: shown ? String(localized: "Hide the files") : String(localized: "Show the files"))
    }
}

/// Diff's tab under its controls: the working changes with their files beside them, or the history.
final class ReviewBody: NSViewController {
    private enum Content: Equatable { case history(ObjectIdentifier), changes(ObjectIdentifier, files: Bool), unchanged, nothing }
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private var shown: Content?
    private var part: NSViewController?
    /// Kept as its files come and go beside it.
    private var pane: (diff: DiffViewModel, view: DiffPane)?
    private var observing: Observing?

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel) {
        self.context = context
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func loadView() {
        view = NSView()
        observing = Observing { [weak self] in self?.update() }
    }

    private func update() {
        let next: Content = switch context.reviewSection {
        case .history: model.history.map { .history(ObjectIdentifier($0)) } ?? .nothing
        case .changes, .files: model.diff.map { $0.hasNoChanges ? .unchanged : .changes(ObjectIdentifier($0), files: $0.filesShown) } ?? .nothing
        }
        guard next != shown else { return }
        shown = next
        part?.view.removeFromSuperview()
        part?.removeFromParent()
        part = nil
        switch next {
        case .history: part = model.history.map { ViewHolder(GitHistoryPane(model: $0)) }
        case .changes(_, let files):
            guard let diff = model.diff else { break }
            let view = pane.flatMap { $0.diff === diff ? $0.view : nil } ?? DiffPane(model: diff)
            pane = (diff, view)
            // The changed files to the right of the diff, split as the editor's tree is; choosing one scrolls the diff to it.
            part = files ? ThinSplitViewController(ViewHolder(view), .init(min: 200), ViewHolder(FileTreePanel(ChangedFilesSource(diff))),
                                                   .init(min: 120, ideal: 240, max: 400)) : ViewHolder(view)
        case .unchanged:
            part = ViewHolder(PaneNote(symbol: WorkspaceTool.changes.symbol, title: String(localized: "No changes"), hint: String(localized: "Edits in this worktree show here."),
                                       step: .init(title: String(localized: "Show History"), identifier: "show-history") { [context] in context.setReviewSection(.history) }))
        case .nothing: break
        }
        switch next { case .changes, .unchanged: break; case .history, .nothing: pane = nil }
        if let part { addChild(part); part.view.fill(view) }
    }

    isolated deinit { observing?.end() }
}
