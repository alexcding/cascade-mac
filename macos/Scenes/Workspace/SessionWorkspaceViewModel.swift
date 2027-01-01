import Foundation
import Observation

@MainActor struct SessionWorkspaceState {
    var session: WorkspaceSession?
    var project: Project?
    var terminal: TerminalSession?
    var buildTerminal: TerminalSession?
    var build: BuildWorkspaceViewModel?
    /// The session's Simulator tab (Synara's device panel), which streams the simulator its
    /// worktree's agents and Runs use.
    var simulator: DevicePageModel?
    var history: GitHistoryViewModel?
    var diff: DiffViewModel?
    var appearance: AppAppearance = .system
    var documentFont = CodeFont(size: 12)
    var editorStyle = EditorStyle()
    var terminalStyle = TerminalStyle()
    var connected = false
    var changingSession = false
    /// A removal in flight for this session. Distinct from `changingSession`: removal tears the
    /// terminal down and never brings one back, so the pane must not claim one is opening.
    var removingSession = false
    var openingExternal = false
    var canPresent = false
    /// What the toolbar calls this workspace: the session's label, or "Terminal".
    var title = ""
    /// The session's own row is in the sidebar's Pinned section.
    var pinned = false
    var editorID: String?
    var editorLabel: String?
    var launchError: String?
    var reviewBase: String?
    /// What this session's IDE is still preparing in its worktree — a package resolve a build
    /// would otherwise wait on silently.
    var warmup = IDEWarmupState()
}

enum WorkspaceOperation: Equatable {
    case openEditor, openFile
    case changes, openTerminal, prepareChanges
}

/// Where a terminal's prompts go while something shows them: the chat over it.
struct PermissionWatcher {
    /// Which watcher this is, so one that has been replaced cannot take the prompts back.
    var id = UUID()
    /// The request to show, the oldest still waiting, or nil for none.
    let show: (AgentPermissionPrompt?) -> Void
    /// A request the chat held fell back to the terminal's own prompt, which the chat covers.
    let movedToTerminal: () -> Void
}

@MainActor protocol WorkspaceServing: AnyObject {
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState
    func agentCatalog(cli: String) async -> AgentCatalog?
    func agentStatus(cli: String, worktree: String, task: String) async -> AgentStatus?
    /// `conversation` is the one the agent is in, when known: its transcript alone is read.
    func agentTranscript(cli: String, worktree: String, since: String?, conversation: String?) async throws -> AgentTranscript
    /// The conversation of a session as this Mac's screen has it (`GET /api/session-chat`), `{revision, snapshot, from, earlier}`:
    /// synced with the backend as an iPhone's is. `older`: with what is before the first message there.
    func sessionChat(_ session: String, since: String?, older: Bool) async throws -> JSONValue
    /// What is in one of its steps, `{status, data}`: the thread has a short row for each.
    func sessionStep(_ session: String, step: String) async throws -> JSONValue
    /// The CLI's slash commands in this worktree, for the chat's `/` suggestions.
    func agentCommands(cli: String, worktree: String) async -> [AgentCommand]
    func watchPermissions(runID: String, _ watcher: PermissionWatcher)
    func unwatchPermissions(runID: String, watcher: UUID)
    func answerPermission(_ id: String, decision: String) async throws
    func answerPermission(_ id: String, reply: AgentPromptReply) async throws
    /// A pane Terminal tab's shell, once it has been prepared.
    func workspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> TerminalSession?
    /// Its shell still runs from before this launch, to be attached to again.
    func shellRuns(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> Bool
    /// Starts a pane Terminal tab's shell in the session's worktree, if it has none.
    func prepareWorkspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) async

    /// One of a chat's reads of a folder (`ChatFileAccess.folderMethods`), through the chat
    /// backend, for a terminal session's read-only chat.
    func chatFolderRead(_ method: String, params: JSONValue) async throws -> JSONValue

    // A session pane's Chat tabs: chats of their own, working in the session's worktree.
    /// The chat backend is reachable, so a tab can show a chat or start one.
    var paneChatsConnected: Bool { get }
    /// The chat list has been read, so a chat it does not have is gone rather than not heard of yet.
    var paneChatsLoaded: Bool { get }
    /// A chat as the list knows it, for a tab's title and its agent's glyph.
    func paneChatShell(_ id: String) -> ChatThreadShell?
    /// The page for chat `threadID` in `context`'s pane; nil until the list has the chat.
    func makePaneChat(threadID: String, in context: WorkspaceContext) -> ChatViewModel?
    /// A new-chat form working in the session's worktree; nil without a session or a backend.
    func makePaneNewChat(in context: WorkspaceContext) -> NewChatViewModel?
    /// A chat a tab's form just started, for the list to have before the backend's word arrives.
    func paneChatStarted(_ shell: ChatThreadShell)
    /// The chats started in the panes of the session working in `worktree` (and their forks),
    /// newest first: lists leave them out, so a tab's form is where a closed one is found.
    func paneWorktreeChats(_ worktree: String) -> [ChatThreadShell]
    /// What a tab's page asks of the app beyond the pane: a link, a reveal, a turn's diff, Settings,
    /// another chat the list must read again for.
    func performPaneChatAction(_ action: ChatViewModel.Action, threadID: String, in context: WorkspaceContext)

    // The title menu's Pin, Rename and Auto Rename, by the session's id, so an answer that comes after the
    // person went to another session still names the one it was asked for.
    func toggleWorkspacePin(_ session: String)
    func renameWorkspaceSession(_ session: String, to name: String)
    /// A name for the session from what it is about now, written by its agent's CLI; not saved.
    func suggestWorkspaceName(_ session: String) async throws -> String
}
extension WorkspaceServing {
    func workspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> TerminalSession? { nil }
    func shellRuns(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> Bool { false }
    func prepareWorkspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) async {}
    func watchPermissions(runID: String, _ watcher: PermissionWatcher) {}
    func unwatchPermissions(runID: String, watcher: UUID) {}
    func answerPermission(_ id: String, decision: String) async throws {}
    func answerPermission(_ id: String, reply: AgentPromptReply) async throws {}
    func chatFolderRead(_ method: String, params: JSONValue) async throws -> JSONValue { throw TranscriptChatModel.unavailable }
    func agentCatalog(cli: String) async -> AgentCatalog? { nil }
    func agentStatus(cli: String, worktree: String, task: String) async -> AgentStatus? { nil }
    func agentTranscript(cli: String, worktree: String, since: String?, conversation: String?) async throws -> AgentTranscript {
        AgentTranscript(revision: "", turns: [], hooks: nil)
    }
    func sessionChat(_ session: String, since: String?, older: Bool) async throws -> JSONValue { ["revision": "", "snapshot": nil] }
    func sessionStep(_ session: String, step: String) async throws -> JSONValue { throw TranscriptChatModel.unavailable }
    func agentCommands(cli: String, worktree: String) async -> [AgentCommand] { [] }
    var paneChatsConnected: Bool { false }
    var paneChatsLoaded: Bool { false }
    func paneChatShell(_ id: String) -> ChatThreadShell? { nil }
    func makePaneChat(threadID: String, in context: WorkspaceContext) -> ChatViewModel? { nil }
    func makePaneNewChat(in context: WorkspaceContext) -> NewChatViewModel? { nil }
    func paneChatStarted(_ shell: ChatThreadShell) {}
    func paneWorktreeChats(_ worktree: String) -> [ChatThreadShell] { [] }
    func performPaneChatAction(_ action: ChatViewModel.Action, threadID: String, in context: WorkspaceContext) {}
    func toggleWorkspacePin(_ session: String) {}
    func renameWorkspaceSession(_ session: String, to name: String) {}
    func suggestWorkspaceName(_ session: String) async throws -> String { throw SessionNameUnavailable() }
}

@MainActor @Observable final class SessionWorkspaceViewModel {
    enum Action: Equatable {
        case operation(WorkspaceOperation), run, prepareRun, remove, restart, selectTab(String), closeTab(String), reopen(String)
        case newTab, moveTab(String, before: String?)
    }
    struct ReviewInputs: Equatable {
        let pane: WorkspacePane?
        let section: ReviewSection?
        let connected: Bool
        let base: String?
        let sessionID: String?
    }
    @ObservationIgnored private weak var context: WorkspaceContext?
    @ObservationIgnored private weak var service: (any WorkspaceServing)?
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    @ObservationIgnored private var previousReviewInputs: ReviewInputs?
    @ObservationIgnored private weak var presentedDiff: DiffViewModel?
    /// The chat's quick menu is on screen, and asks whether there are changes to offer.
    @ObservationIgnored private var quickMenuUp = false
    @ObservationIgnored private weak var presentedHistory: GitHistoryViewModel?
    private(set) var active = false {
        didSet { if oldValue != active { reviewStateChanged(force: true) } }
    }

    init(context: WorkspaceContext, service: any WorkspaceServing) {
        self.context = context; self.service = service
    }
    private var state: SessionWorkspaceState {
        if let read { return read }
        guard let context, let service else { return SessionWorkspaceState() }
        return service.workspaceState(in: context)
    }
    @ObservationIgnored private var read: SessionWorkspaceState?
    /// Reads several things of one lookup of the workspace, which each would otherwise make for itself. For reading alone:
    /// what `body` changes it would not see, and a view made in it that follows this model would follow nothing.
    func reading<Value>(_ body: () -> Value) -> Value {
        guard read == nil else { return body() }
        read = state
        defer { read = nil }
        return body()
    }
    var session: WorkspaceSession? { state.session }
    var title: String { state.title }
    /// The session's project, named before it in the title.
    var projectName: String? {
        guard session != nil, let name = state.project?.name, !name.isEmpty, name != title else { return nil }
        return name
    }
    var pinned: Bool { state.pinned }
    /// Auto Rename is waiting for the agent's name.
    private(set) var naming = false
    /// Why the last Auto Rename gave no name, until the next one.
    private(set) var namingError: String?
    @ObservationIgnored private var namingErrorExpiry: Task<Void, Never>?
    var terminal: TerminalSession? { state.terminal }
    var removingSession: Bool { state.removingSession }
    var buildTerminal: TerminalSession? { state.buildTerminal }
    var build: BuildWorkspaceViewModel? { state.build }
    var history: GitHistoryViewModel? { state.history }
    var diff: DiffViewModel? { state.diff }
    /// Code's one view of the changes and the history (`CodeController`), made with the diff it reads and gone with it.
    var codeReview: CodeReviewModel? {
        guard let diff = state.diff else { return nil }
        if let review = shownReview, review.diff === diff, review.history === state.history { return review }
        shownReview?.close()
        let review = CodeReviewModel(diff: diff, history: state.history)
        review.openFile = { [weak self, weak diff] path in
            guard let self, let diff, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return }
            context?.openFile((diff.worktree as NSString).appendingPathComponent(path))
        }
        shownReview = review
        return review
    }
    @ObservationIgnored private var shownReview: CodeReviewModel?
    var appearance: AppAppearance { state.appearance }
    var launchError: String? { state.launchError }
    var editorID: String? { state.editorID }
    var editorLabel: String? { state.editorLabel }
    var runScheme: String {
        if let scheme = state.build?.scheme, !scheme.isEmpty { return scheme }
        if let scheme = state.project?.runScheme, !scheme.isEmpty { return scheme }
        return String(localized: "Scheme")
    }
    /// The active web page's address when this workspace shows a page, for its favicon.
    var activePageURL: String? {
        guard let url = context?.activePage?.url, FaviconStore.host(of: url) != nil else { return nil }
        return url
    }
    var workspaceTitle: String {
        if context?.id == "scratch" { return String(localized: "Terminal") }
        return context?.activeDocument?.title ?? context?.activePage?.title ?? String(localized: "Workspace")
    }
    var terminalPrompt: String {
        context?.id == "scratch" ? String(localized: "Open an interactive shell.") : String(localized: "Opens a shell in \(shellFolder).")
    }
    var showsTerminal: Bool { session != nil || context?.id == "scratch" }
    var showsChanges: Bool { session != nil && context?.pane == .diff }
    var showsPage: Bool {
        !showsTerminal || showsChanges || context?.pane == .term || context?.pane == .simulator
    }
    /// What the pane shows: its pages and files (`term`), Diff or Simulator, never `off`. A pane
    /// this workspace cannot show falls back to the last one it can, then to the pages and files.
    var shownPane: WorkspacePane {
        guard let context else { return .term }
        if offers(context.pane) { return context.pane }
        return offers(context.lastPane) ? context.lastPane : .term
    }
    /// Diff needs a session, and Simulator the session's pane model.
    private func offers(_ pane: WorkspacePane) -> Bool {
        switch pane {
        case .diff: session != nil
        case .simulator: simulator != nil
        case .term: true
        case .off: false
        }
    }
    /// The Simulator panel's model, one per session.
    var simulator: DevicePageModel? { state.simulator }
    var showsBrowser: Bool { showsPage && !showsChanges && shownPane == .term }
    /// Beside a terminal the context pane is the window's inspector column, with its own section of
    /// the toolbar tracking the divider (`MainSplitViewController`).
    var showsInspector: Bool { showsTerminal && showsPage }
    /// Raycast Agents' Maximize Panel: the pane takes the screen's column too, the terminal folded
    /// away beside it, until it is restored or shut. Only while the pane is open.
    var paneMaximized: Bool { context?.maximizeAsked == true && showsInspector }
    func toggleMaximizedPane() {
        guard active, state.canPresent, showsInspector else { return }
        context?.maximizeAsked = !paneMaximized
    }
    /// Keyboard highlight in the address suggestions; nil means Enter submits the typed text. Here
    /// rather than in the bar, which the list it highlights is drawn apart from.
    var addressHighlight: Int?
    /// The session's agent CLI; a scratch shell or a shell-only session has none, and no footer.
    var agentDriver: (any AgentDriver)? { session.flatMap { SessionAgent(rawValue: $0.cli ?? "")?.driver } }
    var canSendAgentCommand: Bool { terminal?.ready == true && terminal?.agentBusy == false }
    private(set) var agentCatalog = AgentCatalog()
    /// The CLI `agentCatalog` is of: a session continued in another agent has another's models.
    @ObservationIgnored private var catalogCLI: String?
    private(set) var agentStatus: AgentStatus?
    private(set) var agentCommandError: String?
    /// What the footer last asked for, shown until the agent's own status says otherwise: Claude
    /// only records a new effort with its next turn, and Codex's picker takes a moment to walk.
    @ObservationIgnored private var reportedWhenSwitched: AgentSelection?
    @ObservationIgnored private var switchedAt = Date.distantPast
    private(set) var pendingSelection: AgentSelection?
    /// The preset the keyboard is choosing, shown over the terminal until it is switched to
    /// (`AgentSwitchNotice`). The serial tells each press from the last.
    struct SwitchNotice: Equatable {
        let preset: AgentPreset
        let serial: Int
    }
    private(set) var switchNotice: SwitchNotice?
    /// What the agent's own status says it is running.
    private var reportedSelection: AgentSelection? {
        agentStatus.flatMap { status in status.model.map { AgentSelection(model: $0, effort: status.effort) } }
    }
    var accountUsage: [AccountProvider: AgentAccountUsage] = [:]
    /// What the agent is running, as far as anyone can tell: a pending switch, else its status.
    var agentSelection: AgentSelection? { pendingSelection ?? reportedSelection }
    /// Changes whenever the agent finishes a turn, which is when the readout goes stale.
    @ObservationIgnored private(set) lazy var agentWatch = SessionAgentWatch(model: self)
    var agentStatusTrigger: String {
        "\(session?.id ?? "")|\(terminal?.agentTurns.revision ?? 0)|\(terminal?.agentBusy == true)"
    }
    /// The session's screen supplies visibility and cancellation; the pace stays here. Both CLIs write
    /// after every step of a turn, so a busy agent is read every couple of seconds. An idle one
    /// still gets a slow look, for a turn no hook reported.
    func watchAgentStatus() async {
        while !Task.isCancelled, context != nil {
            await loadAgentCatalog()
            await refreshAgentStatus()
            do { try await Task.sleep(for: .seconds(terminal?.agentBusy == true ? 2 : 5)) } catch { return }
        }
    }
    private func loadAgentCatalog() async {
        guard let driver = agentDriver, agentCatalog.models.isEmpty || catalogCLI != driver.cli else { return }
        if catalogCLI != driver.cli { agentCatalog = AgentCatalog(); agentStatus = nil; pendingSelection = nil }
        guard let value = await service?.agentCatalog(cli: driver.cli), context != nil, agentDriver?.cli == driver.cli else { return }
        agentCatalog = value
        catalogCLI = driver.cli
    }
    private func refreshAgentStatus() async {
        guard context != nil, let service, let driver = agentDriver, let session else { agentStatus = nil; return }
        let value = await service.agentStatus(cli: driver.cli, worktree: session.worktree, task: session.id)
        guard !Task.isCancelled, context != nil else { return }
        agentStatus = value
        // Only the model or effort moving answers a switch; the token count moves on its own. A
        // switch that never lands (keys dropped in a picker) must not be claimed for ever either.
        if pendingSelection != nil, reportedSelection != reportedWhenSwitched || Date().timeIntervalSince(switchedAt) > 20 {
            pendingSelection = nil
        }
    }
    var showsBuildActions: Bool { session != nil && state.project?.ide == "xcode" }
    /// What this worktree's IDE is still preparing, if anything. `ready` for every IDE that
    /// prepares nothing, so the toolbar can ask without knowing which ones do.
    var warmup: IDEWarmupState { state.warmup }
    var canOpenExternal: Bool { session != nil && !state.openingExternal && !state.changingSession }
    var canShowChanges: Bool { session != nil && state.connected }
    var canRun: Bool { showsBuildActions && state.connected && state.canPresent && !state.changingSession }
    var canRemove: Bool { session != nil && state.connected && state.canPresent && !state.changingSession }
    var canRestart: Bool { session != nil && state.canPresent && !state.changingSession }
    var canToggleContext: Bool { showsTerminal && context != nil }
    var reviewInputs: ReviewInputs {
        .init(pane: context?.pane, section: context?.reviewSection, connected: state.connected, base: state.reviewBase, sessionID: state.session?.id)
    }

    func setActive(_ value: Bool) {
        active = value
        // Leaving the session dismisses the switcher, and a dismissed switcher switches.
        if !value { commitPresetChoice() }
    }
    /// Diff's tab goes through the app, which loads the changes before showing them; with no
    /// backend to load them from it is selected as any tab is, and shows why it is empty.
    func selectTab(_ tab: WorkspaceTab) {
        if case .tool(.changes) = tab, !showsChanges, canShowChanges { toggleChanges(); return }
        onAction(.selectTab(tab.id))
    }
    /// The last of a kind leaves its empty tab (`WorkspaceContext.closeByHand`).
    func closeTab(_ tab: WorkspaceTab) { onAction(.closeTab(tab.id)) }
    func moveTab(_ id: String, before target: String?) { onAction(.moveTab(id, before: target)) }
    /// Only the workspace on screen may open tabs.
    var canOpenTab: Bool { active && state.canPresent }
    /// Whether a tab shows its close button. The only one of its kind with nothing in it is the kind's empty state: closing it would only make another.
    func offersClose(_ tab: WorkspaceTab) -> Bool {
        // Code's Changes tab is pinned.
        guard let context, !tab.isChanges else { return false }
        return context.tabs(of: PaneKind(tab)).count > 1 || !context.isBlank(tab)
    }
    func canBookmark(_ page: BrowserPage) -> Bool { context?.bookmarks?.canBookmark(page.url) == true }
    /// Whether the workspace on screen is visible to the user, for taking keyboard focus.
    var isActive: Bool { active }
    func newTab() { guard canOpenTab else { return }; onAction(.newTab) }
    func reviewStateChanged(force: Bool = false) {
        let inputs = reviewInputs
        if force || previousReviewInputs != inputs {
            previousReviewInputs = inputs
            prepareChanges()
        }
        documentStateChanged()
        terminalStateChanged()
    }
    /// Which terminal is on screen is the view's `if`; the model only keeps their style current.
    func terminalStateChanged() {
        let state = state
        state.terminal?.presentation.style = state.terminalStyle
        for tab in context?.tools ?? [] where tab.tool == .terminal {
            shell(for: tab)?.presentation.style = state.terminalStyle
        }
        state.buildTerminal?.presentation.style = state.terminalStyle
    }
    func documentStateChanged() {
        let state = state
        let streamed = context?.remotePanel?.tab
        let visible = active && context != nil
        let reviewing = ((visible && showsChanges) || streamed == WorkspaceTool.changes.id) && state.connected
        if presentedDiff !== state.diff { presentedDiff?.presentation.active = false; presentedDiff?.reviewing = false; presentedDiff?.peeking = false }
        if presentedHistory !== state.history { presentedHistory?.presentation.active = false; presentedHistory?.reading = false }
        presentedDiff = state.diff; presentedHistory = state.history
        // Here Code's one view reads the changes and the commits itself (`CodeReviewModel`): only a paired device's view of
        // the tab draws the diff's own page and the history's.
        let remote = streamed == WorkspaceTool.changes.id && state.connected
        let code = visible && showsChanges && state.connected
        state.diff?.presentation = .init(active: remote && context?.reviewSection != .history,
                                         appearance: state.appearance, font: state.documentFont)
        state.diff?.reviewing = reviewing
        // A file of Code's on screen reads the changes too, which its gutter marks.
        let wantsChanges = visible && showsBrowser && context?.kind == .code && context?.activeDocument != nil
        state.diff?.peeking = (quickMenuUp || wantsChanges || code) && visible && state.connected
        if wantsChanges, state.diff == nil, canShowChanges, listsWorktree, !askingChanges {
            askingChanges = true; perform(.prepareChanges); askingChanges = false
        }
        if wantsChanges { followFiles() }
        state.history?.presentation = .init(active: remote && context?.reviewSection == .history,
                                            appearance: state.appearance, font: state.documentFont)
        state.history?.reading = code && context?.reviewSection == .history
        // On any pane: the panel itself says whether it is shown, and a hidden session streams
        // nothing once the pane's short grace is over.
        state.simulator?.remoteCapture = streamed == WorkspaceTool.simulator.id
        state.simulator?.active = visible
        // Once each, not per page or document: every one of these rebuilds the workspace state.
        let shownPage = visible && showsBrowser ? context?.activePage : nil
        let shownDocument = visible && showsBrowser ? context?.activeDocument : nil
        for page in context?.pages ?? [] {
            let activePage = page === shownPage || page.id == streamed
            page.controls.active = activePage
            page.dialogs.active = activePage
            page.shown = activePage
        }
        for document in context?.documents ?? [] {
            document.presentation = .init(active: document === shownDocument || document.id == streamed,
                                           appearance: state.appearance, font: state.documentFont, editor: state.editorStyle)
        }
    }
    func prepareChanges() { if active && showsChanges { perform(.prepareChanges) } }
    /// Asking for the changes calls back here: asked once.
    @ObservationIgnored private var askingChanges = false
    /// A file's place in the worktree, when it is in it.
    func relativePath(_ file: EditorDocumentViewModel) -> String? {
        guard let root = session?.worktree, !root.isEmpty else { return nil }
        let prefix = root.hasSuffix("/") ? root : root + "/", path = file.record.path
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
    }
    /// Each open file of the worktree is given its part of the changes as they are read, for its gutter; once the first is shown.
    @ObservationIgnored private var filesFollow: Observing?
    private func followFiles() {
        guard filesFollow == nil else { return }
        filesFollow = Observing(changed: { [weak self] in self?.comparisons ?? [:] }) { [weak self] now in
            for document in self?.context?.documents ?? [] { if let part = now[document.id] { document.compare(patch: part.patch, untracked: part.untracked) } }
        }
    }
    struct Comparison: Equatable { let patch: String, untracked: Bool }
    /// By document: its section of the working changes; none until they are read.
    var comparisons: [String: Comparison] {
        guard let context, let snapshot = diff?.snapshot, snapshot.revision != nil else { return [:] }
        var sections: [String: Substring] = [:]
        for section in DiffSnapshot.sections(snapshot.diff) where sections[section.path] == nil { sections[section.path] = section.text }
        var parts: [String: Comparison] = [:]
        for document in context.documents {
            guard let path = relativePath(document) else { continue }
            parts[document.id] = Comparison(patch: sections[path].map(String.init) ?? "", untracked: snapshot.untracked.contains(path))
        }
        return parts
    }
    /// The shell a pane Terminal tab shows.
    func shell(for tab: WorkspaceToolTab) -> TerminalSession? {
        guard let context else { return nil }
        return service?.workspaceShell(tab, in: context)
    }
    /// A Terminal tab goes by its worktree's folder, numbered past the first: `app`, `app 2`.
    func shellTitle(_ tab: WorkspaceToolTab) -> String {
        tab.number == 1 ? shellFolder : "\(shellFolder) \(tab.number)"
    }
    /// Where a shell opens, by name.
    var shellFolder: String { WorkspaceTool.shellFolder(in: session?.worktree) }
    /// The Terminal tabs whose shell was asked for: by "+", or by the button of the empty tab (`PaneNote.terminal`). Coming to one, or back to one at the next launch,
    /// starts none by itself, but one that still runs is gone back to.
    private var askedShells: Set<WorkspaceToolTab> = []
    func startsShell(_ tab: WorkspaceToolTab) -> Bool {
        askedShells.contains(tab) || tab.tool == .terminal && context.map { service?.shellRuns(tab, in: $0) == true } == true
    }
    func startShell(_ tab: WorkspaceToolTab) { if tab.tool == .terminal { askedShells.insert(tab) } }
    /// What an empty tab's button does, for one asked for in words.
    func begin(_ tab: WorkspaceToolTab) {
        guard canOpenTab, let context, context.tools.contains(tab), context.isBlank(.tool(tab)) else { return }
        switch tab.tool {
        case .files: context.worktreeFiles(for: tab).treeShown = true
        case .terminal: startShell(tab)
        case .chat: preparePaneChat(tab)
        case .simulator: simulator?.choose()
        case .changes, .output: break
        }
    }
    /// The number's next tab asks anew.
    func shellTabClosed(_ tab: WorkspaceToolTab) { askedShells.remove(tab) }
    /// A shell in a new Terminal tab.
    private func openShell(replacingBlank: Bool = false) {
        guard let context else { return }
        context.openTool(.terminal, replacingBlank: replacingBlank, another: true)
        if case .tool(let tab)? = context.activeID.flatMap(context.tab) { startShell(tab) }
    }
    func prepareShell(_ tab: WorkspaceToolTab) async {
        guard let context, let service, startsShell(tab) else { return }
        await service.prepareWorkspaceShell(tab, in: context)
    }
    func openEditor() { if canOpenExternal && editorLabel != nil { perform(.openEditor) } }
    func openFile() { perform(.openFile) }
    func toggleChanges() { if canShowChanges { perform(.changes) } }
    /// The tools voice control may open beside the tabs there are: Files, Terminal and Chat every time, as each pick opens another,
    /// the others while they have no tab.
    func startPageTools() -> [StartPageTool] {
        guard let context, listsWorktree else { return [] }
        // By the tools' own names, which voice control knows them by.
        func offer(_ tool: WorkspaceTool, _ perform: @escaping () -> Void) -> StartPageTool { .init(id: tool == .changes ? "diff" : tool.rawValue, perform: perform) }
        var tools = [offer(.files) { [weak context] in context?.openTool(.files, replacingBlank: true, another: true) },
                     offer(.terminal) { [weak self] in self?.openShell(replacingBlank: true) }]
        if canShowChanges, !context.tools.contains(.changes) { tools.append(offer(.changes) { [weak self] in self?.toggleChanges() }) }
        tools.append(offer(.chat) { [weak self] in self?.openNewChat(replacingBlank: true) })
        for kind in [PaneKind.simulator, .output] where paneKinds.contains(kind) && context.tabs(of: kind).isEmpty {
            tools.append(offer(kind.tool!) { [weak self] in self?.showKind(kind) })
        }
        return tools
    }

    // MARK: The pane's kinds (`PaneTabStrip`)

    /// The kinds the strip lists: those this workspace has something to show for, and any with a tab open.
    var paneKinds: [PaneKind] {
        guard let context else { return [] }
        let open = Set(context.tabs.map(PaneKind.init))
        return reading {
            PaneKind.allCases.filter { kind in
                switch kind {
                case .web: true
                case .code, .terminal, .chat: listsWorktree || open.contains(kind)
                // As Output: there once a Run on a simulator attached one, never for a project only because it is Xcode's (a Mac app has none).
                case .simulator: open.contains(kind) || simulator?.attachedDeviceUdid != nil
                case .output: buildTerminal != nil
                }
            }
        }
    }
    /// The kind's tab shown last, or its first one, opened.
    func showKind(_ kind: PaneKind) {
        guard canOpenTab, let context else { return }
        if context.kind == kind, showsPage { return }
        if let tab = context.lastTab(of: kind) { return selectTab(tab) }
        switch kind {
        // Its Changes tab, or with none to show the explorer.
        case .code: if canShowChanges, listsWorktree { openChanges() } else { context.openTool(.files) }
        case .web: newBlankPage()
        case .chat: context.openChat()
        case .terminal, .simulator, .output: kind.tool.map { context.openTool($0) }
        }
    }
    /// Another tab of the kind, from the "+" beside its tabs.
    func addTab(_ kind: PaneKind) {
        guard canOpenTab, let context else { return }
        switch kind {
        case .web:
            // Always one more, empty ones beside it or not, but for the empty page, which becomes the first.
            if context.emptyPage == nil { context.fillerPageID = nil }
            newTab()
            context.replaceableBlank?.controls.setEditingAddress(true)
        // The explorer, to pick a file for the tab.
        case .code: context.openTool(.files, another: true)
        case .terminal: openShell()
        case .chat: openNewChat()
        case .simulator, .output: showKind(kind)
        }
    }
    /// A pane brought in with no tab shows the changes, the strip's first, or where there are none a web page of the pane's own.
    func fillPane() {
        guard let context, context.activeID == nil else { return }
        if canShowChanges, listsWorktree { toggleChanges() }
        guard context.activeID == nil else { return }
        newBlankPage()
    }
    /// The web pages' empty page.
    private func newBlankPage() {
        guard let context else { return }
        newTab()
        if let page = context.activePage, page.controls.isBlank { context.fillerPageID = page.id }
    }
    /// The build's terminal, once it may be shown: a viewer and a build that both found no shell would each create one.
    var buildOutput: TerminalSession? { buildTerminal.flatMap { $0.ready || build?.starting != true ? $0 : nil } }

    // MARK: The chat's quick menu (`SessionQuickMenu`)

    /// The quick menu came on screen or left it. While it is up the worktree's changes are read and watched behind it, so it
    /// offers Changes only when there are some.
    func watchChanges(_ on: Bool) {
        guard on != quickMenuUp else { return }
        quickMenuUp = on
        if on, state.diff == nil, canShowChanges, listsWorktree { perform(.prepareChanges) }
        documentStateChanged()
    }
    /// The worktree has changes, as last read.
    var hasChanges: Bool { diff?.hasChanges == true }
    /// Changes in the pane, which it brings in. Asked for again, the app would put them away.
    func openChanges() { if canOpenTab, listsWorktree, !showsChanges { toggleChanges() } }
    /// The kinds the pane has something open of, by its strip's order: an empty tab is nothing to go to, and Changes has its own icon.
    var openKinds: [PaneKind] {
        guard let context else { return [] }
        return PaneKind.allCases.filter { !filled(of: $0, in: context).isEmpty }
    }
    /// Shows the kind's tab shown last that has something in it, bringing in the pane.
    func showOpen(_ kind: PaneKind) {
        guard canOpenTab, let context else { return }
        let open = filled(of: kind, in: context), last = context.lastTab(of: kind)
        if let tab = open.first(where: { $0.id == last?.id }) ?? open.last { selectTab(tab) }
    }
    private func filled(of kind: PaneKind, in context: WorkspaceContext) -> [WorkspaceTab] {
        context.tabs(of: kind).filter { tab in
            switch tab {
            case .page(let page): !page.controls.isBlank
            case .tool(let tool) where tool.tool == .changes: false
            case .tool(let tool) where tool.tool == .chat: context.chatThread(for: tool) != nil
            case .tool, .file: !context.isBlank(tab)
            }
        }
    }
    /// "#482" for a session started from a pull request.
    var pullRequestNumber: String? {
        guard let parts = session.flatMap({ URL(string: $0.url) })?.pathComponents,
              let at = parts.lastIndex(of: "pull"), at + 1 < parts.count, Int(parts[at + 1]) != nil else { return nil }
        return "#" + parts[at + 1]
    }
    func openPullRequest() {
        guard canOpenTab, pullRequestNumber != nil, let url = session.flatMap({ URL(string: $0.url) }) else { return }
        _ = openInBrowser(url)
    }

    /// Another web page: the new one on show, else one opened, its
    /// address field ready to type in.
    func openWebPage() {
        guard canOpenTab, let context else { return }
        if let blank = context.replaceableBlank, context.emptyPage == nil { blank.controls.setEditingAddress(true); return }
        newTab()
        context.replaceableBlank?.controls.setEditingAddress(true)
    }

    /// Whether there is a worktree for the Files picker to list. The scratch Terminal has none, but
    /// can still open files, from the terminal's links.
    var listsWorktree: Bool { session?.worktree.isEmpty == false }
    /// What the Simulator or Output shows went (the backend changed, the session closed): its tab has nothing
    /// left to show, so the pane goes back to the page or file shown before it rather than sitting
    /// blank with no tabs.
    func leaveEnded(_ tool: WorkspaceTool) {
        guard let context, tool == .simulator ? simulator == nil : buildTerminal == nil, context.tools.contains(where: { $0.tool == tool }) else { return }
        if context.activeTool == tool, let last = context.lastShownID.flatMap(context.tab) { context.select(last) }
        context.close(.tool(WorkspaceToolTab(tool)))
    }
    /// A link from elsewhere in the window (a Today menu row) opens in this session's browser, as
    /// the chat's links do.
    @discardableResult func openLink(_ url: URL) -> Bool {
        guard active, state.canPresent else { return false }
        return openInBrowser(url)
    }
    /// A link from the chat opens in this session's browser, beside the chat, and brings it in.
    private func openInBrowser(_ url: URL) -> Bool {
        guard let context, context.open(url.absoluteString) != nil else { return false }
        context.setPane(.term)
        return true
    }
    /// A file the chat names opens in this session's pane, beside the chat.
    private func openFileFromChat(_ path: String, line: Int?) {
        guard let context, context.openFile(path, line: max(line ?? 1, 1)) != nil else { return }
        context.setPane(.term)
    }
    func run() { namingError = nil; if canRun { onAction(.run) } }
    /// The run destination menu's lists, loaded when the build title appears so the menu opens on them.
    func prepareRun() { if canRun { onAction(.prepareRun) } }
    /// A pick in the run destination menu, saved at once.
    func chooseScheme(_ scheme: String) {
        guard canRun, let build else { return }
        Task { await build.choose(scheme: scheme) }
    }
    func chooseDestination(_ simulator: String) {
        guard canRun, let build else { return }
        Task { await build.choose(simulator: simulator) }
    }
    /// Asks for the destinations afresh: a device plugged in since is not in the kept list.
    func refreshRunDestinations() {
        guard canRun, let build else { return }
        Task { await build.loadDestinations() }
    }
    func remove() { if canRemove { onAction(.remove) } }
    func restart() { if canRestart { onAction(.restart) } }
    func togglePin() { if let session { service?.toggleWorkspacePin(session.id) } }
    /// `id` is the session the prompt was opened on.
    func rename(_ id: String, to name: String) { service?.renameWorkspaceSession(id, to: name) }
    func suggestName(_ id: String) async throws -> String {
        guard let service else { throw SessionNameUnavailable() }
        return try await service.suggestWorkspaceName(id)
    }
    /// Has the agent name the session and saves the name, unless it was renamed by hand meanwhile.
    func autoRename() async {
        guard !naming, let session, let service else { return }
        naming = true; namingError = nil; namingErrorExpiry?.cancel()
        defer { naming = false }
        do {
            let name = try await service.suggestWorkspaceName(session.id)
            guard let current = self.session, current.id == session.id, current.name == session.name else { return }
            service.renameWorkspaceSession(session.id, to: name)
        } catch {
            namingError = error.localizedDescription
            // Told for a while, then the title has its place back for how a Run goes.
            namingErrorExpiry?.cancel()
            namingErrorExpiry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if !Task.isCancelled { self?.namingError = nil }
            }
        }
    }
    func openTerminal() { if showsTerminal { perform(.openTerminal) } }
    /// Types a slash command into the running agent. Mid-turn input would queue behind the
    /// turn, so the controls wait for the agent to go idle.
    func compactAgent() { if let driver = agentDriver { typeToAgent([.line(driver.compactCommand)]) } }
    func clearAgent() { if let driver = agentDriver { typeToAgent([.line(driver.clearCommand)]) } }
    func isRunning(_ selection: AgentSelection) -> Bool {
        guard let running = agentSelection else { return false }
        return agentCatalog.selection(selection, isRunning: running, among: agentPresets)
    }
    /// The presets, in Next Model's order. `SessionAgentWatch` reads their storage and hands the
    /// resolved list over, so Next Model and the switcher cannot disagree.
    var agentPresets: [AgentPreset] = []
    var canCycleAgentPreset: Bool { context != nil && canSendAgentCommand && agentPresets.count > 1 }
    /// The next or previous preset in menu order, wrapping. From a model no preset names, the
    /// first. Over the terminal each press only moves the choice, as ⌘Tab does, so a model passed
    /// on the way is never typed to the agent; it switches when the switcher goes.
    func cycleAgentPreset(_ direction: Int) {
        guard canCycleAgentPreset else { return }
        let presets = agentPresets
        let from = switchNotice?.preset.selection ?? agentSelection
        let current = from.flatMap { from in presets.firstIndex { agentCatalog.selection($0.selection, isRunning: from, among: presets) } }
        choosePreset(presets[current.map { ($0 + direction + presets.count) % presets.count } ?? 0])
    }
    /// A preset chosen from the keyboard. Over the terminal it is shown in the switcher, which goes
    /// and switches when the shortcut's modifiers are let go (`AgentSwitchKeys`); in Chat, whose
    /// composer names the model, it switches at once.
    func choosePreset(_ preset: AgentPreset) {
        guard context != nil, canSendAgentCommand else { return }
        if showsChat {
            if !isRunning(preset.selection) { switchAgent(to: preset.selection) }
            return
        }
        agentCommandError = nil
        switchNotice = SwitchNotice(preset: preset, serial: (switchNotice?.serial ?? 0) + 1)
    }
    /// The switcher goes and the agent switches to its pick: the modifiers let go, the app, the
    /// session or the terminal left. One back where it started types nothing.
    func commitPresetChoice() {
        guard let chosen = switchNotice?.preset else { return }
        switchNotice = nil
        guard !isRunning(chosen.selection) else { return }
        // The agent may have taken a turn while the keys were held; say so rather than drop it.
        guard canSendAgentCommand else {
            agentCommandError = String(localized: "The model was not switched: the agent is busy."); return
        }
        switchAgent(to: chosen.selection)
    }
    /// Escape over the switcher: it goes, and the agent keeps its model.
    func cancelPresetChoice() { switchNotice = nil }
    /// Switches the agent inside its running conversation. The driver knows what its CLI wants
    /// typed; this only carries it out.
    func switchAgent(to selection: AgentSelection) {
        guard context != nil, canSendAgentCommand, let driver = agentDriver else { return }
        // A pick in the panel overrides a choice the keyboard is still making.
        switchNotice = nil
        guard let model = agentCatalog.model(selection.model) else {
            agentCommandError = String(localized: "\(selection.model) is not a model this CLI lists."); return
        }
        let effort = model.efforts.contains { $0.id == selection.effort } ? selection.effort : nil
        do {
            let inputs = try driver.switchInputs(to: model, effort: effort, in: agentCatalog)
            switching(to: AgentSelection(model: model.id, effort: effort ?? model.defaultEffort))
            typeToAgent(inputs)
        } catch { agentCommandError = error.localizedDescription }
    }
    /// The agent is being switched, from here or a paired device: shown at once. Nil when that failed.
    func switching(to selection: AgentSelection?) {
        reportedWhenSwitched = reportedSelection
        switchedAt = Date()
        pendingSelection = selection
    }
    /// The commands typed to the agent, one after another: a switch, Compact or Clear asked for
    /// while another is still being typed (Codex's picker takes a second to walk) waits its turn
    /// rather than typing into it.
    @ObservationIgnored private var commandTail: Task<Void, Never>?
    @ObservationIgnored private var commandsTyping = 0
    private func typeToAgent(_ inputs: [AgentInput]) {
        guard context != nil, canSendAgentCommand, let terminal else { return }
        agentCommandError = nil
        let previous = commandsTyping > 0 ? commandTail : nil
        commandsTyping += 1
        commandTail = Task { [weak self] in
            if let previous {
                await previous.value
                // The agent redraws after a command; one typed into the redraw drops keys.
                try? await Task.sleep(for: .milliseconds(700))
            }
            guard let self else { return }
            defer { self.commandsTyping -= 1 }
            guard self.context != nil else { return }
            // The one before may have started a turn, as Compact does.
            guard self.canSendAgentCommand else {
                self.agentCommandError = String(localized: "Not sent: the agent is busy.")
                self.pendingSelection = nil
                return
            }
            do { try await terminal.submitToAgent(inputs) } catch {
                self.agentCommandError = error.localizedDescription
                self.pendingSelection = nil
            }
        }
    }
    /// The error is shown for a while and then goes, unless a newer one has taken its place.
    func dismissAgentCommandError(_ error: String) {
        guard context != nil, agentCommandError == error else { return }
        agentCommandError = nil
    }
    func stopBuild() async { await build?.stop() }
    func toggleContext() { setContextPresented(!showsPage) }

    // MARK: Chat overlay (prototype)

    /// The chat drawn over the terminal, made on first show and kept while the workspace lives.
    private(set) var chat: TranscriptChatModel?
    /// The CLI `chat` was made for, whose transcript and commands it reads.
    @ObservationIgnored private var chatCLI: String?
    private(set) var showsChat = false
    var canShowChat: Bool { session?.cli != nil && terminal != nil }
    /// In Chat: the chat is what is on screen, over the terminal.
    var chatCoversTerminal: Bool { showsChat && chat != nil }

    /// Each session keeps the mode it was left in, across relaunches; Terminal until it is changed.
    private static func chatModeKey(_ sessionID: String) -> String { "workspace.chatMode.\(sessionID)" }
    /// Whether the session opens in Chat, for whoever hands it the keyboard.
    static func opensInChat(sessionID: String) -> Bool { UserDefaults.standard.bool(forKey: chatModeKey(sessionID)) }
    /// Leaves the session in Chat, for a screen not made yet: Search opening a session by what its
    /// agent said.
    static func openInChat(sessionID: String) { UserDefaults.standard.set(true, forKey: chatModeKey(sessionID)) }

    /// Called when the terminal appears, so a session left in Chat opens in Chat.
    func restoreChatMode() {
        guard let session, Self.opensInChat(sessionID: session.id) else { return }
        setChatShown(true)
    }

    /// The keyboard goes to what is on screen: the chat's message field, or the terminal.
    func focusAgent() {
        if chatCoversTerminal { chat?.requestFocus() } else { terminal?.surface.requestFocus() }
    }

    func toggleChat() { setChatShown(!showsChat) }

    /// How the terminal's agent stands, for the chat over it.
    var chatAgentState: TranscriptChatOverlay.State {
        guard let terminal else { return .init(active: isActive) }
        return .init(busy: terminal.agentBusy, idle: terminal.agentTurns.idle, asking: terminal.agentTurns.mayBeAsking,
                     startedAt: terminal.agentStartedAt, active: isActive)
    }
    /// Tells the chat of its agent, another session on screen or not: a message still being typed goes by it.
    @ObservationIgnored private var chatFollows: Observing?
    private func followChatAgent() {
        chatFollows?.end()
        chatFollows = nil
        guard showsChat, let chat else { return }
        chatFollows = Observing(reading: { [weak self] in self?.chatAgentState }) { [weak chat] in if let now = $0 { chat?.take(now) } }
    }

    /// The conversation the terminal's agent is in: as its hooks last said, or as it was launched.
    /// Read on every poll: `/clear` starts a new one under the same agent.
    private var agentConversation: String? {
        [terminal?.agentTurns.sessionID, session?.sessionId].compactMap { $0 }.first { !$0.isEmpty }
    }

    func setChatShown(_ shown: Bool) {
        guard canShowChat, let session, let cli = session.cli else { return }
        // The switcher is the terminal's; leaving it dismisses it, and a dismissed switcher switches.
        commitPresetChoice()
        UserDefaults.standard.set(shown, forKey: Self.chatModeKey(session.id))
        // Another agent's chat: what was sent in it and never typed is for the one that came.
        var left: TranscriptChatModel?
        if chatCLI != cli { left = chat; chat = nil; chatCLI = cli }
        defer { left?.retire() }
        if shown || left?.hasUnsent == true, chat == nil {
            let worktree = session.worktree, id = session.id
            chat = TranscriptChatModel(
                agentName: SessionAgent(rawValue: cli)?.label ?? cli.capitalized,
                load: { [weak self] since in
                    guard let service = self?.service else { return AgentTranscript(revision: "", turns: [], hooks: nil) }
                    return try await service.agentTranscript(cli: cli, worktree: worktree, since: since,
                                                             conversation: self?.agentConversation)
                },
                deliver: TranscriptChatModel.typing(into: { [weak self] in self?.terminal }),
                interrupt: TranscriptChatModel.interrupting { [weak self] in self?.terminal },
                key: TranscriptChatModel.keying { [weak self] in self?.terminal },
                commands: { [weak self] in await self?.service?.agentCommands(cli: cli, worktree: worktree) ?? [] },
                menus: AgentMenuModel(cli: cli, terminal: { [weak self] in self?.terminal }),
                screen: { [weak self] in await self?.terminal?.viewportText()?.components(separatedBy: "\n") },
                promptLine: { AgentDrivers.of(cli)?.promptLine($0) },
                permissions: .init(
                    // Read on every poll: a restarted session's terminal runs under a new id.
                    runID: { [weak self] in self?.terminal?.termID },
                    watch: { [weak self] runID, watcher in
                        self?.chatWatcher = watcher.id
                        self?.service?.watchPermissions(runID: runID, watcher)
                    },
                    unwatch: { [weak self] runID in
                        guard let self, let watcher = chatWatcher else { return }
                        service?.unwatchPermissions(runID: runID, watcher: watcher)
                    },
                    answer: { [weak self] id, decision in
                        guard let service = self?.service else { throw BackendError.operation(String(localized: "The workspace is closed.")) }
                        try await service.answerPermission(id, decision: decision)
                    },
                    reply: { [weak self] id, reply in
                        guard let service = self?.service else { throw BackendError.operation(String(localized: "The workspace is closed.")) }
                        try await service.answerPermission(id, reply: reply)
                    }),
                thread: .init(
                    context: ChatPageContext(threadId: "transcript-\(id)", projectId: session.projectId, cwd: worktree,
                                             projectName: state.project?.name ?? "", readOnly: true),
                    read: { [weak self] since, part in
                        guard let service = self?.service else { throw BackendError.operation(String(localized: "The workspace is closed.")) }
                        return try await service.sessionChat(id, since: since, older: part.older)
                    },
                    next: { [weak self] since, _ in
                        guard let service = self?.service else { throw BackendError.operation(String(localized: "The workspace is closed.")) }
                        return try await service.sessionChat(id, since: since, older: false)
                    },
                    step: { [weak self] call in
                        guard let service = self?.service else { throw TranscriptChatModel.unavailable }
                        return try await service.sessionStep(id, step: call)
                    },
                    files: { @MainActor [weak self] method, params in
                        guard let service = self?.service else { throw TranscriptChatModel.unavailable }
                        return try await service.chatFolderRead(method, params: params)
                    }),
                showTerminal: { [weak self] in self?.setChatShown(false) },
                openLink: { [weak self] url in self?.openInBrowser(url) ?? false },
                openFile: { [weak self] path, line in self?.openFileFromChat(path, line: line) })
            if let left { chat?.takeUnsent(from: left) }
        }
        defer {
            // Set on every call: a restarted session's terminal is a new one, and must be covered too.
            terminal?.coveredByChat = chatCoversTerminal
            followChatAgent()
            // Its page may not be on screen to end it.
            if !showsChat { chat?.disappear() }
        }
        guard showsChat != shown else { return }
        showsChat = shown
        // A switch by hand takes the keyboard with it; the terminal would otherwise keep it hidden.
        if active { focusAgent() }
    }

    /// The workspace owns its chat, so its chat goes with it.
    isolated deinit { chatFollows?.end(); filesFollow?.end(); chat?.retire(); paneChats.values.forEach { $0.retire() } }

    // MARK: The terminal's prompts

    // Over the terminal the agent asks in its own prompt, as its CLI draws it: nothing watches its
    // prompts there, so a Codex request goes straight back to the terminal and a Claude one is left
    // to the prompt Claude draws beside the hook (`AppViewModel.unshown`). Only the chat view, which
    // covers the terminal, answers them in a panel of its own.

    /// The watcher the chat view last gave its prompts to, which its leaving names.
    @ObservationIgnored private var chatWatcher: UUID?

    // MARK: Chat tabs

    /// Each Chat tab's model, made when the tab is first shown. A tab's chat is a thread of its own
    /// in the chat backend, tagged with the session's worktree; it is not the terminal agent's
    /// conversation and shares nothing with it but the folder.
    private(set) var paneChats: [WorkspaceToolTab: PaneChatModel] = [:]
    /// The session closed: no Chat tab is made again.
    @ObservationIgnored private var paneChatsRetired = false

    func paneChat(for tab: WorkspaceToolTab) -> PaneChatModel? { paneChats[tab] }

    /// A new chat's form in a tab of its own.
    private func openNewChat(replacingBlank: Bool = false) {
        guard let context else { return }
        preparePaneChat(context.openChat(replacingBlank: replacingBlank))
    }
    /// What an empty Chat tab says one started there would know: the session's agent's work, where it has an agent.
    var paneChatHint: String {
        session?.cli?.isEmpty == false ? String(localized: "It knows what this session has done.") : String(localized: "It works in this session’s worktree.")
    }

    enum PaneChatPhase { case loading, offline, missing, empty }
    /// What a tab with neither form nor page is waiting on.
    func paneChatPhase(_ tab: WorkspaceToolTab) -> PaneChatPhase {
        guard let service, service.paneChatsConnected else { return .offline }
        if let thread = context?.chatThread(for: tab), service.paneChatsLoaded, service.paneChatShell(thread) == nil { return .missing }
        return context?.chatThread(for: tab) == nil ? .empty : .loading
    }
    /// Changes when a tab can be made, or made again: the backend comes, a restored tab's chat is
    /// heard of, a chat is started in it.
    func paneChatKey(_ tab: WorkspaceToolTab) -> String {
        let thread = context?.chatThread(for: tab) ?? ""
        let known = thread.isEmpty ? false : service?.paneChatShell(thread) != nil
        return "\(tab.rawValue)|\(thread)|\(known)|\(service?.paneChatsConnected == true)"
    }
    /// The tab's title: its chat's, live as the backend renames it, or "New Chat" before one.
    func paneChatTitle(_ tab: WorkspaceToolTab) -> String {
        guard let thread = context?.chatThread(for: tab), let shell = service?.paneChatShell(thread) else { return String(localized: "New Chat") }
        return shell.label
    }
    /// The CLI whose glyph the tab shows: its chat's, else the one its form has picked, else the session's.
    func paneChatCLI(_ tab: WorkspaceToolTab) -> String? {
        if let thread = context?.chatThread(for: tab), let cli = service?.paneChatShell(thread)?.cli { return cli }
        return paneChats[tab]?.form?.agent ?? session?.cli
    }

    /// As its tab comes on screen, or what it waited on arrives: the chat it is bound to. A form is made once a new chat is asked for.
    func resumePaneChat(_ tab: WorkspaceToolTab) {
        if context?.chatThread(for: tab) != nil || paneChats[tab]?.form != nil { preparePaneChat(tab) }
    }
    /// Makes the tab's model, and in it the form or the chat the tab is bound to.
    func preparePaneChat(_ tab: WorkspaceToolTab) {
        guard !paneChatsRetired, tab.tool == .chat, let context, context.tools.contains(tab), let service else { return }
        let model = paneChats[tab] ?? {
            let model = PaneChatModel(tab: tab)
            paneChats[tab] = model
            return model
        }()
        if let thread = context.chatThread(for: tab) {
            guard model.threadID != thread, let chat = service.makePaneChat(threadID: thread, in: context) else { return }
            chat.onAction = { [weak self] action in self?.paneChatAction(action, threadID: thread) }
            model.show(chat: chat)
        } else if model.form == nil, model.chat == nil {
            guard let form = service.makePaneNewChat(in: context) else { return }
            form.onAction = { [weak self, weak model] action in
                guard let self, let model, !model.retired else { return }
                switch action { case .created(let shell): paneChatCreated(shell, in: model.tab) }
            }
            model.show(form: form)
        }
    }

    /// The worktree's chats a tab's form offers to open: those of this session's panes no tab
    /// shows now, newest first. None for a tab that shows a chat.
    func paneExistingChats(_ tab: WorkspaceToolTab) -> [ChatThreadShell] {
        guard !paneChatsRetired, let context, context.chatThread(for: tab) == nil,
              let worktree = session?.worktree, !worktree.isEmpty, let service else { return [] }
        let shown = Set(context.tools.compactMap { context.chatThread(for: $0) })
        return service.paneWorktreeChats(worktree).filter { !shown.contains($0.id) }
    }

    /// One of the worktree's chats, opened in the tab whose form offered it.
    func openExistingPaneChat(_ threadID: String, in tab: WorkspaceToolTab) {
        guard !paneChatsRetired, let context, context.tools.contains(tab), context.chatThread(for: tab) == nil,
              paneExistingChats(tab).contains(where: { $0.id == threadID }) else { return }
        context.bindChat(tab, thread: threadID)
        preparePaneChat(tab)
    }

    private func paneChatCreated(_ shell: ChatThreadShell, in tab: WorkspaceToolTab) {
        guard !paneChatsRetired, let context, context.tools.contains(tab) else { return }
        service?.paneChatStarted(shell)
        context.bindChat(tab, thread: shell.id)
        preparePaneChat(tab)
    }

    /// What a tab's page asks for. A file opens in this pane, inside the worktree only; another
    /// chat (a fork, a subagent's thread) in a Chat tab of its own here; the rest goes to the app.
    private func paneChatAction(_ action: ChatViewModel.Action, threadID: String) {
        guard !paneChatsRetired, let context, let service else { return }
        switch action {
        case .openFile(let path, let line):
            guard let worktree = session?.worktree, let file = ChatFileAccess.confined(path, to: worktree) else { return }
            openFileFromChat(file, line: line)
        case .openThread(let id):
            guard id != threadID else { return }
            service.performPaneChatAction(action, threadID: threadID, in: context)
            context.openChat(thread: id)
        default:
            service.performPaneChatAction(action, threadID: threadID, in: context)
        }
    }

    /// The context closed a Chat tab: its page goes, its chat stays.
    func chatTabClosed(_ tab: WorkspaceToolTab) { paneChats.removeValue(forKey: tab)?.retire() }
    /// The context's tabs were replaced by a snapshot: a model whose tab is gone, or now shows
    /// another chat, goes.
    func chatTabsRestored() {
        for (tab, model) in paneChats {
            let bound = context?.chatThread(for: tab)
            if context?.tools.contains(tab) != true || (model.chat != nil && model.threadID != bound) || (model.form != nil && bound != nil) {
                paneChats.removeValue(forKey: tab); model.retire()
            }
        }
    }
    /// The session closed: every Chat tab's page goes, for good.
    func retireChats() {
        paneChatsRetired = true
        let models = paneChats.values
        paneChats = [:]
        models.forEach { $0.retire() }
    }
    /// A `chat-thread` event: to every tab showing that chat.
    func receivePaneChatEvents(threadID: String, events: [JSONValue]) {
        for model in paneChats.values where model.threadID == threadID { model.chat?.receive(events: events) }
    }
    /// A `chat-shell` event: the tabs showing that chat take the backend's word on it.
    func paneChatShellChanged(_ shell: ChatThreadShell, projectName: String) {
        for model in paneChats.values where model.threadID == shell.id { model.chat?.update(shell: shell, projectName: projectName) }
    }
    /// A chat was deleted: the tabs showing it close.
    func paneChatRemoved(_ threadID: String) {
        guard let context else { return }
        for tab in context.tools where context.chatThread(for: tab) == threadID { context.close(.tool(tab)) }
    }
    /// Chat events were missed: every tab's page reads its thread again, and its providers.
    func resyncPaneChats() {
        for model in paneChats.values { model.chat?.live.changed() }
    }
    func refreshPaneChatProviders() {
        for model in paneChats.values { model.chat?.live.refreshProviders() }
    }
    func setContextPresented(_ presented: Bool) {
        guard canToggleContext, let context else { return }
        // A pane shut is restored: opened again, it comes back at its own width.
        guard presented else { context.setPane(.off); return }
        let shown = presentable(context.lastPane)
        if shown == .term { context.showPages() } else { context.setPane(shown) }
    }
    /// `pane` if this workspace can still show it, else the pages: a Simulator whose run has ended,
    /// or Changes without a session, would open a tab with nothing in it.
    func presentable(_ pane: WorkspacePane) -> WorkspacePane { offers(pane) ? pane : .term }
    func reopen(_ visit: WorkspaceVisit) {
        guard active, state.canPresent else { return }
        onAction(.reopen(visit.id))
    }
    private func perform(_ operation: WorkspaceOperation) {
        guard context != nil else { return }
        onAction(.operation(operation))
    }
}

