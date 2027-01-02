import AppKit

/// What Code's one view shows beside its panel: the working changes, a commit of the history, or a file.
enum CodeSection: String, CaseIterable {
    case changes, history, files
    var title: String {
        switch self {
        case .changes: String(localized: "Changes")
        case .history: String(localized: "History")
        case .files: String(localized: "Files")
        }
    }
}

/// The working changes and the history's commits, drawn by the Pull Requests page's own Changes view in its local mode
/// (`review/mod.rs` `local`): no comments, no viewed marks, nothing of GitHub's. The view asks for what it shows as it asks of a
/// pull request, and this model answers from the diff and the history the session already reads, with no call of its own to the
/// backend but for the lines of a file the patch leaves out, read from the worktree.
@MainActor @Observable final class CodeReviewModel {
    enum Shown: Equatable { case worktree, commit(String) }
    let diff: DiffViewModel
    let history: GitHistoryViewModel?
    let page: PullRequestPage
    /// The files of what is shown, for the panel's tree.
    private(set) var files: [ChangedFile] = []
    var selection: String?
    var query = ""
    var expansion = FileTreeExpansion(startsOpen: true)
    private(set) var shown: Shown = .worktree
    /// A file the view asked to open, relative to the worktree.
    @ObservationIgnored var openFile: (String) -> Void = { _ in }
    /// The working changes the view was last given: their revision, and how many files of the patch are tracked (the untracked
    /// come after them, and have nothing to discard).
    @ObservationIgnored private var given: (revision: String, tracked: Int)?
    static let preferencesKey = "codeReviewPreferences"

    init(diff: DiffViewModel, history: GitHistoryViewModel?) {
        self.diff = diff
        self.history = history
        page = PullRequestPage(.init(projectID: "", repository: "", number: 0), url: URL(fileURLWithPath: diff.worktree),
                               preferences: UserDefaults.standard.string(forKey: Self.preferencesKey) ?? "")
        page.keep = { UserDefaults.standard.set($0, forKey: Self.preferencesKey) }
        page.ask = { [weak self] method, params in
            guard let self else { throw CancellationError() }
            return try await answer(method, params)
        }
        page.openFile = { [weak self] path in self?.openFile(path) }
        page.discard = { [weak self] selection in self?.discard(selection) }
        page.show(.changes)
    }

    /// Shows the working changes or a commit, read again.
    func show(_ next: Shown) {
        shown = next
        page.load()
    }

    private func answer(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        switch method {
        case "pullRequests.changes": return try await changes()
        case "pullRequests.contents":
            guard params["head"]?.string?.hasPrefix(Self.worktree) == true else {
                throw ChatRPCError(message: String(localized: "Only the lines in a commit's patch can be shown."))
            }
            let paths = params["paths"]?.array?.compactMap(\.string) ?? []
            let root = diff.worktree
            let texts = await Task.detached { Self.read(paths, in: root) }.value
            return ["files": .object(texts.mapValues(JSONValue.string))]
        case "pullRequests.blob":
            guard params["head"]?.string?.hasPrefix(Self.worktree) == true, let path = params["path"]?.string, Self.inside(path),
                  let data = try? Data(contentsOf: URL(fileURLWithPath: diff.worktree).appendingPathComponent(path)), data.count < 20_000_000 else { return [:] }
            return ["base64": .string(data.base64EncodedString())]
        default:
            throw ChatRPCError(message: String(localized: "Not available for local changes."))
        }
    }

    /// The head the view is told for the working changes, with their revision after it, so that lines it read of the files
    /// before are read again when they change: its files are read from the worktree.
    static let worktree = "WORKTREE"

    /// What is shown now, read again while it changes under the reading: the view asks once and takes the last answer, and a
    /// load asked for while one runs is not started again, so the answer is always of what is shown at its end.
    private func changes() async throws -> JSONValue {
        for _ in 0..<8 {
            let shown = shown, revision = diff.snapshot?.revision
            let answer = try await changes(of: shown)
            if self.shown == shown, shown != .worktree || diff.snapshot?.revision == revision { return answer }
        }
        throw ChatRPCError(message: String(localized: "The changes keep changing. Try again in a moment."))
    }

    private func changes(of shown: Shown) async throws -> JSONValue {
        let root = diff.worktree
        let title: String, head: String, patch: String, untracked: [String], revision: String?
        switch shown {
        case .worktree:
            if diff.snapshot == nil { await diff.waitForRefresh() }
            guard let snapshot = diff.snapshot else { throw ChatRPCError(message: diff.error ?? String(localized: "Loading working changes…")) }
            title = String(localized: "Uncommitted changes"); patch = snapshot.diff; untracked = snapshot.untracked; revision = snapshot.revision
            head = Self.worktree + ":" + (snapshot.revision ?? UUID().uuidString)
        case .commit(let sha):
            if history?.detail?.meta.sha != sha { await history?.waitForDetail() }
            guard let detail = history?.detail, detail.meta.sha == sha else {
                throw ChatRPCError(message: history?.detailError ?? String(localized: "Loading the commit…"))
            }
            title = detail.meta.subject; head = sha; patch = detail.diff; untracked = []; revision = nil
        }
        let (whole, files, tracked) = await Task.detached { () -> (String, [ChangedFile], Int) in
            let whole = untracked.isEmpty ? patch : patch + (patch.isEmpty || patch.endsLine ? "" : "\n") + Self.added(untracked, in: root)
            return (whole, Self.files(whole), Self.sections(patch))
        }.value
        guard self.shown == shown else { return [:] }
        self.files = files
        given = revision.map { ($0, tracked) }
        if let selection, !files.contains(where: { $0.id == selection }) { self.selection = nil }
        return [
            "local": true, "tracked": .number(Double(tracked)),
            "pull": ["headRefName": .string(title), "headRefOid": .string(head), "baseRefOid": "", "state": "OPEN", "commits": [], "files": []],
            "viewer": [:], "canWrite": false, "threads": [], "patch": .string(whole), "truncated": false,
        ]
    }

    /// Asks to discard a block of the working changes, which the diff's actions confirm in a sheet (`DiscardChangeController`).
    private func discard(_ selection: [Int]) {
        guard shown == .worktree, let given, let actions = diff.actions, selection.first.map({ $0 < given.tracked }) == true else { return }
        Task { await actions.prepareDiscard(revision: given.revision, selection: selection) }
    }
    /// How many files a patch has, as the backend counts them: one for each `diff --git`.
    nonisolated static func sections(_ patch: String) -> Int {
        patch.patchLines().reduce(0) { $0 + ($1.hasPrefix("diff --git ") ? 1 : 0) }
    }

    /// Goes to a file of the patch.
    func choose(_ id: String) {
        guard let file = files.first(where: { $0.id == id }) else { return }
        selection = id
        page.go(to: "file:" + file.path)
    }

    nonisolated private static func inside(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }
    /// The files, as text, that are in the worktree and not too large to show.
    nonisolated private static func read(_ paths: [String], in root: String) -> [String: String] {
        var out: [String: String] = [:]
        for path in paths.prefix(20) where inside(path) {
            let url = URL(fileURLWithPath: root).appendingPathComponent(path)
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 4_000_000, !data.contains(0) else { continue }
            out[path] = String(decoding: data, as: UTF8.self)
        }
        return out
    }
    /// Untracked files as a patch that adds them, as `git diff` would for files added to the index.
    nonisolated static func added(_ paths: [String], in root: String) -> String {
        var out = ""
        for path in paths.prefix(500) where inside(path) && !path.hasSuffix("/") {
            let url = URL(fileURLWithPath: root).appendingPathComponent(path)
            guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { continue }
            out += "diff --git a/\(path) b/\(path)\nnew file mode 100644\n"
            if data.count > 1_000_000 || data.contains(0) { out += "Binary files /dev/null and b/\(path) differ\n"; continue }
            let text = String(decoding: data, as: UTF8.self)
            guard !text.isEmpty else { continue }
            var lines = text.components(separatedBy: "\n")
            let ended = text.endsLine
            if ended { lines.removeLast() }
            out += "--- /dev/null\n+++ b/\(path)\n@@ -0,0 +1,\(lines.count) @@\n"
            for line in lines { out += "+" + line + "\n" }
            if !ended { out += "\\ No newline at end of file\n" }
        }
        return out
    }
    /// The files a patch changes, in its order.
    nonisolated static func files(_ patch: String) -> [ChangedFile] {
        var out: [(path: String, status: ChangedFile.Status)] = []
        for line in patch.patchLines() {
            if line.hasPrefix("diff --git "), let path = GitPath.header(line) {
                out.append((path, .modified))
            } else if !out.isEmpty, line.hasPrefix("new file mode") {
                out[out.count - 1].status = .added
            } else if !out.isEmpty, line.hasPrefix("deleted file mode") {
                out[out.count - 1].status = .deleted
            } else if !out.isEmpty, line.hasPrefix("rename to ") {
                out[out.count - 1].status = .renamed
            }
        }
        return out.enumerated().map { ChangedFile(path: $1.path, status: $1.status, index: $0) }
    }

    func close() { page.close(); openFile = { _ in } }
}

/// The files of what Code's view shows, in the panel's tree; choosing one scrolls the view to it.
@MainActor final class ReviewFilesSource: FileTreeSource {
    private let review: CodeReviewModel
    init(_ review: CodeReviewModel) { self.review = review }
    var query: String { get { review.query } set { review.query = newValue } }
    var expansion: FileTreeExpansion { get { review.expansion } set { review.expansion = newValue } }
    private var nodes: [ChangedFileNode] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ChangedFileNode.tree(text.isEmpty ? review.files : review.files.filter { $0.path.localizedCaseInsensitiveContains(text) })
    }
    var items: [FileTreeItem] { FileTreeItem.list(nodes) { $0.status == .deleted } }
    var selection: String? { review.selection }
    let empty = String(localized: "No changed files")
    let name = String(localized: "Changed files"), identifier = "code-changed-files"
    func submit() { ChangedFileNode.firstFile(nodes).map { review.choose($0.id) } }
    func choose(_ id: String) { review.choose(id) }
}

/// Code's one view: on the leading side a panel with Changes, History and Files in one switch over the changed files, the commits
/// or the worktree's files, and the commit box under the changes; beside it what is shown. A button at the top of what is shown
/// hides the panel and brings it back, as the Pull Requests page's does its files, and the choice is kept.
@MainActor final class CodeController: NSViewController {
    private let context: WorkspaceContext
    private let model: SessionWorkspaceViewModel
    private let middle = NSView()
    private let panel = CodePanel()
    private var shownMiddle: String?
    private var middlePart: NSViewController?
    private let sheet = SheetSlot()
    /// Files was picked with no file to show, since the view was last hidden: coming back, or asked for the changes from
    /// elsewhere, it shows them.
    private var pickedFiles = false
    /// The changes changed while another section was up: they are read again on coming back.
    private var changesStale = false
    private var observing: [Observing] = []
    private var following: Observing?

    init(context: WorkspaceContext, model: SessionWorkspaceViewModel) {
        self.context = context
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let root = Root(middle: middle, panel: panel)
        root.toggled = { UserDefaults.standard.set(!$0, forKey: Self.panelHiddenKey) }
        // Hidden, it follows nothing, so what it lists is there as it was when it is gone back to; shown, it looks again.
        root.hid = { [weak self] in self?.pickedFiles = false; self?.following?.end(); self?.following = nil }
        root.unhid = { [weak self] in self?.follow() }
        view = root
        panel.sections.select = { [weak self] id in CodeSection(rawValue: id).map { self?.go(to: $0) } }
        panel.commit = { [weak self] in self?.commit($0) }
        follow()
        var asked = model.history?.findRequest, asker = model.history.map(ObjectIdentifier.init)
        observing = [
            // What the view draws is read again when the worktree's changes or the chosen commit are.
            Observing(changed: { [weak self] in self?.model.diff?.snapshot }) { [weak self] _ in self?.reread(.changes) },
            Observing(changed: { [weak self] in self?.model.history?.detail?.meta.sha }) { [weak self] _ in self?.reread(.history) },
            // Find puts the keyboard in History's search, which is in the panel: a hidden panel comes back for it.
            Observing(changed: { [weak self] in self?.model.history?.findRequest }) { [weak self, weak root] request in
                // Not for the request there already as it is loaded, or a history made later: only one asked of the same history.
                let owner = self?.model.history.map(ObjectIdentifier.init)
                defer { (asked, asker) = (request, owner) }
                guard owner == asker, request != asked, request != nil else { return }
                root?.reveal()
            },
        ]
    }

    /// The section on screen: Files whenever a file is, else the one picked; Files with no file only while it was just picked.
    private var section: CodeSection {
        switch context.activeID.flatMap(context.tab) {
        case .file where context.activeDocument != nil: return .files
        // The explorer's tab, a file closed with no other open.
        case .tool(let tab) where tab.tool == .files: return .files
        default: break
        }
        let picked = CodeSection(rawValue: context.reviewSection.rawValue.lowercased()) ?? .changes
        return picked == .files && !pickedFiles ? .changes : picked
    }
    private var root: String? { model.session?.worktree }
    private var files: WorktreeFilesViewModel { context.worktreeFiles }

    private func go(to next: CodeSection) {
        switch next {
        case .changes, .history:
            pickedFiles = false
            context.setReviewSection(next == .changes ? .changes : .history)
            model.openChanges()
        case .files:
            pickedFiles = true
            context.setReviewSection(.files)
            if let document = context.documents.last { context.select(.file(document)) } else { model.openChanges() }
        }
    }

    private func follow() {
        guard following == nil else { return }
        following = Observing { [weak self] in self?.update() }
    }

    private func reread(_ which: CodeSection) {
        // Hidden, the changes are read again once it is shown.
        guard following != nil else { if which == .changes { changesStale = true }; return }
        guard let review = model.codeReview else { return }
        switch (which, section) {
        case (.changes, .changes): changesStale = false; review.show(.worktree)
        case (.changes, _): changesStale = true
        case (.history, .history): if let sha = model.history?.detail?.meta.sha { review.show(.commit(sha)) }
        default: break
        }
    }

    private func update() {
        // Another kind's tab in front hides this view, whichever of the two hears of it first: it keeps what it shows until
        // Code is in front again, which it is still told of.
        guard context.kind == .code || model.showsChanges else { return }
        let section = section, review = model.codeReview, diff = model.diff
        showDiscard(section == .changes ? diff?.coordinator.discardProposal : nil)
        panel.sections.show(CodeSection.allCases.map { .init(id: $0.rawValue, title: $0.title) }, selection: section.rawValue, of: context.id)
        panel.show(section, review: review, history: model.history, files: root == nil ? nil : WorktreeFilesSource(files) { [weak self] in self?.relative },
                   actions: diff?.actions, ahead: diff?.snapshot?.ahead)
        if section == .files, let root { files.show(root: root) }
        // The middle.
        let key: String
        switch section {
        // History with no commit chosen has nothing to show: not the working changes the view last read.
        case .history where model.history?.selectedSHA == nil: key = "no-commit"
        // A worktree with nothing changed says so, as every empty tab of the pane does.
        case .changes where diff?.hasNoChanges == true: key = "no-changes"
        case .changes, .history: key = review.map { "review-\(ObjectIdentifier($0).hashValue)" } ?? "none"
        // One editor for every file tab, as a file tab's was: going from tab to tab gives it the next file.
        case .files: key = context.activeDocument == nil ? "no-file" : "file"
        }
        if key != shownMiddle {
            shownMiddle = key
            middlePart?.view.removeFromSuperview(); middlePart?.removeFromParent(); middlePart = nil
            middle.subviews.forEach { $0.removeFromSuperview() }
            switch section {
            case .changes where key == "no-changes":
                PaneNote(symbol: WorkspaceTool.changes.symbol, title: String(localized: "No changes"), hint: String(localized: "Edits in this worktree show here."),
                         step: .init(title: String(localized: "Show History"), identifier: "show-history") { [weak self] in self?.go(to: .history) }).fill(middle)
            case .history where key == "no-commit":
                PaneNote(symbol: "clock", title: String(localized: "No commit chosen"), hint: String(localized: "Pick one from the commits beside this.")).fill(middle)
            case .changes, .history:
                if let review {
                    let host = ChatSurfaceHost()
                    host.show(review.page)
                    host.fill(middle)
                }
            case .files:
                if context.activeDocument != nil {
                    let part = FileBrowserController(context: context, model: model, showsTree: false) { [context] in context.activeDocument }
                    addChild(part)
                    FilesColumn(tabs: PaneTabRow(context: context, model: model), file: part.view).fill(middle)
                    middlePart = part
                } else {
                    PaneNote(symbol: "folder", title: String(localized: "No file open"), hint: String(localized: "Pick one from the files beside this.")).fill(middle)
                }
            }
        }
        if let review {
            switch section {
            case .changes: if review.shown != .worktree || changesStale { changesStale = false; review.show(.worktree) }
            case .history: if let sha = model.history?.detail?.meta.sha, review.shown != .commit(sha) { review.show(.commit(sha)) }
            case .files: break
            }
        }
    }

    private var relative: String? {
        guard let path = context.activeDocument?.record.path, let root, !root.isEmpty else { return nil }
        let prefix = root.hasSuffix("/") ? root : root + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }

    /// Commits, commits and pushes, or pushes, as the changes' own sheet does (`GitChangesSheet`).
    private func commit(_ action: GitChangesActions.Action) {
        guard let diff = model.diff, let actions = diff.actions, !actions.busy else { return }
        let history = model.history
        Task {
            // The last commit's outcome gives way to this one.
            actions.beginNextCommit()
            if !(action == .push ? actions.canPush : actions.canCommit) { await actions.load() }
            await actions.perform(action)
            diff.refresh(quietly: true)
            history?.refresh()
        }
    }

    /// A block to discard is asked about in a sheet over the view.
    private func showDiscard(_ proposal: DiscardProposal?) {
        guard let actions = model.diff?.actions else { sheet.show(nil, over: view) { nil }; return }
        sheet.show(proposal?.id, over: view) { proposal.map { DiscardChangeController(model: actions, proposal: $0) } }
    }

    isolated deinit { observing.forEach { $0.end() }; following?.end() }

    static let panelHiddenKey = "codePanelHidden"
    /// Where the button that hides the panel stands at the top of what is shown, which leaves it the room (`FilesColumn`, and the
    /// changes' own bar, `review/mod.rs` `local_toolbar`).
    static let toggleRoom: CGFloat = 36

    /// The panel keeps its width, 260 points, and gives it up only where the middle would have less than it: nothing is ever
    /// drawn over anything else.
    private final class Root: PaintedView {
        var hid: () -> Void = {}
        var unhid: () -> Void = {}
        /// The panel was shown or hidden with the button.
        var toggled: (Bool) -> Void = { _ in }
        private let middle: NSView, panel: NSView
        private lazy var toggle = PanelToggle { [weak self] in self?.flip() }
        private var panelShown = !UserDefaults.standard.bool(forKey: CodeController.panelHiddenKey)
        /// The panel is sliding in or out: the frames are the animation's until it ends.
        private var sliding = false
        init(middle: NSView, panel: NSView) {
            self.middle = middle; self.panel = panel
            super.init(.windowBackgroundColor)
            clipsToBounds = true
            [middle, panel, toggle].forEach(addSubview)
            toggle.on = panelShown
        }
        /// The panel slides in from the leading edge or out past it, and what is shown slides beside it, at the wider of its two widths
        /// while it moves: it is laid out again once, not at every step (the narrower width is taken before it slides in, the
        /// wider after it slides out, so nothing is left bare while it moves).
        private func flip() {
            guard !sliding else { return }
            panelShown.toggle()
            if !panelShown { panel.letGoOfKeyboard() }
            toggle.on = panelShown
            toggled(panelShown)
            guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { needsLayout = true; return }
            let width = panelWidth, height = bounds.height
            sliding = true
            panel.isHidden = false
            panel.frame = NSRect(x: panelShown ? -width : 0, y: 0, width: width, height: height)
            // Hiding, what is shown takes the whole width now, its end past the edge; showing, it keeps it until the panel is in.
            middle.frame = NSRect(x: panelShown ? 0 : width, y: 0, width: bounds.width, height: height)
            middle.layoutSubtreeIfNeeded()
            let lead = panelShown ? width : 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.25
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                context.allowsImplicitAnimation = true
                panel.animator().setFrameOrigin(NSPoint(x: panelShown ? 0 : -width, y: 0))
                middle.animator().setFrameOrigin(NSPoint(x: lead, y: 0))
                toggle.animator().setFrameOrigin(NSPoint(x: lead + 8, y: toggle.frame.minY))
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.sliding = false
                    self.needsLayout = true
                }
            }
        }
        /// Shows the panel, if the button hid it.
        func reveal() { if !panelShown { flip() } }
        private var panelWidth: CGFloat { min(260, max(0, (bounds.width / 2).rounded())) }
        override var isFlipped: Bool { true }
        override func viewDidHide() { super.viewDidHide(); hid() }
        override func viewDidUnhide() { super.viewDidUnhide(); unhid() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); if window == nil { hid() } else if !isHiddenOrHasHiddenAncestor { unhid() } }
        override func layout() {
            super.layout()
            guard !sliding else { return }
            let width = panelShown ? panelWidth : 0
            panel.isHidden = !panelShown
            panel.frame = NSRect(x: 0, y: 0, width: width, height: bounds.height)
            middle.frame = NSRect(x: width, y: 0, width: bounds.width - width, height: bounds.height)
            let side = PanelToggle.side
            toggle.frame = NSRect(x: width + 8, y: ((TabRow.height - side) / 2).rounded(), width: side, height: side)
        }
    }
}

/// The open files' tabs, ending in Save, over the file shown: one row, as a page's tabs are.
@MainActor private final class FilesColumn: NSView {
    private let tabs: NSView, file: NSView
    private let rule = PaintedView(Theme.palette.border.nsColor)
    init(tabs: NSView, file: NSView) {
        self.tabs = tabs; self.file = file
        super.init(frame: .zero)
        [tabs, rule, file].forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        let room = CodeController.toggleRoom
        tabs.frame = NSRect(x: room, y: 0, width: max(0, bounds.width - room), height: TabRow.height)
        rule.frame = NSRect(x: 0, y: tabs.frame.maxY, width: bounds.width, height: Theme.Size.hairline)
        file.frame = NSRect(x: 0, y: rule.frame.maxY, width: bounds.width, height: max(0, bounds.height - rule.frame.maxY))
    }
}

/// The panel on Code's trailing side: the switch, what it lists, and under the changes the commit box.
@MainActor final class CodePanel: NSView {
    let sections = PillBar(label: String(localized: "Code"), identifier: "code-section")
    var commit: (GitChangesActions.Action) -> Void = { _ in }
    private let rule = PaintedView(Theme.palette.border.nsColor)
    /// Each section's list, kept while another is up, so going back finds it where it was scrolled to; made again only for
    /// another model.
    private var lists: [CodeSection: (key: String, view: NSView)] = [:]
    private let box = CommitBox()

    init() {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("code-panel")
        sections.fills = true
        [rule, sections, box].forEach(addSubview)
        box.commit = { [weak self] in self?.commit($0) }
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func show(_ section: CodeSection, review: CodeReviewModel?, history: GitHistoryViewModel?, files: WorktreeFilesSource?, actions: GitChangesActions?,
              ahead: Int?) {
        let key: String
        switch section {
        case .changes: key = review.map { "changes-\(ObjectIdentifier($0).hashValue)" } ?? "changes"
        case .history: key = history.map { "history-\(ObjectIdentifier($0).hashValue)" } ?? "history"
        case .files: key = files == nil ? "files" : "files-tree"
        }
        if lists[section]?.key != key {
            lists[section]?.view.removeFromSuperview()
            let made: NSView? = switch section {
            case .changes: review.map { FileTreePanel(ReviewFilesSource($0)) }
            case .history: history.map { CommitList(history: $0) }
            case .files: files.map { FileTreePanel($0) }
            }
            lists[section] = made.map { (key, $0) }
            if let made { addSubview(made) }
        }
        for (shown, list) in lists where shown != section { list.view.letGoOfKeyboard() }
        if section != .changes || actions == nil { box.letGoOfKeyboard() }
        for (shown, list) in lists { list.view.isHidden = shown != section }
        box.isHidden = section != .changes || actions == nil
        box.show(actions, count: review?.files.count ?? 0, ahead: ahead)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // Level with the files' tabs beside it (`FilesColumn`), so going from section to section moves nothing.
        let side: CGFloat = 8, tall = Theme.Size.toolbarControl, top = ((TabRow.height - tall) / 2).rounded()
        rule.frame = NSRect(x: bounds.width - Theme.Size.hairline, y: 0, width: Theme.Size.hairline, height: bounds.height)
        sections.frame = NSRect(x: side, y: top, width: max(0, bounds.width - 2 * side), height: tall)
        let boxHeight: CGFloat = box.isHidden ? 0 : box.height
        box.frame = NSRect(x: 0, y: bounds.height - boxHeight, width: bounds.width, height: boxHeight)
        let listTop = sections.frame.maxY + 8
        for list in lists.values { list.view.frame = NSRect(x: 0, y: listTop, width: bounds.width, height: max(0, bounds.height - listTop - boxHeight)) }
    }
}

/// A message, how many files go, and Commit, with Commit and Push and Push in the menu beside it: the working changes are
/// committed as they are, untracked files included.
@MainActor final class CommitBox: NSView, NSTextViewDelegate {
    var commit: (GitChangesActions.Action) -> Void = { _ in }
    let height: CGFloat = 116
    private let rule = PaintedView(Theme.palette.border.nsColor)
    private let scroll = NSScrollView()
    private let well = PaintedView(.textBackgroundColor)
    private let text = MessageView()
    private let placeholder = NSTextField.line(String(localized: "Message (⌘↩ to commit)"), font: .systemFont(ofSize: 12), color: Theme.palette.textTertiary.nsColor)
    private let count = NSTextField.line("", font: .systemFont(ofSize: 12), color: Theme.palette.textSecondary.nsColor)
    private let outcome = NSTextField.line("", font: .systemFont(ofSize: 11), color: Theme.palette.textSecondary.nsColor)
    private let spinner = NSProgressIndicator.small()
    private lazy var button = PressButton(String(localized: "Commit")) { [weak self] in self?.commit(.commit) }
    private let more = NSPopUpButton(frame: .zero, pullsDown: true)
    private lazy var commitAndPush = NSMenuItem(title: String(localized: "Commit and Push"), action: #selector(chose(_:)), keyEquivalent: "")
    private lazy var push = NSMenuItem(title: String(localized: "Push"), action: #selector(chose(_:)), keyEquivalent: "")
    private weak var actions: GitChangesActions?
    /// The message as last given to the model or taken from it: one that differs came from elsewhere (a commit clears it).
    private var synced = ""

    init() {
        super.init(frame: .zero)
        text.isRichText = false
        text.font = .systemFont(ofSize: 12)
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.drawsBackground = false
        text.delegate = self
        text.isVerticallyResizable = true
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.commit = { [weak self] in self?.commit(.commit) }
        text.setAccessibilityLabel(String(localized: "Commit message"))
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        well.radius = 6
        well.border = Theme.palette.border.nsColor
        button.bezelStyle = .push
        button.bezelColor = Theme.palette.success.nsColor
        button.setAccessibilityIdentifier("code-commit")
        outcome.lineBreakMode = .byTruncatingTail
        more.bezelStyle = .push
        more.autoenablesItems = false
        more.setAccessibilityLabel(String(localized: "More commit actions"))
        more.setAccessibilityIdentifier("code-commit-more")
        let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        title.image = NSImage(systemSymbolName: "ellipsis", accessibilityDescription: String(localized: "More commit actions"))
        for item in [commitAndPush, push] { item.target = self }
        more.menu?.items = [title, commitAndPush, push]
        [rule, well, scroll, placeholder, count, outcome, spinner, more, button].forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    /// `ahead` is the working changes' own count, read as they are: the actions' is read only when they act.
    func show(_ actions: GitChangesActions?, count files: Int, ahead: Int?) {
        self.actions = actions
        // What is typed is the model's as it is typed; a message changed by the model, as a commit clears it, is shown even
        // while the box has the keyboard.
        if let actions, actions.message != synced || (text.string != actions.message && window?.firstResponder !== text) {
            text.string = actions.message
            synced = actions.message
        }
        placeholder.isHidden = !text.string.isEmpty
        count.stringValue = files == 1 ? String(localized: "1 file") : String(localized: "\(files) files")
        button.isEnabled = actions?.busy != true && files > 0
        more.isEnabled = actions != nil && actions?.busy != true
        commitAndPush.isEnabled = files > 0
        // The ahead count is known once the changes were read: nothing ahead, nothing to push.
        push.isEnabled = (ahead ?? actions?.snapshot?.ahead).map { $0 > 0 } ?? true
        spinner.turn(actions?.busy == true)
        outcome.stringValue = actions?.error ?? actions?.status ?? ""
        outcome.textColor = actions?.error == nil ? Theme.palette.textSecondary.nsColor : .systemRed
        needsLayout = true
    }
    @objc private func chose(_ item: NSMenuItem) { commit(item === push ? .push : .commitAndPush) }
    func textDidChange(_ notification: Notification) {
        synced = text.string
        actions?.message = text.string
        placeholder.isHidden = !text.string.isEmpty
    }

    override func layout() {
        super.layout()
        let side: CGFloat = 8
        rule.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Theme.Size.hairline)
        well.frame = NSRect(x: side, y: 10, width: bounds.width - 2 * side, height: 56)
        scroll.frame = well.frame.insetBy(dx: 1, dy: 1)
        text.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        text.frame.size.width = scroll.contentSize.width
        placeholder.frame = NSRect(x: side + 9, y: 16, width: bounds.width - 2 * side - 18, height: placeholder.fittingSize.height)
        let size = button.fittingSize
        button.frame = NSRect(x: bounds.width - side - size.width, y: scroll.frame.maxY + 8, width: size.width, height: size.height)
        more.frame = NSRect(x: button.frame.minX - 4 - 44, y: button.frame.minY, width: 44, height: size.height)
        let line = button.frame.midY
        count.frame = NSRect(x: side, y: line - count.fittingSize.height / 2, width: count.fittingSize.width, height: count.fittingSize.height)
        spinner.frame = NSRect(x: more.frame.minX - 22, y: line - 8, width: 16, height: 16)
        // A narrow panel keeps the buttons: the count goes where they need its room.
        count.isHidden = count.frame.maxX > spinner.frame.minX - 4
        outcome.frame = NSRect(x: side, y: button.frame.maxY + 2, width: bounds.width - 2 * side, height: outcome.fittingSize.height)
        outcome.toolTip = outcome.stringValue
    }

    /// ⌘↩ commits.
    private final class MessageView: NSTextView {
        var commit: () -> Void = {}
        override func keyDown(with event: NSEvent) {
            if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.keyCode == 36 { commit(); return }
            super.keyDown(with: event)
        }
    }
}

/// The history's commits, newest first: each its subject, then its short hash and date. Choosing one shows it.
@MainActor final class CommitList: NSView, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, NSMenuDelegate {
    private let history: GitHistoryViewModel
    /// Over the commits loaded, as History's page had it; Find (⌘F) puts the keyboard in it.
    private let search = SearchCapsule(String(localized: "Search loaded commits"))
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let message = NSTextField.note("", font: .systemFont(ofSize: 12), color: Theme.palette.textTertiary.nsColor)
    /// Older than what the list starts with, as the branch's own commits may be none: the list asks for more at its foot itself.
    private lazy var older = PressButton(String(localized: "Load Older Commits")) { [weak self] in self?.history.loadMore() }
    private var rows: [GitCommit] = []
    private var applying = false
    private var observing: [Observing] = []

    init(history: GitHistoryViewModel) {
        self.history = history
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Commits"))
        setAccessibilityIdentifier("code-commits")
        table.addTableColumn(NSTableColumn(identifier: .init("commit")))
        table.headerView = nil
        table.style = .sourceList
        table.rowHeight = 40
        table.backgroundColor = .clear
        table.focusRingType = .none
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        message.alignment = .center
        older.setAccessibilityIdentifier("code-older-commits")
        search.field.delegate = self
        search.setAccessibilityIdentifier("code-commit-search")
        // A commit's right-click menu copies its SHA.
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        [search, scroll, message, older].forEach(addSubview)
        var asked = history.findRequest
        observing = [
            Observing { [weak self] in self?.update() },
            Observing(reading: { history.findRequest }) { [weak self] request in
                guard request != asked else { return }
                asked = request
                // On the next turn: a hidden panel is shown for it first (`Root.reveal`), and a hidden field takes no keyboard.
                DispatchQueue.main.async { self.map { _ = $0.window?.makeFirstResponder($0.search.field) } }
            },
        ]
    }
    func controlTextDidChange(_ notification: Notification) { history.search = search.field.stringValue }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard rows.indices.contains(table.clickedRow) else { return }
        let item = NSMenuItem(title: String(localized: "Copy Commit SHA"), action: #selector(copySHA(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = rows[table.clickedRow].sha
        menu.addItem(item)
    }
    @objc private func copySHA(_ item: NSMenuItem) { history.copySHA(item.representedObject as? String) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    private func update() {
        let next = history.rows
        if next != rows { rows = next; table.reloadData() }
        applying = true
        if let sha = history.selectedSHA, let row = rows.firstIndex(where: { $0.sha == sha }) {
            if table.selectedRow != row { table.selectRowIndexes([row], byExtendingSelection: false); table.scrollRowToVisible(row) }
        } else { table.deselectAll(nil) }
        applying = false
        search.show(history.search, busy: history.loading && !rows.isEmpty)
        message.stringValue = history.error ?? (history.loading && rows.isEmpty ? String(localized: "Loading…") : rows.isEmpty ? history.emptyLabel : "")
        message.isHidden = message.stringValue.isEmpty
        older.isHidden = !(rows.isEmpty && history.hasMore && history.error == nil && !history.loading)
        needsLayout = true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: Cell.id, owner: nil) as? Cell) ?? Cell()
        cell.show(rows[row])
        if row == rows.count - 1, history.hasMore { DispatchQueue.main.async { [history] in history.loadMore() } }
        return cell
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying, rows.indices.contains(table.selectedRow) else { return }
        history.select(rows[table.selectedRow].sha)
    }

    override func layout() {
        super.layout()
        search.frame = NSRect(x: 8, y: 0, width: max(0, bounds.width - 16), height: BarButton.side)
        let top = search.frame.maxY + 6
        scroll.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        let size = message.sizeThatFits(NSSize(width: bounds.width - 24, height: .greatestFiniteMagnitude))
        message.frame = NSRect(x: 12, y: top + 16, width: bounds.width - 24, height: size.height)
        let button = older.fittingSize
        older.frame = NSRect(x: ((bounds.width - button.width) / 2).rounded(), y: message.frame.maxY + 10, width: button.width, height: button.height)
    }

    isolated deinit { observing.forEach { $0.end() } }

    private final class Cell: NSTableCellView {
        static let id = NSUserInterfaceItemIdentifier("commit")
        private let subject = NSTextField.line("", font: .systemFont(ofSize: 12), color: .labelColor)
        private let detail = NSTextField.line("", font: .monospacedSystemFont(ofSize: 11, weight: .regular), color: Theme.palette.textSecondary.nsColor)
        init() {
            super.init(frame: .zero)
            identifier = Self.id
            subject.lineBreakMode = .byTruncatingTail
            detail.lineBreakMode = .byTruncatingTail
            [subject, detail].forEach(addSubview)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        func show(_ commit: GitCommit) {
            subject.stringValue = commit.subject
            detail.stringValue = "\(commit.short) · \(commit.dateLabel)"
            toolTip = "\(commit.subject)\n\(commit.author)"
        }
        override func layout() {
            super.layout()
            subject.frame = NSRect(x: 4, y: 3, width: bounds.width - 8, height: 17)
            detail.frame = NSRect(x: 4, y: 21, width: bounds.width - 8, height: 15)
        }
        override var isFlipped: Bool { true }
    }
}

/// Shows or hides Code's panel: a list's symbol on a grey plate while the panel is shown, as the Pull Requests page's files button.
@MainActor private final class PanelToggle: NSView {
    static let side: CGFloat = 28
    var on = true { didSet { plate.isHidden = !on; button.describe(on ? String(localized: "Hide Panel") : String(localized: "Show Panel"), identifier: "code-panel-toggle"); button.toolTip = on ? String(localized: "Hide Panel") : String(localized: "Show Panel") } }
    private let plate = PaintedView(Theme.palette.surfaceHover.nsColor)
    private let button: GlyphButton

    init(press: @escaping () -> Void) {
        button = GlyphButton("list.bullet", size: 13, weight: .regular, side: Self.side, label: String(localized: "Hide Panel"),
                             identifier: "code-panel-toggle", press: press)
        super.init(frame: .zero)
        plate.radius = 6
        button.contentTintColor = Theme.palette.textSecondary.nsColor
        [plate, button].forEach(addSubview)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() {
        super.layout()
        plate.frame = bounds
        button.frame = bounds
    }
}

private extension NSView {
    /// Gives up the keyboard if what has it is in here: a view kept but hidden would go on taking what is typed.
    func letGoOfKeyboard() {
        guard let window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: self) else { return }
        window.makeFirstResponder(nil)
    }
}
