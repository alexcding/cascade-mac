import Foundation
import Observation
import WebKit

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

/// The working-changes diff, or one commit's patch, in a page built beside the chat's
/// (`Resources/ChatPage/DiffPage.*`, from `macos/web/chat/src/diff`), drawn as Synara draws its diffs.
/// The page is push-only: this model loads the snapshot through `APIClient` and hands it to
/// `window.nativeDiff.render`; the page has no network access and reports back `ready`,
/// `files`, `open` and `discard` through a single message handler.
@MainActor @Observable final class DiffViewModel: NSObject, WKNavigationDelegate {
    nonisolated static let pageURL = URL(string: "\(ChatPageAssets.scheme)://page/DiffPage.html")!
    enum Action { case showActions, openFile(DocumentLocation), hide }
    let coordinator: DiffCoordinator
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    /// Whether the changed files are shown beside the diff (`FileTreeToggle`).
    var filesShown = true
    var presentation = DocumentPresentation() {
        didSet {
            guard oldValue != presentation else { return }
            if oldValue.appearance != presentation.appearance { setAppearance(presentation.appearance) }
            if oldValue.font != presentation.font { setFont(presentation.font) }
            if oldValue.active != presentation.active {
                if presentation.active { show(appearance: presentation.appearance) } else { hide() }
            }
        }
    }
    let worktree: String
    private(set) var snapshot: DiffSnapshot?
    private(set) var loading = false
    private var loadError: String?
    private var documentError: String?
    var error: String? { documentError ?? loadError ?? actions?.error }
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
    /// True once the page's module has posted `ready`; rendering before that is dropped.
    var isPageReady: Bool { loaded }
    private(set) var actions: GitChangesActions?
    private(set) var webView: WKWebView?
    /// Every file in the changes for the list beside the diff, as the page reported its last render:
    /// the diff's files, then the untracked ones. Taken whole from the page, so the list is always
    /// what the page shows and a row always scrolls to its own file.
    private(set) var changedFiles: [ChangedFile] = []
    @ObservationIgnored private var service: (any DiffService)?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var documentScript: String?
    @ObservationIgnored private var loaded = false
    /// The page's content process ended while it was hidden: `show` loads it again.
    @ObservationIgnored private var contentProcessEnded = false
    @ObservationIgnored private var active = false
    @ObservationIgnored private var appearance = AppAppearance.system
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
        super.init()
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
        if active { refresh() }
    }
    func show(appearance: AppAppearance) {
        active = true; self.appearance = appearance
        if webView == nil {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            config.setURLSchemeHandler(DevicePageAssets(), forURLScheme: ChatPageAssets.scheme)
            config.userContentController.add(DiffMessageReceiver(owner: self), name: "diff")
            // Not WebKit's notice that a size it watches changed while it was telling of one: nothing
            // went wrong, and the chat page leaves it out too (bridge.ts).
            config.userContentController.addUserScript(WKUserScript(source: #"window.addEventListener('error', e => { if (!e.error && /^ResizeObserver loop/.test(e.message)) return; window.webkit.messageHandlers.diff.postMessage({type:'error', message:e.message || ''}); }, true);"#,
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
            let view = WKWebView(frame: .zero, configuration: config)
            view.navigationDelegate = self
            // The pane under the page draws its ground, so no white flash before it loads either.
            view.setValue(false, forKey: "drawsBackground")
            view.setAccessibilityIdentifier("working-diff-webview")
            webView = view
            view.load(URLRequest(url: Self.pageURL))
        } else if contentProcessEnded || documentError != nil {
            // macOS reclaimed the page while it was hidden, or it broke: showing it again starts it
            // afresh, as it did when every show built a new page.
            contentProcessEnded = false
            reload(); startWatching(); return
        }
        startWatching()
        refresh()
    }
    private func startWatching() {
        guard watcher == nil, let watch else { return }
        watcher = watch { [weak self] in self?.filesChanged() }
    }
    private func filesChanged() {
        guard active else { return }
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
                    if refreshAgain, active { refreshAgain = false; refresh(quietly: true) }
                }
            }
            do {
                var value = try await service.load(worktree: worktree)
                value.labels = Self.localizedLabels
                value.language = Bundle.main.preferredLocalizations.first ?? "en"
                try Task.checkCancellation()
                // A large patch is encoded once on a worker, never per frame or on
                // appearance changes. The page draws only the rows on screen.
                let script = try await Task.detached(priority: .userInitiated) { [value] in
                    guard value.diff.utf8.count <= 8 * 1024 * 1024, value.untracked.count <= 100_000 else {
                        throw BackendError.operation(String(localized: "Diff too large to display."))
                    }
                    let data = try JSONEncoder().encode(value)
                    guard data.count <= 16 * 1024 * 1024 else { throw BackendError.operation(String(localized: "Diff too large to display.")) }
                    return "window.nativeDiff.render(\(String(decoding: data, as: UTF8.self)))"
                }.value
                try Task.checkCancellation()
                guard self.generation == generation else { return }
                if snapshot != value { snapshot = value; documentScript = script; render() }
            } catch {
                if !Task.isCancelled, self.generation == generation, !(quietly && snapshot != nil) { self.loadError = error.localizedDescription }
            }
        }
    }
    private static var localizedLabels: [String: String] {
        [
            "openFile": String(localized: "Open File"),
            "open": String(localized: "Open"),
            "binary": String(localized: "Binary file"),
            "large": String(localized: "Diff too large to display."),
            "discard": String(localized: "Discard"),
            "discardHelp": String(localized: "Discard this change block"),
            "untracked": String(localized: "Untracked files"),
            "moreUntracked": String(localized: "More untracked files"),
            "empty": String(localized: "No uncommitted changes"),
            "emptyCommit": String(localized: "No changes (empty or merge commit)."),
            "moreFiles": String(localized: "More files (diff truncated)"),
        ]
    }
    func waitForRefresh() async { await task?.value }
    func setAppearance(_ value: AppAppearance) {
        appearance = value
        if loaded { webView?.evaluateJavaScript("window.nativeDiff.setTheme('\(value == .system ? "system" : value.rawValue)')", completionHandler: nil) }
    }
    func setFont(_ value: CodeFont) {
        font = value
        if loaded { webView?.evaluateJavaScript("window.nativeDiff.setFont(\(value.json))", completionHandler: nil) }
    }
    /// The page starts again, so its file list does too until it reports its next render.
    func reload() { documentError = nil; loadError = nil; loaded = false; changedFiles = []; webView?.reload(); refresh() }
    /// A file asked for before the page listed it (`reveal(path:)`): revealed when it does.
    @ObservationIgnored private(set) var pendingReveal: String?
    /// Scrolls the diff to the file at `path`, relative to the worktree or absolute inside it: now
    /// if the page lists it, else when its next list does (a diff just opened has drawn nothing).
    func reveal(path: String) {
        let prefix = worktree.hasSuffix("/") ? worktree : worktree + "/"
        let relative = path.hasPrefix("/") ? (path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil) : path
        guard let relative, !relative.isEmpty else { return }
        if active, loaded, let file = changedFiles.first(where: { $0.path == relative }) {
            pendingReveal = nil
            reveal(file)
        } else {
            pendingReveal = relative
        }
    }
    /// Scrolls the diff to a file of `changedFiles`.
    func reveal(_ file: ChangedFile) {
        guard active, loaded else { return }
        webView?.evaluateJavaScript("window.nativeDiff.reveal('\(file.status == .untracked ? "untracked" : "file")', \(file.index))", completionHandler: nil)
    }
    private func render() {
        guard loaded, let documentScript else { return }
        let generation = generation
        webView?.evaluateJavaScript(documentScript) { [weak self] _, error in
            guard let self, self.generation == generation, let error else { return }
            let details = (error as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? error.localizedDescription
            self.documentError = String(localized: "Could not render changes: \(details)")
        }
    }
    /// Off screen: stop asking for changes, but keep the page and its last render, so showing it
    /// again — this pane or its session — is immediate. `show` then looks for newer changes.
    func hide() {
        active = false; onAction(.hide); actions?.cancelDiscard(); task?.cancel(); task = nil
        generation = UUID(); loading = false; refreshAgain = false
        watcher?.stop(); watcher = nil
    }
    /// The model is going away, and its page and content process with it.
    func disconnect() {
        presentation.active = false; reviewing = false; hide(); service = nil; showsActions = false
        webView?.stopLoading(); webView?.navigationDelegate = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "diff")
        webView?.removeFromSuperview(); webView = nil
        loaded = false; contentProcessEnded = false; pendingReveal = nil
        snapshot = nil; changedFiles = []; documentScript = nil; documentError = nil; loadError = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.targetFrame?.isMainFrame == true && action.request.url == Self.pageURL ? .allow : .cancel)
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { failed(error) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        loaded = false; changedFiles = []
        // A hidden page is loaded again when it comes back; only one on screen has to say so.
        if active { documentError = String(localized: "The changes view stopped. Reload to restore it.") } else { contentProcessEnded = true }
    }
    private func failed(_ error: Error) {
        if (error as NSError).code != NSURLErrorCancelled { documentError = error.localizedDescription }
    }
    // A finished navigation is not readiness: the module posts `ready` once its imports
    // and event wiring are done, and only then is the snapshot rendered.
    fileprivate func receive(_ message: WKScriptMessage) {
        guard message.webView === webView, message.frameInfo.isMainFrame, message.frameInfo.request.url == Self.pageURL,
              let body = message.body as? [String: Any], body.count <= 3 else { return }
        if body["type"] as? String == "ready" {
            loaded = true; documentError = nil; setAppearance(appearance); setFont(font); render()
        } else if body["type"] as? String == "files" {
            // A list that cannot be read is no list, rather than the last render's beside this one.
            changedFiles = ChangedFile.decode(files: body["files"], untracked: body["untracked"]) ?? []
            if let pending = pendingReveal, let file = changedFiles.first(where: { $0.path == pending }) {
                pendingReveal = nil
                reveal(file)
            }
        } else if body["type"] as? String == "error", let text = body["message"] as? String, text.utf8.count <= 4096 {
            documentError = text.isEmpty ? String(localized: "Could not load changes.") : String(localized: "Could not load changes: \(text)")
        } else if let request = DiscardSelectionMessage.decode(body, revision: snapshot?.revision), active, loaded, !loading, let actions {
            let generation = generation
            Task {
                guard self.generation == generation, active else { return }
                await actions.prepareDiscard(revision: request.revision, selection: request.selection)
            }
        } else if body["type"] as? String == "open", let path = body["path"] as? String,
                  let line = body["line"] as? Int, active, loaded, allowsFileOpening {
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

@MainActor private final class DiffMessageReceiver: NSObject, WKScriptMessageHandler {
    weak var owner: DiffViewModel?
    init(owner: DiffViewModel) { self.owner = owner }
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        owner?.receive(message)
    }
}
