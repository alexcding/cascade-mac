import Foundation
import Observation

struct DiffSnapshot: Codable, Equatable, Sendable {
    let diff: String
    let untracked: [String]
    let branch: String?
    var fileLinks = true
    var revision: String? = nil
    var ahead: Int? = nil
    var behind: Int? = nil
    var labels: [String: String]? = nil
    var language: String? = nil
}

protocol DiffService: Sendable { func load(worktree: String) async throws -> DiffSnapshot }

struct APIDiffService: DiffService {
    let api: APIClient
    func load(worktree: String) async throws -> DiffSnapshot {
        struct Response: Decodable, Sendable {
            let diff: String?, untracked: [String]?, branch: String?, revision: String?
            let ahead: Int?, behind: Int?, error: String?
        }
        let result: Response = try await api.get(APIClient.query(Routes.DIFF, ["path": worktree]), timeout: 30)
        if let error = result.error { throw BackendError.operation(error) }
        guard let diff = result.diff else { throw BackendError.operation(String(localized: "The backend returned no diff.")) }
        return .init(diff: diff, untracked: result.untracked ?? [], branch: result.branch,
                     revision: result.revision, ahead: result.ahead, behind: result.behind)
    }
}

/// The working-changes diff, or one commit's patch, drawn by the shared view (`DiffPage`), with no web page behind it.
/// This model loads the snapshot through `APIClient`, reads it on a worker and gives it to the page, which draws what it is
/// given and tells what it shows (`files`) and what the reader asked for (`open`, `discard`).
@MainActor @Observable final class DiffViewModel {
    enum Action { case showActions, openFile(DocumentLocation), hide }
    let coordinator: DiffCoordinator
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    /// Whether the changed files are shown beside the diff (`FileTreeToggle`).
    var filesShown = true
    let tree = ChangedFilesTree()
    var presentation = DocumentPresentation() {
        didSet {
            guard oldValue != presentation else { return }
            if oldValue.font != presentation.font { setFont(presentation.font) }
            if oldValue.active != presentation.active {
                if presentation.active { show() } else { hide() }
            }
        }
    }
    let worktree: String
    private(set) var snapshot: DiffSnapshot?
    /// Read, and there is nothing in it. A commit's patch is never this: it says so itself.
    var hasNoChanges: Bool { error == nil && snapshot.map { $0.revision != nil && $0.diff.isEmpty && $0.untracked.isEmpty } == true }
    /// Read, and there is something in it.
    var hasChanges: Bool { error == nil && snapshot.map { !$0.diff.isEmpty || !$0.untracked.isEmpty } == true }
    /// Something else on screen tells of these changes (the chat's quick menu): the worktree is watched and read while the
    /// diff itself is hidden too, and only then. A look, as everything that reads is.
    @ObservationIgnored var peeking = false {
        didSet {
            guard peeking != oldValue, !active else { return }
            if peeking { startWatching(); refresh(quietly: true) } else { watcher?.stop(); watcher = nil }
        }
    }
    private(set) var loading = false
    private var loadError: String?
    var error: String? { loadError ?? actions?.error }
    /// A first load or a git action in progress. A refresh of a diff already shown is quiet: the diff
    /// refreshes itself as the worktree changes.
    var showsProgress: Bool { (loading && snapshot == nil) || actions?.busy == true }
    var showsActions: Bool { get { coordinator.showsActions } set { newValue ? requestActions() : coordinator.dismissActions() } }
    var isActive: Bool { active }
    /// The review's bar is on screen, over Changes or over History. Commit lives in that bar and
    /// commits the working changes either way, so it may open its popover while History hides the
    /// diff itself. The bar leaving takes the popover with it, as hiding the diff does over Changes.
    @ObservationIgnored var reviewing = false {
        didSet { if oldValue, !reviewing, !active { onAction(.hide) } }
    }
    var canCommit: Bool { (active || reviewing) && actions != nil }
    private(set) var actions: GitChangesActions?
    /// Made when the diff is first shown and kept while it is hidden; `disconnect` lets it go.
    private(set) var page: DiffPage?
    /// Every file in the changes for the list beside the diff, as the page says it shows them:
    /// the diff's files, then the untracked ones. Taken whole from the page, so the list is always
    /// what the page shows and a row always scrolls to its own file.
    private(set) var changedFiles: [ChangedFile] = []
    @ObservationIgnored private var service: (any DiffService)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var active = false
    @ObservationIgnored private var font = CodeFont(size: 12)
    @ObservationIgnored private let allowsFileOpening: Bool
    /// The working diff watches its worktree while it is on screen and refreshes itself; a patch
    /// from history never changes, so it has no watcher.
    @ObservationIgnored private let watch: ((@escaping @MainActor () -> Void) -> (any ChangeWatching)?)?
    @ObservationIgnored private var watcher: (any ChangeWatching)?
    /// A change reported while a load was running: that load may have read the files before it, so
    /// another follows.
    @ObservationIgnored private var refreshAgain = false

    init(worktree: String, baseURL: URL, service: (any DiffService)? = nil,
         actionsService: (any GitChangesService)? = nil, allowsFileOpening: Bool = true,
         factory: any DocumentFeatureFactory = NativeDocumentFeatureFactory(),
         openFile: @escaping (DocumentLocation) -> Void = { _ in }) {
        self.allowsFileOpening = allowsFileOpening; coordinator = factory.diffCoordinator()
        self.worktree = worktree; self.service = service
        watch = actionsService == nil ? nil : { [factory] onChange in factory.watchChanges(worktree: worktree, onChange: onChange) }
        if let actionsService {
            actions = factory.changes(worktree: worktree, service: actionsService, didChange: { [weak self] in
                guard let self, active else { return }
                task?.cancel(); task = nil; generation = UUID(); refreshAgain = false; refresh()
            })
        }
        coordinator.bind(self, openFile: openFile)
    }
    func requestActions() { onAction(.showActions) }
    func connect(baseURL: URL, service: any DiffService) {
        task?.cancel(); task = nil; generation = UUID(); loading = false; refreshAgain = false; self.service = service
        if active { refresh() } else if peeking { refresh(quietly: true) }
    }
    func show() {
        active = true
        if page == nil {
            let page = DiffPage()
            page.tell = { [weak self] in self?.receive($0) }
            page.setFont(font)
            self.page = page
        }
        startWatching()
        refresh()
    }
    private func startWatching() {
        guard watcher == nil, let watch else { return }
        watcher = watch { [weak self] in self?.filesChanged() }
    }
    private func filesChanged() {
        guard active || peeking else { return }
        if task == nil { refresh(quietly: true) } else { refreshAgain = true }
    }
    /// `quietly`: a refresh the worktree asked for, not the user. One that fails — git mid-checkout or
    /// mid-rebase — keeps the last diff without a banner; the next change looks again.
    func refresh(quietly: Bool = false) {
        guard task == nil else { return }
        guard let service else { loadError = String(localized: "Connect to the backend to load changes."); return }
        loading = true; loadError = nil
        let generation = generation
        task = Task {
            defer {
                if self.generation == generation {
                    loading = false; task = nil
                    if refreshAgain, active || peeking { refreshAgain = false; refresh(quietly: true) }
                }
            }
            do {
                var value = try await service.load(worktree: worktree)
                value.labels = Self.localizedLabels
                value.language = Bundle.main.preferredLocalizations.first ?? "en"
                try Task.checkCancellation()
                // A large patch is read once on a worker. The page draws only the rows on screen.
                let reading = try await Task.detached(priority: .userInitiated) { [value] in
                    guard value.diff.utf8.count <= 8 * 1024 * 1024, value.untracked.count <= 100_000 else {
                        throw BackendError.operation(String(localized: "Diff too large to display."))
                    }
                    return DiffReading(try JSONEncoder().encode(value))
                }.value
                try Task.checkCancellation()
                guard self.generation == generation else { return }
                guard snapshot != value || page?.ready == false else { return }
                snapshot = value
                if let reading { page?.show(reading) }
            } catch {
                if !Task.isCancelled, self.generation == generation, !(quietly && snapshot != nil) { self.loadError = error.localizedDescription }
            }
        }
    }
    private static var localizedLabels: [String: String] {
        [
            "openFile": String(localized: "Open File"),
            "binary": String(localized: "Binary file"),
            "large": String(localized: "Diff too large to display."),
            "discard": String(localized: "Discard"),
            "untracked": String(localized: "Untracked files"),
            "moreUntracked": String(localized: "More untracked files"),
            "empty": String(localized: "No uncommitted changes"),
            "emptyCommit": String(localized: "No changes (empty or merge commit)."),
            "moreFiles": String(localized: "More files (diff truncated)"),
        ]
    }
    func waitForRefresh() async { await task?.value }
    func setFont(_ value: CodeFont) {
        font = value
        page?.setFont(value)
    }
    func reload() { loadError = nil; refresh() }
    /// A file asked for before the page listed it (`reveal(path:)`): revealed when it does.
    @ObservationIgnored private(set) var pendingReveal: String?
    /// Scrolls the diff to the file at `path`, relative to the worktree or absolute inside it: now
    /// if the page lists it, else when its next list does (a diff just opened has drawn nothing).
    func reveal(path: String) {
        let prefix = worktree.hasSuffix("/") ? worktree : worktree + "/"
        let relative = path.hasPrefix("/") ? (path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil) : path
        guard let relative, !relative.isEmpty else { return }
        if active, let file = changedFiles.first(where: { $0.path == relative }) {
            pendingReveal = nil
            reveal(file)
        } else {
            pendingReveal = relative
        }
    }
    /// Scrolls the diff to a file of `changedFiles`.
    func reveal(_ file: ChangedFile) {
        guard active else { return }
        page?.reveal(untracked: file.status == .untracked, index: file.index)
    }
    /// Off screen: stop asking for changes, but keep the page and its last render, so showing it
    /// again — this pane or its session — is immediate. `show` then looks for newer changes.
    func hide() {
        let reading = task != nil
        active = false; onAction(.hide); actions?.cancelDiscard(); task?.cancel(); task = nil
        generation = UUID(); loading = false; refreshAgain = false
        // Still told of elsewhere: watched on, and a read this cut short is made again.
        if peeking { if reading { refresh(quietly: true) } } else { watcher?.stop(); watcher = nil }
    }
    /// The model is going away, and its page with it.
    func disconnect() {
        peeking = false
        presentation.active = false; reviewing = false; hide(); service = nil; showsActions = false
        page?.close(); page = nil; pendingReveal = nil
        snapshot = nil; changedFiles = []; loadError = nil
    }

    private func receive(_ body: [String: Any]) {
        if body["type"] as? String == "files" {
            // A list that cannot be read is no list, rather than the last render's beside this one.
            changedFiles = ChangedFile.decode(files: body["files"], untracked: body["untracked"]) ?? []
            if let pending = pendingReveal, let file = changedFiles.first(where: { $0.path == pending }) {
                pendingReveal = nil
                reveal(file)
            }
        } else if let request = DiscardSelectionMessage.decode(body, revision: snapshot?.revision), active, !loading, let actions {
            let generation = generation
            Task {
                guard self.generation == generation, active else { return }
                await actions.prepareDiscard(revision: request.revision, selection: request.selection)
            }
        } else if body["type"] as? String == "open", let path = body["path"] as? String,
                  let line = body["line"] as? Int, active, allowsFileOpening {
            let generation = generation, root = worktree
            Task {
                do {
                    let location = try await Task.detached(priority: .userInitiated) {
                        try WorkingFileLocation.resolve(path, line: line, root: root)
                    }.value
                    guard self.generation == generation, active else { return }
                    onAction(.openFile(location))
                } catch { if self.generation == generation { loadError = error.localizedDescription } }
            }
        }
    }
}
