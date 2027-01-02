import AppKit
import Foundation
import Observation
import WebKit

@MainActor @Observable
public final class AppViewModel {
    public let shell: ShellStore
    @ObservationIgnored private let shellFactory: any ShellFeatureFactory
    @ObservationIgnored private let shellCoordinator: ShellCoordinator
    let viewer: ViewerStore
    /// Voice control, switched by the button beside Settings.
    let voice = VoiceControl()
    let coordinator: AppCoordinator
    private(set) var root: RootViewModel!
    @ObservationIgnored private let creationFactory: any CreationFlowFactory
    @ObservationIgnored private let welcomeFactory: any WelcomeFeatureFactory
    @ObservationIgnored private let welcomeStore: any WelcomePersisting
    @ObservationIgnored let desktop: any DesktopActions
    @ObservationIgnored let workspaceFactory: any WorkspaceFeatureFactory
    @ObservationIgnored private let projectFactory: any ProjectFeatureFactory
    @ObservationIgnored private let documentFactory: any DocumentFeatureFactory
    @ObservationIgnored private let trayFactory: any TrayFeatureFactory
    @ObservationIgnored let copy: (String) -> Void
    var dashboard: ProjectsHomeViewModel? { coordinator.projectsHomeCoordinator?.model }
    var pullRequests: PullRequestsViewModel? { coordinator.pullRequestsCoordinator?.model }
    var automation: AutomationViewModel? { coordinator.automationCoordinator?.model }
    var logs: LogsViewModel? { coordinator.logsCoordinator?.model }
    var settings: SettingsViewModel? { coordinator.settingsCoordinator?.model }
    let workspaceLaunch: WorkspaceLaunchViewModel
    /// What each worktree's IDE is still preparing. Fed by `ide-warmup` events, read by every
    /// session workspace.
    let ideWarmup = IDEWarmupStore()
    /// Every chat session, for the sidebar and Projects; kept by `chat-shell` and `chat-removed`.
    let chats = ChatListStore()
    /// The Macs this one paired with, and their sessions and chats (`AppViewModel+Remote`).
    let remotePeers = RemotePeersStore()
    /// The paired Macs' sessions opened here, by `remoteTerminalKey`: each keeps its connection
    /// while another screen is shown, as a session's terminal here does, until the session or its
    /// Mac goes (`pruneRemoteTerminals`).
    @ObservationIgnored var remoteTerminals: [String: RemoteTerminalModel] = [:]
    /// The sessions' agent states the sidebar last drew, and the ones last told to the backend for
    /// paired Macs (`reportSessionStates`); nil once the backend changed, so they are told again.
    @ObservationIgnored var sidebarStates: [String: RemoteSessionStatus] = [:]
    /// What of the sessions' agents was told last (`noteAgentNews`), and the Dock badge shown.
    @ObservationIgnored var agentNews = AgentNewsTracker()
    @ObservationIgnored var dockBadge = 0
    /// Each session's latest news waiting out `agentNewsSettle`: an older wait that finds the same kind of news is not its own.
    @ObservationIgnored var agentNewsSettling: [String: UUID] = [:]
    /// A session a notice was clicked for before the sessions were listed: shown once they are.
    @ObservationIgnored var pendingNotificationSession: String?
    /// Settings → Notifications' kinds, followed for the badge and told to the backend, which pushes to devices by them.
    @ObservationIgnored var notifyKindsWatch: Observing?
    @ObservationIgnored var notifyConfig: (any SettingsService)?
    @ObservationIgnored var toldNotifyConfig: [String: String]?
    /// The tabs of the sessions that have one to show a paired device, told with the states.
    @ObservationIgnored var sharedTabs: [String: [RemoteBrowserFrame.Tab]] = [:]
    @ObservationIgnored private(set) var sidebarLayout: [RemoteSessionReport.Group] = []
    @ObservationIgnored var reportedStates: RemoteSessionReport?
    @ObservationIgnored var reportingStates: Task<Void, Never>?
    /// What the backend was told is in each session's message box (`reportDrafts`).
    @ObservationIgnored var toldDrafts: [String: SharedDraft] = [:]
    @ObservationIgnored var tellingDraft: Task<Void, Never>?
    @ObservationIgnored var draftReports: Observing?
    /// This Mac on Bonjour while other Macs may connect, and what it advertises (`advertiseHost`).
    @ObservationIgnored var hostAdvertiser: (key: String, advertiser: RemoteAdvertiser)?
    /// Keeps this Mac from sleeping while other Macs may connect, when Settings → Remote says so.
    @ObservationIgnored let remoteKeepAwake = RemoteKeepAwake()
    /// What lets paired devices on other networks find this Mac (`meetDevices`); nil in a build with no iCloud.
    @ObservationIgnored lazy var remoteMeeting: RemoteMeeting? = RemoteCloud.container.map {
        let cloud = CloudRendezvous(container: $0)
        return RemoteMeeting(store: cloud, news: cloud, canInvite: RemoteCloud.invites)
    }
    /// This Mac's listener as last read, for `meetDevices` when only the setting changed.
    @ObservationIgnored var hostStatus: RemoteStatus?
    @ObservationIgnored var allowingTunnels: Task<Void, Never>?
    /// The invitations whose device the person is being asked about.
    @ObservationIgnored var askingGuests: Set<String> = []
    /// The chat backend while connected; a chat looks it up for each request.
    @ObservationIgnored private(set) var chatService: (any ChatServing)?
    @ObservationIgnored let chatFactory: any ChatFeatureFactory
    /// What shows each terminal's prompts, by the terminal: the chat view over it. Over the
    /// terminal itself nothing watches, and the CLI asks in its own prompt there.
    @ObservationIgnored private var permissionWatchers: [String: PermissionWatcher] = [:]
    /// The requests each watched terminal is waiting on, oldest first: an agent can ask again
    /// before the first is answered, and each must be shown in turn, not dropped.
    @ObservationIgnored private var offeredPermissions: [String: [AgentPermissionPrompt]] = [:]
    /// Those the backend was told nothing here shows: they wait for a phone alone.
    @ObservationIgnored private var leftPermissions: Set<String> = []
    /// Opens the Settings window. The app delegate, which owns it, installs this.
    @ObservationIgnored var openSettingsWindow: (() -> Void)?
    @ObservationIgnored var showMainWindow: (() -> Void)?
    /// Seconds between reads of a screen someone keeps looking at: the backend's poll interval.
    @ObservationIgnored public private(set) var refreshInterval: TimeInterval = 60
    @ObservationIgnored let platformFactory: any AppPlatformFactory
    @ObservationIgnored private let terminalControl: any TerminalRuntimeControlling
    public private(set) var projects: [Project] = [] {
        didSet {
            guard oldValue != projects else { return }
            automation?.updateProjects(projects)
            pullRequests?.updateProjects(projects)
            dashboard?.boardProjectIDs = Set(projects.filter(\.showsBoard).map(\.id))
            dashboard?.projectSymbols = Dictionary(projects.map { ($0.id, $0.symbol) }, uniquingKeysWith: { first, _ in first })
            // Only while it shows: arriving there builds the picked project's composer.
            if selection == .newSession { coordinator.newSession?.update(projects: projects) }
        }
    }
    /// The sidebar's dragged order for projects and sessions; see `SidebarOrder`.
    private(set) var sidebarOrder: SidebarOrder { didSet { if oldValue != sidebarOrder { orderStore.save(sidebarOrder) } } }
    @ObservationIgnored private let orderStore: any SidebarOrderPersisting
    public private(set) var connection = "Connecting" { didSet { if oldValue != connection { updateWorkspaceReviewState() } } }
    public private(set) var error: String?
    public private(set) var lastUpdate: Date?
    public private(set) var backendAddress = ""
    private(set) var sessions: [WorkspaceSession] = [] {
        didSet {
            guard oldValue != sessions else { return }
            // A session removed before its agent launched takes what it was to launch with.
            for id in Set(oldValue.map(\.id)).subtracting(sessions.map(\.id)) {
                launchPrompts[id] = nil; launchChoices[id] = nil
                AccountProvider.inherit(from: nil, to: id)
            }
            updateWorkspaceReviewState()
            let byProject = Dictionary(grouping: sessions, by: \.projectId)
            for (id, model) in projectModels { model.updateSessions(byProject[id] ?? []) }
        }
    }
    var selection: SidebarDestination { coordinator.selection }
    private(set) var terminals: [String: TerminalSession] = [:] {
        didSet { updateWorkspaceTerminalState(); unseenTerminals.keep(terminals) }
    }
    /// Sessions a paired Mac started here, running with no screen of this Mac showing them.
    @ObservationIgnored let unseenTerminals = UnseenTerminals()
    @ObservationIgnored private var startingUnseen: [String: Task<Void, Error>] = [:]
    /// Paired Macs' sessions made from here and opened before their Mac lists them (`peer/session`):
    /// a list read before they were made does not send the screen away.
    @ObservationIgnored var awaitingListing: [String: Date] = [:]
    /// Why a paired Mac's session could not be started there, for its next screen to say.
    @ObservationIgnored var remoteStartErrors: [String: String] = [:]
    /// Each paired Mac's sessions as last pruned for (`pruneRemoteChoices`).
    @ObservationIgnored var prunedRemoteSessions: [String: Set<String>] = [:]
    var projectModels: [String: ProjectPageViewModel] { coordinator.projectModels }
    private(set) var changingSessions: Set<String> = []
    /// Sessions being moved to another agent (`continueSession`): they have no terminal until they
    /// have moved, and one made meanwhile would start the agent that is leaving.
    @ObservationIgnored private var continuingSessions: Set<String> = []
    /// Pane Terminal tabs' shells being ended, by key.
    private var survivingShells: Set<String> = []
    @ObservationIgnored private var closingShells: [String: Task<Void, Never>] = [:]
    /// First prompts for sessions the project composer created, by session id, until their agent launches.
    @ObservationIgnored private var launchPrompts: [String: String] = [:]
    /// The model and effort Start chose for a session's agent, by session id, until it launches.
    @ObservationIgnored private var launchChoices: [String: AgentLaunchChoice] = [:]
    /// Sessions a fork is being made of, so a second request waits for the first.
    @ObservationIgnored private var forkingSessions: Set<String> = []
    private(set) var buildModels: [String: BuildWorkspaceViewModel] = [:]
    /// Each session context's Simulator pane, by context id.
    private(set) var simulatorModels: [String: DevicePageModel] = [:]
    private(set) var historyModels: [String: GitHistoryViewModel] = [:]
    private(set) var diffModels: [String: DiffViewModel] = [:]
    /// The contexts whose changes were asked for, the last first: past `mostChanges` the others' diff and history go, made
    /// again when their session asks for them.
    @ObservationIgnored private var changesAsked: [String] = []
    static let mostChanges = 8
    /// New Task is on screen because a project row's New Task opened it (`newTask(in:)`).
    private var composingFromProject = false
    /// Observed, not ignored: `isRemoving(_:)` is read from a view body, so a lock taken or
    /// released has to invalidate it.
    private var removalLocks: [UUID: Set<String>] = [:]
    /// The sidebar's rows, and each session's project, as they were before a removal stopped its terminals, which moves
    /// rows where the list goes by who is at work.
    @ObservationIgnored private var removalRows: [UUID: (entries: [SidebarEntry], projects: [SidebarDestination: String])] = [:]
    @ObservationIgnored private let backendRuntime: any BackendRuntimeServing
    @ObservationIgnored private let backendFactory: any BackendFeatureFactory
    @ObservationIgnored private(set) var api: APIClient?
    @ObservationIgnored private var shutdownTask: Task<Void, Never>?
    @ObservationIgnored private var relaunching: Task<Void, Never>?
    @ObservationIgnored private var startGeneration = UUID()
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    private enum Inventory: Hashable { case projects, sessions }
    @ObservationIgnored private var refreshPending: Set<Inventory> = []
    @ObservationIgnored private var inventoryGenerations: [Inventory: UUID] = [:]
    @ObservationIgnored private var eventRefreshTask: Task<Void, Never>?
    /// Keeps the session usage fresh for the menu-bar item, which is always on screen.
    @ObservationIgnored private var usageWatch: Task<Void, Never>?
    @ObservationIgnored private var pendingRefreshEvents: [ServerEvent] = []
    @ObservationIgnored private var started = false
    // Keep navigation visible on the first frame, before the async inventory load.
    /// The rows' second lines (`AppViewModel+Previews`), by `SidebarEntry.previewKey`.
    var sidebarPreviews: [String: SidebarPreview] = [:]
    /// The last thing said in each session and chat, by the same key.
    var latestSaid: [String: SidebarPreview] = [:]
    @ObservationIgnored var latestWanted: (sessions: Set<String>, chats: Set<String>) = ([], [])
    @ObservationIgnored var latestTask: Task<Void, Never>?
    @ObservationIgnored var workingTask: Task<Void, Never>?
    /// Where Active First has each row.
    @ObservationIgnored private var sidebarPlaces = SidebarPlaces()
    /// Lists the rows again when one that went idle is due to move.
    @ObservationIgnored private var sidebarMove: Task<Void, Never>?
    private(set) var sidebarEntries = SidebarEntry.make(projects: [], sessions: [])
    /// Every session in sidebar order, folded sections' included: what ⌘1–9, ⌘0 and ⌘[ ] count,
    /// so folding a section never renumbers the rest. A folded project's sessions were always counted.
    private(set) var sidebarSessions: [String] = []
    /// The selection whose row `revealSelection` has last made sure of.
    @ObservationIgnored private var revealedSelection: SidebarDestination?
    /// The last load's rows with no section folded, which `revealSelection` looks a row up in.
    @ObservationIgnored private(set) var unfoldedEntries: [SidebarEntry] = []
    @ObservationIgnored private var sidebarLoadTask: Task<Void, Never>?
    @ObservationIgnored private var sidebarLoadPending = false
    @ObservationIgnored private var sidebarNeedsLoad = true

    public convenience init() { self.init(creationFactory: NativeCreationFlowFactory(), welcomeStore: UserDefaultsWelcomeStore()) }

    init(creationFactory: any CreationFlowFactory, desktop: any DesktopActions = NativeDesktopActions(),
         backendRuntime: any BackendRuntimeServing = BackendRuntime(),
         backendFactory: any BackendFeatureFactory = NativeBackendFeatureFactory(),
         shellFactory: any ShellFeatureFactory = NativeShellFeatureFactory(),
         platformFactory: any AppPlatformFactory = NativeAppPlatformFactory(),
         workspaceFactory: any WorkspaceFeatureFactory = NativeWorkspaceFeatureFactory(),
         rootFactory: any RootFeatureFactory = NativeRootFeatureFactory(),
         projectsHomeFactory: any ProjectsHomeFeatureFactory = NativeProjectsHomeFeatureFactory(),
         logsFactory: any LogsFeatureFactory = NativeLogsFeatureFactory(),
         settingsFactory: (any SettingsFeatureFactory)? = nil,
         welcomeFactory: (any WelcomeFeatureFactory)? = nil,
         welcomeStore: any WelcomePersisting = TransientWelcomeStore(),
         documentFactory: any DocumentFeatureFactory = NativeDocumentFeatureFactory(),
         documentClosePresenter: any EditorClosePresenting = NativeEditorClosePresenter(),
         browserDialogPresenter: any BrowserDialogPresenting = NativeBrowserDialogPresenter(),
         trayFactory: any TrayFeatureFactory = NativeTrayFeatureFactory(),
         notificationFactory: any NotificationFeatureFactory = NativeNotificationFeatureFactory(),
         selectionStore: any SidebarSelectionPersisting = UserDefaultsSidebarSelectionStore(),
         orderStore: any SidebarOrderPersisting = UserDefaultsSidebarOrderStore(),
         router: any DeepLinkRouting = CascadeRouter(),
         projectFactory: (any ProjectFeatureFactory)? = nil,
         chatFactory: any ChatFeatureFactory = NativeChatFeatureFactory(),
         copy: @escaping (String) -> Void = { NativeClipboard.copy($0) }) {
        self.chatFactory = chatFactory
        self.creationFactory = creationFactory
        self.welcomeFactory = welcomeFactory ?? NativeWelcomeFeatureFactory(desktop: desktop, copy: copy)
        self.welcomeStore = welcomeStore
        self.orderStore = orderStore
        self.sidebarOrder = orderStore.load()
        self.backendRuntime = backendRuntime
        self.backendFactory = backendFactory
        self.platformFactory = platformFactory
        let terminalControl = platformFactory.terminalControl()
        self.terminalControl = terminalControl
        self.workspaceLaunch = platformFactory.workspaceLauncher()
        self.shellFactory = shellFactory
        let shell = shellFactory.shell(notifications: notificationFactory.notifications())
        self.shell = shell
        self.shellCoordinator = shellFactory.coordinator(model: shell)
        self.desktop = desktop
        self.workspaceFactory = workspaceFactory
        self.documentFactory = documentFactory
        self.trayFactory = trayFactory
        self.copy = copy
        self.projectFactory = projectFactory ?? NativeProjectFeatureFactory(creation: creationFactory)
        let documentCloser = EditorCloseCoordinator(factory: documentFactory, presenter: documentClosePresenter)
        let browserDialogs = BrowserDialogCoordinator(presenter: browserDialogPresenter)
        viewer = platformFactory.viewer(dialogs: browserDialogs, documents: documentFactory, close: documentCloser)
        coordinator = AppCoordinator(factory: creationFactory, selectionStore: selectionStore, workspaceFactory: workspaceFactory, router: router,
            documentCloseCoordinator: documentCloser, browserDialogCoordinator: browserDialogs,
            fileOpenCoordinator: viewer.fileOpenCoordinator,
            canOpenExternalRoute: {
                NSApplication.shared.modalWindow == nil && !NSApplication.shared.windows.contains { $0.attachedSheet != nil }
            })
        coordinator.hasDocumentPresentation = { [weak self] in
            self?.diffModels.values.contains { $0.coordinator.isPresenting } == true
        }
        coordinator.appearance = shell.appearance
        coordinator.presentSettingsWindow = { [weak self] in self?.presentSettings() }
        shell.documentStyleChanged = { [weak self] in
            guard let self else { return }
            coordinator.appearance = shell.appearance
            updateWorkspaceDocumentState()
        }
        shell.terminalStyleChanged = { [weak self] in self?.updateWorkspaceTerminalState(); self?.restyleRemoteTerminals() }
        _ = coordinator.makeProjectsHome(factory: projectsHomeFactory, pageActions: platformFactory.pageActions(open: { [weak self] request in
            guard let self else { throw BackendError.operation(String(localized: "The workspace has closed.")) }
            try await self.openPage(request)
        }, session: { [weak self] request in self?.pageSessionMark(request) }), shell: shell)
        coordinator.makePullRequests(factory: NativePullRequestsFeatureFactory(), runtime: self)
        _ = coordinator.makeAutomation(factory: NativeAutomationFeatureFactory())
        _ = coordinator.makeNewSession(factory: NativeNewSessionFeatureFactory(), runtime: self)
        // Activity lives in the Settings window: what a row opened is in the main window, so it comes up.
        _ = coordinator.makeLogs(factory: logsFactory, pageActions: platformFactory.pageActions(open: { [weak self] request in
            guard let self else { throw BackendError.operation(String(localized: "The workspace has closed.")) }
            try await self.openPage(request)
            self.showMainWindow?()
        }), copy: copy)
        dashboard?.snapshotChanged = { [weak self] in self?.cachedResolverPullRequests = nil; self?.updateWorkspaceReviewState() }
        _ = coordinator.makeSettings(factory: settingsFactory ?? NativeSettingsFeatureFactory(desktop: desktop, copy: copy), shell: shell, runtime: self)
        viewer.shellRuns = { [weak self] in self?.survivingShells.contains(Self.shellKey($1, contextID: $0)) == true }
        shell.accounts = settings?.clis.accountUsage ?? [:]
        viewer.prepareContext = { [weak self] context in
            guard let self else { return }
            context.configureWorkspace(factory: workspaceFactory, service: self)
            context.toolClosed = { [weak self, weak context] tab in
                if let context, tab.tool == .terminal { self?.closeWorkspaceShell(tab, in: context) }
            }
            if let model = context.workspaceViewModel {
                model.accountUsage = shell.accounts
                coordinator.bindWorkspace(model, context: context, runtime: self)
            }
        }
        coordinator.chatRuntime = self
        chats.onLoad = { [weak self] in self?.chatsLoaded() }
        root = coordinator.makeRoot(factory: rootFactory, runtime: self, shell: shell, viewer: viewer)
        voice.host = self
        root.voice = voice
        coordinator.installNotifications(shell.notifications, runtime: self)
        scheduleSidebarLoad()
        followDashboardSessions()
        followSidebarPreviews()
        followDashboardChats()
        followSelectionForReveal()
    }

    private func scheduleSidebarLoad() {
        sidebarLoadPending = true
        guard sidebarLoadTask == nil else { return }
        sidebarLoadTask = Task { [weak self] in
            guard let self else { return }
            while sidebarLoadPending {
                sidebarLoadPending = false
                await loadSidebar()
            }
            sidebarLoadTask = nil
        }
    }

    /// Store the display snapshot after loading inventory or a live dependency changes.
    /// Tracking includes nested terminal and browser state, so those updates
    /// schedule a load even when no backend inventory request is needed.
    private func loadSidebar() async {
        guard sidebarNeedsLoad else { return }
        sidebarNeedsLoad = false
        // Seen only while the window is in front: a turn that ends behind another app is news (`attend` sees it on return).
        if shell.notifications.isMainWindowInFront() { acknowledgeShownSession() }
        let entries = withObservationTracking {
            makeSidebarEntries()
        } onChange: { [weak self] in
            // Every source is MainActor-owned. Mark dirty synchronously so an inventory
            // load can flush the new rows before validating selection. Re-arm only after
            // an actual change, keeping one observation even across unchanged refreshes.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.sidebarNeedsLoad = true
                self.scheduleSidebarLoad()
            }
        }
        if sidebarEntries != entries { sidebarEntries = entries }
        awaitSidebarMove()
        var unfolded = sidebarOrder
        unfolded.hiddenSections = []
        let order = sidebarOrder.hiddenSections.isEmpty ? entries : makeSidebarEntries(order: unfolded)
        let sessionOrder = order.flatMap(\.descendants).compactMap(\.sessionID)
        if sidebarSessions != sessionOrder { sidebarSessions = sessionOrder }
        unfoldedEntries = order
        sidebarLayout = order.compactMap(\.remoteGroup)
        revealSelection()
        reportSessionStates()
    }

    /// Nothing changes when a row has been idle long enough to move, so it is waited for.
    private func awaitSidebarMove() {
        sidebarMove?.cancel()
        sidebarMove = nil
        let now = Date()
        guard sidebarOrder.list.sort == .priority, let next = sidebarPlaces.nextMove(after: now) else { return }
        sidebarMove = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(next.timeIntervalSince(now))) } catch { return }
            guard let self else { return }
            sidebarNeedsLoad = true
            scheduleSidebarLoad()
        }
    }

    /// Projects' lanes follow the sessions and their terminals, the agents' calls too: in a loop of
    /// their own, so a tool call does not rebuild the sidebar. A change re-reads on the next turn,
    /// once however many changes it brought.
    private func followDashboardSessions() {
        let value = withObservationTracking { makeDashboardSessions() } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followDashboardSessions() }
        }
        if let dashboard, dashboard.sessions != value { dashboard.sessions = value }
    }

    /// Projects' chat rows follow the chat list, in a loop of their own as the sessions' is.
    /// A selection changes without the sidebar loading again, so its folded section is opened from here,
    /// and from each load for a row that was not listed yet.
    private func followSelectionForReveal() {
        withObservationTracking { _ = sidebarSelection } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.revealSelection()
                self?.followSelectionForReveal()
            }
        }
    }

    private func followDashboardChats() {
        let chats = withObservationTracking { makeDashboardChats() } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followDashboardChats() }
        }
        if let dashboard, dashboard.chats != chats { dashboard.chats = chats }
    }

    private func makeDashboardChats() -> [DashboardChat] {
        chats.visible(excludingWorktrees: sessionChatWorktrees).map { DashboardChat(id: $0.id, projectID: $0.projectId, title: $0.label, cli: $0.cli,
                                            working: $0.working, needsInput: $0.needsInput) }
    }

    /// Every session as Projects shows it: its agent's state as the sidebar's dot tells it, and the
    /// agent's latest call as its hooks reported it. Nothing here asks the backend.
    private func makeDashboardSessions() -> [DashboardSession] {
        sessions.map { session in
            let terminal = terminals["task:\(session.id)"]
            let turns = terminal?.agentTurns
            let live = terminal?.isLive ?? false
            let state: DashboardSession.State =
                turns?.needsInput == true ? .needsYou
                : terminal?.agentBusy == true ? .working
                : turns?.finishedUnseen == true ? .finished
                : live ? .idle : .stopped
            // The current conversation's: after /clear or /resume, not the last one's.
            let call = turns.flatMap { $0.tools.heard(in: $0.sessionID).last }.map {
                DashboardSession.Call(kind: $0.kind, label: $0.label, started: $0.started, ended: $0.ended)
            }
            return DashboardSession(id: session.id, projectID: session.projectId, title: session.label, branch: session.branch,
                                    ticket: session.jiraKey, cli: turns?.cli ?? session.cli, state: state, call: call,
                                    // Only while the hooks say an agent runs: the start time outlives an agent quit to its shell.
                                    agentStarted: live && turns?.cli != nil ? terminal?.agentStartedAt : nil, live: live)
        }
    }

    /// Opens the folded section a newly selected row is in (a session just made, a deep link), so the
    /// selection is never out of sight. Only once per selection: folding the section the selected
    /// row is in keeps it folded.
    private func revealSelection() {
        let selected = sidebarSelection
        guard selected != revealedSelection else { return }
        var heading: String?
        for entry in unfoldedEntries {
            if entry.isHeading { heading = entry.disclosure == nil ? nil : entry.id; continue }
            guard entry.descendants.contains(where: { $0.destination == selected }) else { continue }
            // Wait for the row: a session just made is listed a load later.
            revealedSelection = selected
            if let heading, sidebarOrder.hiddenSections.contains(heading) { sidebarOrder.hiddenSections.remove(heading) }
            return
        }
    }

    /// The sidebar's rows; with `order`, as that order would show them.
    private func makeSidebarEntries(order: SidebarOrder? = nil) -> [SidebarEntry] {
        // Per-session agent state for the row's dot: live while its terminal is attached, busy
        // between the CLI's turn hooks, done once a turn ends until the session is shown
        // (`acknowledgeShownSession`).
        var status: [String: SidebarSessionStatus] = [:]
        var states: [String: RemoteSessionStatus] = [:]
        for session in sessions {
            let terminal = terminals["task:\(session.id)"]
            let turns = terminal?.agentTurns
            let state = SidebarSessionStatus(
                live: terminal?.isLive ?? false, busy: terminal?.agentBusy == true,
                needsInput: turns?.needsInput == true, done: turns?.finishedUnseen == true,
                cli: turns?.cli ?? session.cli, since: turns?.workingSince)
            status[session.id] = state
            // For paired Macs: the row's state, and what their Chat mode reads the session by.
            states[session.id] = RemoteSessionStatus(
                live: state.live, busy: state.busy, needsInput: state.needsInput, done: state.done,
                completionID: turns?.completionID, completionStartedAt: turns?.completionStartedAt?.timeIntervalSince1970,
                asking: turns?.mayBeAsking == true,
                idle: turns?.idle == true, cli: state.cli,
                conversation: [turns?.sessionID, session.sessionId].compactMap { $0 }.first { !$0.isEmpty },
                runID: terminal?.termID, since: state.since?.timeIntervalSince1970)
        }
        sidebarStates = states
        noteAgentNews()
        let order = order ?? sidebarOrder, talks = chats.visible(excludingWorktrees: sessionChatWorktrees)
        // Read only where the list goes by it: what an agent says as it works need not list the sidebar again.
        var activity: [String: Date] = [:]
        if order.list.readsActivity {
            activity = latestSaid.compactMapValues(\.at)
            for session in sessions {
                guard let heard = terminals["task:\(session.id)"]?.agentTurns.heardAt else { continue }
                activity["session:\(session.id)", default: heard] = max(heard, activity["session:\(session.id)"] ?? heard)
            }
        }
        let remote = remoteSections()
        sidebarPlaces.note(status: status, chats: talks, remote: remote, activity: activity, now: Date())
        return SidebarEntry.make(projects: projects, sessions: sessions, status: status, order: order, chats: talks,
                                 remote: remote, pullRequests: dashboard?.prs.listed(pullRequests?.filter ?? .everything) ?? 0,
                                 activity: activity, places: sidebarPlaces, kept: order.leavesOut ? sidebarSelection : nil)
    }
    var activeTerminalKey: String? {
        switch selection {
        case .terminal: "scratch"
        case .session(let id): "task:\(id)"
        default: nil
        }
    }
    var terminal: TerminalSession? { activeTerminalKey.flatMap { terminals[$0] } }
    public var hasActivePage: Bool { viewer.active?.activeID != nil }
    var activeHistory: GitHistoryViewModel? {
        guard let context = viewer.active, context.pane == .diff, context.reviewSection == .history else { return nil }
        return historyModels[context.id]
    }
    var sessionOperations: (any SessionServing)? { api.map { backendFactory.sessions(api: $0) } }

    func showChanges(for session: WorkspaceSession, context: WorkspaceContext) {
        if context.pane == .diff { context.showPages(); return }
        prepareChanges(for: session, context: context)
        if diffModels[context.id] != nil { context.setPane(.diff) }
    }

    /// Here rather than beside the other `WorkspaceServing` members because `api` is private.
    func agentCatalog(cli: String) async -> AgentCatalog? {
        await api?.agentCatalog(cli: cli)
    }

    func agentStatus(cli: String, worktree: String, task: String) async -> AgentStatus? {
        guard let api else { return nil }
        let value: AgentStatus?? = try? await api.get(APIClient.query(Routes.AGENT_STATUS, ["cli": cli, "worktree": worktree, "task": task]))
        return value ?? nil
    }

    func agentTranscript(cli: String, worktree: String, since: String?, conversation: String?) async throws -> AgentTranscript {
        guard let api else { throw BackendError.operation(String(localized: "Connect to the backend to read the conversation.")) }
        var query = ["cli": cli, "worktree": worktree]
        if let since { query["since"] = since }
        if let conversation { query["session"] = conversation }
        return try await api.get(APIClient.query(Routes.AGENT_TRANSCRIPT, query))
    }

    func sessionChat(_ session: String, since: String?, older: Bool) async throws -> JSONValue {
        guard let api else { throw BackendError.operation(String(localized: "Connect to the backend to read the conversation.")) }
        var params = ["task": session, "older": older ? "true" : "false"]
        params["since"] = since
        return try await api.get(APIClient.query(Routes.SESSION_CHAT, params))
    }

    func sessionStep(_ session: String, step: String) async throws -> JSONValue {
        guard let api else { throw BackendError.operation(String(localized: "Connect to the backend to read the conversation.")) }
        return try await api.get(APIClient.query(Routes.SESSION_STEP, ["task": session, "step": step]))
    }

    func agentCommands(cli: String, worktree: String) async -> [AgentCommand] {
        struct Listed: Decodable { let commands: [AgentCommand] }
        guard let api else { return [] }
        let listed: Listed? = try? await api.get(APIClient.query(Routes.AGENT_COMMANDS, ["cli": cli, "worktree": worktree]))
        return listed?.commands ?? []
    }

    /// The watcher takes the terminal's prompts over from whichever had them, which shows none now.
    func watchPermissions(runID: String, _ watcher: PermissionWatcher) {
        if let old = permissionWatchers[runID], old.id != watcher.id { old.show(nil) }
        permissionWatchers[runID] = watcher
        watcher.show(offeredPermissions[runID]?.first)
        for prompt in offeredPermissions[runID] ?? [] where leftPermissions.remove(prompt.id) != nil {
            Task { [weak self] in try? await self?.api?.answerPermission(id: prompt.id, decision: "shown") }
        }
    }

    /// The watcher left the screen. A chat view can hand over to another as one replaces the
    /// other, in no set order, so a watcher that has already been replaced changes nothing, and the
    /// requests wait a moment for the next. With none by then they go back to the
    /// terminal, which would otherwise show nothing while their hooks wait — all but those whose
    /// terminal shows its own prompt meanwhile (Claude's): they stay, for the next view to show,
    /// until the terminal is answered or the hook gives up.
    func unwatchPermissions(runID: String, watcher: UUID) {
        guard permissionWatchers[runID]?.id == watcher else { return }
        permissionWatchers[runID] = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.permissionHandover)
            guard let self, permissionWatchers[runID] == nil else { return }
            for prompt in Self.unshown(offeredPermissions[runID] ?? []).passed { leave(prompt.id) }
        }
    }
    static let permissionHandover: Duration = .milliseconds(500)

    /// Requests no view shows: those kept for the next view (their terminal shows its own prompt
    /// meanwhile), and those to go back to the terminal, which shows nothing while their hook waits.
    nonisolated static func unshown(_ prompts: [AgentPermissionPrompt]) -> (kept: [AgentPermissionPrompt], passed: [AgentPermissionPrompt]) {
        (prompts.filter(\.terminalAsks), prompts.filter { !$0.terminalAsks })
    }

    func answerPermission(_ id: String, decision: String) async throws {
        guard let api else { throw BackendError.operation(String(localized: "Connect to the backend to answer the agent.")) }
        withdrawPermission(id)
        try await api.answerPermission(id: id, decision: decision)
    }

    func answerPermission(_ id: String, reply: AgentPromptReply) async throws {
        guard let api else { throw BackendError.operation(String(localized: "Connect to the backend to answer the agent.")) }
        withdrawPermission(id)
        try await api.answerPermission(id: id, reply: reply)
    }

    private func pass(_ id: String) { Task { try? await answerPermission(id, decision: "pass") } }
    /// Nothing here shows it: it goes to the terminal, or waits for the phone that shows it. The backend says how it ends.
    private func leave(_ id: String) {
        leftPermissions.insert(id)
        Task { [weak self] in try? await self?.api?.answerPermission(id: id, decision: "unshown") }
    }

    func chatFolderRead(_ method: String, params: JSONValue) async throws -> JSONValue {
        guard ChatFileAccess.folderMethods.contains(method) else { throw TranscriptChatModel.unavailable }
        guard let chatService else { throw ChatRPCError(message: String(localized: "Not connected to the backend.")) }
        return try await chatService.rpc(method, params: params)
    }

    /// Takes a request off its terminal's queue and shows the next one; whether it was queued.
    @discardableResult private func withdrawPermission(_ id: String) -> Bool {
        leftPermissions.remove(id)
        guard let runID = offeredPermissions.first(where: { $0.value.contains { $0.id == id } })?.key else { return false }
        offeredPermissions[runID]?.removeAll { $0.id == id }
        if offeredPermissions[runID]?.isEmpty == true { offeredPermissions[runID] = nil }
        permissionWatchers[runID]?.show(offeredPermissions[runID]?.first)
        return true
    }

    private func receivePermission(_ event: ServerEvent) {
        guard let id = event.id, let runID = event.runId else { return }
        if event.type == "agent-permission-done" {
            // A request the chat was holding now waits in the terminal it covers: show that.
            if withdrawPermission(id), event.outcome == "terminal" { permissionWatchers[runID]?.movedToTerminal() }
            return
        }
        guard let details = event.request else { pass(id); return }
        let prompt = AgentPermissionPrompt(id: id, details: details)
        if offeredPermissions[runID]?.contains(where: { $0.id == id }) != true { offeredPermissions[runID, default: []].append(prompt) }
        // Nothing shows it now: the terminal asks, and a request it shows beside the hook waits
        // for a view that will.
        guard let watcher = permissionWatchers[runID] else {
            if Self.unshown([prompt]).kept.isEmpty { leave(id) }
            return
        }
        watcher.show(offeredPermissions[runID]?.first)
    }

    func prepareChanges(for session: WorkspaceSession, context: WorkspaceContext) {
        defer { context.workspaceViewModel?.documentStateChanged() }
        defer { keepChanges(of: context.id) }
        if context.reviewSection == .history, let api {
            let base = dashboard?.prs.projects.flatMap(\.prs).first(where: { $0.url == session.url })?.baseRefName
            if let history = historyModels[context.id] { if let base { history.updateBase(base) } }
            else {
                historyModels[context.id] = documentFactory.history(worktree: session.worktree, baseURL: api.baseURL, base: base ?? "",
                    service: backendFactory.history(api: api), copy: copy)
            }
        }
        if diffModels[context.id] == nil {
            guard let api else { context.error = String(localized: "Connect to the backend to load changes."); return }
            diffModels[context.id] = documentFactory.diff(worktree: session.worktree, baseURL: api.baseURL,
                                                   service: backendFactory.diff(api: api), actionsService: backendFactory.changes(api: api), openFile: { [weak context] location in
                context?.openFile(location.path, line: location.line, column: location.column)
            })
            diffModels[context.id]?.coordinator.canPresent = { [weak self, weak context] in
                guard let self, let context else { return false }
                return viewer.active === context && coordinator.canPresent
            }
            diffModels[context.id]?.coordinator.presentationEnded = { [weak coordinator] in coordinator?.schedulePendingDeepLink() }
        }
    }

    /// Keeps the diff and history of the contexts that asked for them last. One on screen, streamed to a paired device, in a
    /// Git operation or with a sheet up keeps its own whatever its place.
    func keepChanges(of id: String) {
        changesAsked.removeAll { $0 == id }
        changesAsked.insert(id, at: 0)
        changesAsked.removeAll { diffModels[$0] == nil && historyModels[$0] == nil && $0 != id }
        for old in changesAsked.dropFirst(Self.mostChanges) {
            let context = viewer.contexts[old]
            if viewer.active?.id == old || context?.remotePanel?.tab == WorkspaceTool.changes.id { continue }
            if let diff = diffModels[old], diff.actions?.busy == true || diff.coordinator.isPresenting { continue }
            diffModels.removeValue(forKey: old)?.disconnect()
            historyModels.removeValue(forKey: old)?.hide()
            changesAsked.removeAll { $0 == old }
            context?.workspaceViewModel?.documentStateChanged()
        }
    }

    func ownsProject(_ id: String) -> Bool { projects.contains { $0.id == id } }

    func applyProjectDeletion(_ id: String, model: ProjectPageViewModel) {
        projects.removeAll { $0.id == id }
        sidebarOrder = sidebarOrder.removing(project: id)
        retireProject(model)
        refresh()
    }

    /// Each of the project's sessions is removed as Remove does, worktree and all, while the project
    /// is still there to find its worktrees. The first that fails stops the rest, and the project stays.
    func removeProjectSessions(_ id: String) async throws {
        while let session = sessions.first(where: { $0.projectId == id }) {
            guard !changingSessions.contains(session.id), let model = removalModel(for: session, movesOn: false) else {
                throw BackendError.operation(String(localized: "A session operation is already in progress."))
            }
            await model.load()
            if let error = model.error { throw BackendError.operation(error) }
            await model.remove()
            if let error = model.error { throw BackendError.operation(error) }
            guard model.completed else { throw CancellationError() }
        }
    }

    private func retireProject(_ model: ProjectPageViewModel) {
        model.retire()
    }

    /// A new project: New Task on it, where its first session starts, or its Settings while it has no folder.
    private func savedProject(_ project: Project) {
        applyProjectSave(project, source: .configuration)
        openStart(in: project.id)
    }

    func applyProjectSave(_ project: Project, source: ProjectSaveSource) {
        if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index] = project }
        else { projects.append(project) }
        projectModels[project.id]?.update(project)
        for session in sessions where source == .configuration && session.projectId == project.id {
            buildModels.removeValue(forKey: "task:\(session.id)")?.disconnect()
        }
        refresh()
    }

    /// The project a new session is created under, from where it was asked for — Start never
    /// offers another. A PR page belongs to the project of its repository, a ticket to the project
    /// on its Jira key; failing that, the only project there is.
    func sessionProject(for destination: SidebarDestination) -> Project? {
        let local = projects.filter { !$0.workspace.isEmpty }
        switch destination {
        // A destination that names its project gets that project or none — never a stand-in.
        case .project(let id): return local.first { $0.id == id }
        case .session(let id):
            guard let session = sessions.first(where: { $0.id == id }) else { return nil }
            return local.first { $0.id == session.projectId }
        default: return local.count == 1 ? local[0] : nil
        }
    }

    /// The local project a GitHub PR or issue, or a Jira ticket page, belongs to, or nil for any other page.
    static func pageProject(_ url: String, in projects: [Project]) -> Project? {
        guard let page = SessionPage.parse(url) else { return nil }
        let local = projects.filter { !$0.workspace.isEmpty }
        if page.kind == "github" || page.kind == "issue" {
            let path = URL(string: page.url)?.path.split(separator: "/").prefix(2).joined(separator: "/").lowercased()
            return local.first { !$0.repo.isEmpty && $0.repo.lowercased() == path }
        }
        let prefix = page.key.split(separator: "-").first.map(String.init) ?? ""
        return local.first { project in
            (project.jiraProjectKey ?? "").split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).uppercased() == prefix }
        }
    }

    var canStartSession: Bool {
        connection == "Connected" && coordinator.canPresent
    }

    /// New Session: the sidebar's own page, on the selection's project when it has one. `agent` picks
    /// Start's agent; nil keeps the one it has.
    func newSession(agent: SessionAgent?) {
        guard canPerform(.newSession) else { return }
        let project = sessionProject(for: selection)?.id
        select(.newSession)
        coordinator.newSession?.start(in: project, agent: agent)
    }

    /// Every session starts on New Task: this opens it on `projectID`, filled in. `jiraKey` is the
    /// ticket a pull request link references, for the session created from it. A project with no
    /// folder has nowhere to start one, so its Settings open instead.
    /// True when New Task opened on the project; false when it could not, or its Settings opened instead.
    @discardableResult
    func openStart(in projectID: String, text: String? = nil, jiraKey: String? = nil, agent: SessionAgent? = nil) -> Bool {
        guard coordinator.canPresent, let project = projects.first(where: { $0.id == projectID }) else { return false }
        guard !project.workspace.isEmpty else {
            openProjectSettings(projectID)
            projectModels[projectID]?.editor.explainMissingFolder()
            return false
        }
        select(.newSession)
        guard let newSession = coordinator.newSession else { return false }
        newSession.start(in: projectID, text: text, jiraKey: jiraKey, agent: agent)
        return true
    }

    /// A project row's hover pencil: New Task on that project, shown in the sidebar as that
    /// project's row rather than New Task's.
    func newTask(in projectID: String) {
        if openStart(in: projectID) { composingFromProject = true }
    }

    /// The sidebar's New Chat: New Task, switched to its Chat side.
    func newChat() {
        guard coordinator.canPresent else { return }
        select(.newSession)
        coordinator.newSession?.setMode(.chat)
    }

    /// The row the sidebar shows selected: the selection itself, except New Task opened from a
    /// project's row, which shows the project its form is on while that project is listed.
    var sidebarSelection: SidebarDestination {
        if selection == .newSession, composingFromProject, let id = coordinator.newSession?.projectID,
           projects.contains(where: { $0.id == id }) { return .project(id) }
        return selection
    }

    func newSessionComposer(for projectID: String) -> ProjectComposerModel? { prepareProjectModel(projectID)?.composer }
    /// New Project from New Task's project chip. From the Chat side's, the chat starts in it, and the
    /// Project side keeps its own project; a project made with no folder opens its Settings as any does.
    func newSessionNewProject(forChat: Bool) {
        guard forChat else { perform(.newProject); return }
        presentNewProject { [weak self] project in
            guard let self else { return }
            guard !project.workspace.isEmpty else { savedProject(project); return }
            applyProjectSave(project, source: .configuration)
            select(.newSession)
            coordinator.newSession?.chooseChatProject(project.id)
        }
    }

    /// The New Project sheet, and what follows its save.
    private func presentNewProject(didSave: @escaping (Project) -> Void) {
        guard canPerform(.newProject), let api else { return }
        coordinator.presentNewProject(service: backendFactory.projects(api: api), workspaces: projects.map(\.workspace), didSave: didSave)
    }

    /// A project's name on Projects: the project's page, on its Settings.
    func openProjectSettings(_ projectID: String) {
        guard coordinator.canPresent, projects.contains(where: { $0.id == projectID }) else { return }
        select(.project(projectID))
    }

    /// A session's row or card on Projects: the session, as a click in the sidebar shows it.
    func openSession(_ id: String) {
        guard coordinator.canPresent, sessions.contains(where: { $0.id == id }) else { return }
        showSession(id)
    }

    /// The session a PR or ticket page already has: started from that page, on the ticket's key,
    /// or on the PR's head branch in its project.
    static func pageSession(for request: OpenPageRequest, sessions: [WorkspaceSession], projects: [Project],
                            pullRequests: [SessionResolver.PullRequest] = []) -> WorkspaceSession? {
        guard let page = SessionPage.parse(request.url) else { return nil }
        // Only in the row's project: two projects can track one repository.
        let projectID = pageSessionProject(for: request, in: projects)?.id
        return SessionResolver.resolve(request, page: page, projectID: projectID, sessions: sessions, pullRequests: pullRequests)
    }

    /// The open PRs the resolver ties sessions and tickets together with.
    /// Rebuilt when the dashboard snapshot changes: rows ask for their mark on every render.
    private var resolverPullRequests: [SessionResolver.PullRequest] {
        if let cached = cachedResolverPullRequests { return cached }
        let built = SessionResolver.pullRequests(dashboard?.prs.projects ?? [])
        cachedResolverPullRequests = built
        return built
    }
    @ObservationIgnored private var cachedResolverPullRequests: [SessionResolver.PullRequest]?

    /// The row's own project when it names one, else the project the page belongs to.
    static func pageSessionProject(for request: OpenPageRequest, in projects: [Project]) -> Project? {
        if let id = request.projectID { return projects.first { $0.id == id && !$0.workspace.isEmpty } }
        return pageProject(request.url, in: projects)
    }

    /// The session a page already has — its own, or one on its branch or ticket key.
    func existingSession(for request: OpenPageRequest) -> WorkspaceSession? {
        Self.pageSession(for: request, sessions: sessions, projects: projects, pullRequests: resolverPullRequests)
    }

    /// The session a list row's page already has — what its badge and menu title show.
    func pageSessionMark(_ request: OpenPageRequest) -> PageSessionMark? {
        existingSession(for: request).map(PageSessionMark.init)
    }

    /// A model preset's own shortcut, for the session on screen: nil when no preset holds it, false
    /// when its agent cannot be told now.
    func choosePreset(for shortcut: KeyShortcut) -> Bool? {
        guard coordinator.canPresent, let workspace = coordinator.activeWorkspaceModel,
              let preset = workspace.agentPresets.first(where: { $0.shortcut == shortcut }) else { return nil }
        guard workspace.canSendAgentCommand else { return false }
        workspace.choosePreset(preset)
        return true
    }
    public func canPerform(_ command: ShellCommand) -> Bool {
        switch command {
        case .newProject: connection == "Connected" && coordinator.canPresent
        // ⌘T, as `newBrowserTab`: a blank tab in the workspace on screen.
        case .newTab: coordinator.canPresent && viewer.active != nil
        case .newSession: canStartSession && projects.contains { !$0.workspace.isEmpty }
        case .back: coordinator.canPresent && viewer.active?.activePage?.controls.canGoBack == true
        case .forward: coordinator.canPresent && viewer.active?.activePage?.controls.canGoForward == true
        case .openFile: viewer.active != nil && connection == "Connected" && coordinator.canPresent
        case .saveFile: viewer.active?.activeDocument?.loaded == true && viewer.active?.activeDocument?.readOnly == false
        case .findPage: activeHistory != nil || hasActivePage
        case .zoomIn, .zoomOut, .resetZoom: coordinator.canPresent && viewer.active?.activePage?.controls.active == true
        case .nextPage, .previousPage: (viewer.active?.tabs.count ?? 0) > 1
        case .biggerFont, .smallerFont, .resetFont: fontTarget != nil || canPerform(.zoomIn) || zoomsChat
        case .reloadPage: canPerform(.zoomIn)
        case .voiceControl: true
        case .nextModel, .previousModel: coordinator.canPresent && coordinator.activeWorkspaceModel?.canCycleAgentPreset == true
        case .toggleChat: coordinator.canPresent && coordinator.activeWorkspaceModel?.canShowChat == true
        case .compactConversation, .clearConversation:
            coordinator.canPresent && coordinator.activeWorkspaceModel.map { $0.agentDriver != nil && $0.canSendAgentCommand } == true
        case .session1, .session2, .session3, .session4, .session5, .session6, .session7, .session8, .session9, .session10:
            sidebarSessions.count > command.sessionIndex ?? 0
        case .nextSession, .previousSession: !sidebarSessions.isEmpty
        case .refresh: connection == "Connected"
        case .runProject: coordinator.activeWorkspaceModel.map { $0.canRun && $0.build?.running != true } ?? false
        case .stopBuild: coordinator.canPresent && coordinator.activeWorkspaceModel?.build?.running == true
        default: true
        }
    }

    /// Clearing forgets the whole conversation, so the menu item asks first, as the toolbar's did.
    private func confirmClear(_ model: SessionWorkspaceViewModel) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Clear this conversation?")
        alert.informativeText = String(localized: "The agent forgets everything said so far. The worktree is not touched.")
        alert.addButton(withTitle: String(localized: "Clear")).hasDestructiveAction = true
        alert.addButton(withTitle: String(localized: "Cancel"))
        // On the session's window, never Settings'; while it already asks something, not again.
        let window = NSApp.windows.first { $0.windowController is MainWindowController }
        if window?.attachedSheet != nil { return }
        Task {
            let answer = if let window { await alert.beginSheetModal(for: window) } else { alert.runModal() }
            if answer == .alertFirstButtonReturn { model.clearAgent() }
        }
    }

    /// A session reached by its shortcut takes the keyboard to its agent, as one clicked in the sidebar does.
    func showSession(_ id: String) {
        select(.session(id))
        focusSession(id)
    }

    /// Search's pick of a session by what its agent said: its conversation is shown, in Chat. A screen
    /// already made switches now; one not made yet opens in Chat.
    func showSessionInChat(_ id: String) {
        SessionWorkspaceViewModel.openInChat(sessionID: id)
        // The session's screen may become the active one only after this navigation settles, and
        // one already made reads the mode only when its terminal changes: it is switched once it
        // is the one shown, for up to two seconds.
        Task { @MainActor [weak self] in
            for _ in 0..<40 {
                guard let self, case .session(id) = selection else { return }
                if let workspace = coordinator.activeWorkspaceModel, workspace.session?.id == id, workspace.canShowChat {
                    workspace.setChatShown(true)
                    workspace.focusAgent()
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// The keyboard goes to the shown session's agent — the terminal, or the chat's message field
    /// when it is in Chat — so typing goes straight to it. One reached with the sidebar's arrow keys
    /// is not focused, so the arrows keep moving through the sidebar.
    func focusSession(_ id: String) {
        guard case .session(id) = selection else { return }
        // In Chat the keyboard goes to its message field; a chat not built yet takes it on appear.
        if SessionWorkspaceViewModel.opensInChat(sessionID: id) { coordinator.activeWorkspaceModel?.focusAgent() }
        else { terminals["task:\(id)"]?.surface.requestFocus() }
    }

    /// Whether `destination` is still there to show: a project or session the inventory lists, or
    /// anything that is not sidebar-backed.
    static func inventoryLists(_ destination: SidebarDestination, projects: [Project], sessions: [WorkspaceSession]) -> Bool {
        switch destination {
        case .project(let id): projects.contains { $0.id == id }
        case .session(let id): sessions.contains { $0.id == id }
        default: !destination.isSidebarBacked
        }
    }


    public func perform(_ command: ShellCommand) {
        if [.overview, .terminal].contains(command) { coordinator.discardQueuedDeepLink() }
        if zoomChat(for: command) { return }
        // ⌘+ / ⌘− / ⌘0 zoom the web page when that is what has focus, or is all there is to zoom.
        if let zoom = pageZoom(for: command) { return perform(zoom) }
        switch command {
        case .session1, .session2, .session3, .session4, .session5, .session6, .session7, .session8, .session9, .session10:
            guard canPerform(command), let index = command.sessionIndex else { return }
            showSession(sidebarSessions[index])
        case .nextSession, .previousSession:
            // Wraps; from anything but a session, Next goes to the first and Previous to the last.
            let sessions = sidebarSessions
            guard !sessions.isEmpty else { return }
            let step = command == .nextSession ? 1 : -1
            let current: String? = if case .session(let id) = selection { id } else { nil }
            let target = current.flatMap { sessions.firstIndex(of: $0) }.map { ($0 + step + sessions.count) % sessions.count }
                ?? (step > 0 ? 0 : sessions.count - 1)
            showSession(sessions[target])
        case .nextModel, .previousModel:
            if canPerform(command) { coordinator.activeWorkspaceModel?.cycleAgentPreset(command == .nextModel ? 1 : -1) }
        case .toggleChat: if canPerform(.toggleChat) { coordinator.activeWorkspaceModel?.toggleChat() }
        case .compactConversation: if canPerform(command) { coordinator.activeWorkspaceModel?.compactAgent() }
        case .clearConversation: if canPerform(command), let model = coordinator.activeWorkspaceModel { confirmClear(model) }
        case .reloadPage: if canPerform(.reloadPage) { viewer.active?.activePage?.controls.reload() }
        case .voiceControl: voice.toggle()
        case .newProject: presentNewProject { [weak self] in self?.savedProject($0) }
        case .newSession: newSession(agent: nil)
        case .newTab: if canPerform(.newTab) { newBrowserTab() }
        case .runProject: if canPerform(.runProject) { coordinator.activeWorkspaceModel?.run() }
        case .stopBuild: if canPerform(.stopBuild), let model = coordinator.activeWorkspaceModel { Task { await model.stopBuild() } }
        case .openFile: if canPerform(.openFile), let context = viewer.active { performWorkspaceOperation(.openFile, in: context) }
        case .saveFile: if let document = viewer.active?.activeDocument { Task { await document.save() } }
        case .closePage: if let context = viewer.active, let id = context.activeID, let tab = context.tab(id) { context.closeByHand(tab) }
        case .findPage:
            if let history = activeHistory { history.find() }
            else if let document = viewer.active?.activeDocument { document.find() }
            else { viewer.active?.findVisible = true }
        case .back: viewer.active?.activePage?.controls.back()
        case .forward: viewer.active?.activePage?.controls.forward()
        case .nextPage: viewer.active?.cycle(1)
        case .previousPage: viewer.active?.cycle(-1)
        case .zoomIn: viewer.active?.activePage?.controls.zoom(0.1)
        case .zoomOut: viewer.active?.activePage?.controls.zoom(-0.1)
        case .resetZoom: viewer.active?.activePage?.controls.zoom(nil)
        case .overview: select(.overview)
        case .activity: coordinator.presentActivity()
        case .settings: presentSettings()
        case .terminal:
            if activeTerminalKey == nil { select(.terminal) }
            openTerminal()
            viewer.active?.present()
            terminal?.surface.requestFocus()
        case .refresh: refresh()
        case .biggerFont: if let kind = fontTarget { shell.setFont(kind, size: shell.font(kind).size + 1) }
        case .smallerFont: if let kind = fontTarget { shell.setFont(kind, size: shell.font(kind).size - 1) }
        case .resetFont: if let kind = fontTarget { shell.setFont(kind, size: kind.defaultSize) }
        default: break
        }
    }

    private func pageZoom(for command: ShellCommand) -> ShellCommand? {
        let zoom: ShellCommand? = switch command {
        case .biggerFont: .zoomIn
        case .smallerFont: .zoomOut
        case .resetFont: .resetZoom
        default: nil
        }
        guard let zoom, canPerform(zoom), viewer.active?.pane != .diff, fontTarget == nil || webPageFocused else { return nil }
        return zoom
    }

    /// ⌘+ / ⌘− / ⌘0 size the chat that has the keyboard, wherever it is: a Chat tab in the pane, a
    /// chat of its own, or a session in Chat. A session in Chat takes them too while its terminal
    /// would, as the terminal is under it; a browser tab beside it that has the keyboard keeps its
    /// own zoom. Every chat shares the one size (`ChatPageZoom`).
    private func zoomChat(for command: ShellCommand) -> Bool {
        let delta: Double?
        switch command {
        case .biggerFont: delta = 0.1
        case .smallerFont: delta = -0.1
        case .resetFont: delta = nil
        default: return false
        }
        if zoomsChat {
            ChatPageZoom.step(delta)
            return true
        }
        guard let workspace = coordinator.activeWorkspaceModel, workspace.chatCoversTerminal, let chat = workspace.chat else { return false }
        guard fontTarget == .term, !webPageFocused else { return false }
        chat.zoom(delta)
        return true
    }

    /// ⌘+ / ⌘− / ⌘0 size the chats: one has the keyboard, or the chat screen is on show and nothing else that zooms has it.
    private var zoomsChat: Bool {
        if ChatPageZoom.focused { return true }
        guard case .chat = selection, !coordinator.settingsFocused else { return false }
        return !webPageFocused
    }

    private var webPageFocused: Bool {
        var view = NSApp.keyWindow?.firstResponder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    /// Which font size ⌘+ / ⌘− / ⌘0 move. While a Settings tab that shows a size slider is up,
    /// the keys drive that slider so the change is visible where it was asked for.
    private var fontTarget: CodeFontKind? {
        if coordinator.settingsFocused && settings?.section == .editor { return .diff }
        if coordinator.settingsFocused && settings?.section == .terminal { return .term }
        if let context = viewer.active {
            if context.pane == .diff { return .diff }
            let hasTerminal = context.id == "scratch" || sessions.contains { "task:\($0.id)" == context.id }
            if context.activeDocument != nil && (!hasTerminal || context.pane == .term) { return .diff }
        }
        return terminal?.ready == true ? .term : nil
    }

    /// Cmd-T: a blank tab in the browser panel of the workspace on screen, as in Safari's window in
    /// front. A session panel showing something else switches to Browser first.
    func newBrowserTab() {
        guard coordinator.canPresent, let context = viewer.active else { return }
        // Over the pane's own blank page it is one more, as "+" is; with the pane shut that page is the new tab.
        if context.emptyPage == nil, context.workspaceViewModel?.showsPage == true, context.activeID == context.fillerPageID { context.fillerPageID = nil }
        // Selecting the new page shows the pages: asking for them first would open a blank tab too.
        context.openBlankPage().controls.setEditingAddress(true)
    }

    /// Reorders the Projects list: `id` lands before `before`, or last when nil. The order is
    /// the sidebar's own arrangement, kept by the app; the backend is not told.
    func moveProject(_ id: String, before: String?) {
        let shown = SidebarEntry.displayOrder(projects, dragged: sidebarOrder.projects)
        guard id != before, let moved = Self.reordered(shown, moving: id, before: before) else { return }
        sidebarOrder.projects = moved.map(\.id)
    }

    /// Reorders a project's sessions: `id` lands before its sibling `before`, or last in its
    /// project when nil. A session never leaves its project by dragging.
    func moveSession(_ id: String, before: String?) {
        guard let moved = Self.reordered(SidebarEntry.displayOrder(sessions, dragged: sidebarOrder.sessions),
                                         movingSession: id, before: before) else { return }
        sidebarOrder.sessions = moved.map(\.id)
    }
    /// Pins or unpins a project, a session or a chat, by its row (`SidebarEntry.pinKey`). How this window is
    /// arranged, like the order: neither the backend nor a paired Mac is told.
    func togglePin(_ key: String) {
        var order = sidebarOrder
        order.togglePin(key)
        // Pinned opens for what is put in it, or the row would only vanish.
        if order.pinned.contains(key) { order.hiddenSections.remove(SidebarEntry.pinnedID) }
        sidebarOrder = order
    }
    func movePinned(_ key: String, before: String?) { sidebarOrder.movePinned(key, before: before) }
    func unpin(_ keys: Set<String>) { if !keys.isDisjoint(with: sidebarOrder.pinned) { sidebarOrder.unpin(keys) } }
    /// `shown` — sessions in sidebar order — with `id` moved before `before` among its project's
    /// sessions. Nil when nothing would change or the two belong to different projects.
    static func reordered(_ shown: [WorkspaceSession], movingSession id: String, before: String?) -> [WorkspaceSession]? {
        guard id != before, let moving = shown.first(where: { $0.id == id }) else { return nil }
        if let before, shown.first(where: { $0.id == before })?.projectId != moving.projectId { return nil }
        let siblings = shown.filter { $0.projectId == moving.projectId }
        guard var queue = reordered(siblings, moving: id, before: before).map(ArraySlice.init),
              queue.map(\.id) != siblings.map(\.id) else { return nil }
        // Siblings trade places among their own slots, so other projects' sessions keep theirs.
        return shown.map { $0.projectId == moving.projectId ? queue.removeFirst() : $0 }
    }
    /// `shown` with `id` moved in front of `before`, or to the end when `before` is nil or
    /// unknown. Nil when `id` is not listed.
    static func reordered<Row: Identifiable>(_ shown: [Row], moving id: String, before: String?) -> [Row]? where Row.ID == String {
        var shown = shown
        guard let index = shown.firstIndex(where: { $0.id == id }) else { return nil }
        let moving = shown.remove(at: index)
        let target = before.flatMap { b in shown.firstIndex { $0.id == b } } ?? shown.count
        shown.insert(moving, at: target)
        return shown
    }
    /// Every PR or ticket click — a row or its Go to Session / New Session, a board card, an
    /// Activity entry, a tray review, a notice: the page's session when it has one, else its
    /// project's Start with the link (and the ticket a pull request references) filled in. No
    /// session is created here, and nothing opens outside Cascade: a page no local project claims
    /// is an error for the surface to show. A superseded click opens nothing.
    func openPage(_ request: OpenPageRequest) async throws {
        try Task.checkCancellation()
        guard safeWebURL(request.url) != nil else { throw BackendError.operation(String(localized: "Invalid page address.")) }
        if let session = existingSession(for: request) {
            select(.session(session.id)); return
        }
        guard SessionPage.parse(request.url) != nil, let project = Self.pageSessionProject(for: request, in: projects) else {
            throw BackendError.operation(String(localized: "No project with a workspace matches this page."))
        }
        guard canStartSession else { throw BackendError.operation(String(localized: "A session cannot be started right now.")) }
        openStart(in: project.id, text: request.url, jiraKey: request.jiraKeys.first)
    }

    /// A click from outside the window (the tray, a notice) that could not open: the window shows
    /// the Dashboard, where the app reports its errors, with the reason. `showWindow` is false
    /// where the caller brings the window up itself.
    func reportOutsideOpenFailure(_ error: any Error, showWindow: Bool = true) {
        guard !(error is CancellationError) else { return }
        select(.overview)
        reportRootError(error.localizedDescription)
        if showWindow { showMainWindow?() }
    }

    public func makeTray(openWindow: @escaping () -> Void, dismiss: @escaping () -> Void,
                         quit: @escaping () -> Void = {}) -> TrayCoordinator {
        coordinator.makeTray(factory: trayFactory, runtime: self, shell: shell,
                             presentation: TrayPresentation(openWindow: openWindow, dismiss: dismiss, quit: quit))
    }

    func select(_ destination: SidebarDestination) {
        coordinator.navigate(to: destination)
    }

    func activateRootDestination() {
        // Any navigation, New Task's own row included, ends a New Task opened from a project's row.
        composingFromProject = false
        showSelectedContext()
        acknowledgeShownSession()
    }
    /// The session on screen has been seen: its finished turn is no news, now or once it is left.
    /// Called on every navigation, before each sidebar load the window is in front for, and when the person comes back
    /// (`attend`), so the rows never read the selection.
    private func acknowledgeShownSession() {
        guard case .session(let id) = selection else { return }
        terminals["task:\(id)"]?.agentTurns.acknowledge()
    }
    /// For the area extensions: `error` is only settable from this file.
    func reportRootError(_ message: String) { error = message }

    private func showSelectedContext() {
        switch selection {
        case .project(let id):
            viewer.deactivate()
            prepareProjectModel(id)
        case .newSession:
            viewer.deactivate()
            coordinator.newSession?.update(projects: projects)
        case .session(let id):
            // Shown here now, however it was chosen: the screen takes the terminal's view from
            // where a paired Mac started it.
            unseenTerminals.release("task:\(id)")
            if let session = sessions.first(where: { $0.id == id }) {
                let context = viewer.select(id: "task:\(id)", url: session.url, title: session.title)
                warmIDE(for: session)
                buildModel(for: session, context: context)?.warmDestinations()
                simulatorModel(for: session, context: context)
                openTerminal()
            } else { viewer.deactivate() }
        case .terminal:
            viewer.select(id: "scratch", url: "", title: String(localized: "Terminal"))
        default: viewer.deactivate()
        }
    }

    /// The project's page model, built the first time it is needed — for its page, or for New Session's Start.
    @discardableResult private func prepareProjectModel(_ id: String) -> ProjectPageViewModel? {
        guard let project = projects.first(where: { $0.id == id }), let api else { return nil }
        let services = backendFactory.projectServices(api: api)
        coordinator.prepareProject(project, services: services, factory: projectFactory, runtime: self,
                                   agent: shell.defaultAgent)
        guard let model = projectModels[id] else { return nil }
        model.updateSessions(sessions.filter { $0.projectId == id })
        if model.composer.catalogSource == nil {
            model.composer.catalogSource = { [weak self] cli in await self?.agentCatalog(cli: cli) }
        }
        for (provider, picker) in model.composer.accountPickers { picker.usage = shell.accounts[provider] }
        model.composer.completion.source = .init(backendFactory.chat(api: api))
        return model
    }

    func openTerminal() {
        guard let key = activeTerminalKey, terminals[key] == nil else { return }
        if case .session(let id) = selection, let record = sessions.first(where: { $0.id == id }) {
            guard !changingSessions.contains(id) else { return }
            terminals[key] = makeTerminal(record)
        } else if selection == .terminal {
            let terminal = platformFactory.terminal(.init(key: "native-terminal-spike", directory: platformFactory.homeDirectory, paired: false))
            wireLinks(terminal, contextID: "scratch")
            terminals[key] = terminal
        }
    }

    private func adoptProjectDestinations() {
        for (contextID, model) in buildModels {
            guard let session = sessions.first(where: { "task:\($0.id)" == contextID }),
                  let project = projects.first(where: { $0.id == session.projectId }) else { continue }
            model.adopt(project)
        }
    }

    /// `movesOn`: a session on screen that is removed, from here or from a paired device, gives way to the one next to
    /// it in its project. Not while a project's sessions all go, one after another.
    func removalModel(for record: WorkspaceSession, movesOn: Bool = true) -> SessionRemovalViewModel? {
        guard let api else { return nil }
        let operationID = UUID()
        let service = backendFactory.removal(api: api, stopTerminals: { [weak self] keys in
            guard let self else { throw BackendError.operation(String(localized: "The workspace closed before removal.")) }
            try await self.stopForRemoval(keys, operationID: operationID)
        })
        let model = workspaceFactory.removal(service: service, record: record, projects: projects, sessions: sessions,
            didRemove: { [weak self] removed in
                guard let self else { return }
                for record in removed {
                    let key = "task:\(record.id)"
                    buildModels.removeValue(forKey: key)?.disconnect()
                    simulatorModels.removeValue(forKey: key)?.retire()
                    diffModels.removeValue(forKey: key)?.disconnect()
                    historyModels.removeValue(forKey: key)?.hide()
                    changesAsked.removeAll { $0 == key }
                    terminals.removeValue(forKey: "build:\(record.url)")?.disconnect()
                    terminals.removeValue(forKey: key)?.disconnect()
                    for shellKey in terminals.keys where shellKey.hasPrefix(Self.shellPrefix(contextID: key)) {
                        terminals.removeValue(forKey: shellKey)?.disconnect()
                    }
                    await viewer.remove(id: key)
                }
                sessions.removeAll { record in removed.contains { $0.id == record.id } }
                unpin(Set(removed.map { "session:\($0.id)" }))
                let gone = Set(removed.map { SidebarDestination.session($0.id) })
                if movesOn, gone.contains(selection), let listed = removalRows[operationID],
                   let next = SidebarEntry.successor(of: selection, without: gone, in: listed.entries, project: { listed.projects[$0] }) { select(next) }
                refresh()
            }, finished: { [weak self] in
                guard let self else { return }
                if let ids = removalLocks.removeValue(forKey: operationID) { changingSessions.subtract(ids) }
                removalRows[operationID] = nil
                // Removal stops the terminal before it deletes anything. A failed removal leaves the
                // session alive with no shell, so give it one back rather than an endless spinner.
                openTerminal()
                refresh()
            })
        // Matched as the plan matches folders, symbolic links resolved, as the backend's delete does.
        let folder = SessionRemovalPlan.path(record.worktree)
        model.paneChats = chats.visible().filter { $0.worktreePath.map { !$0.isEmpty && SessionRemovalPlan.path($0) == folder } ?? false }.count
        return model
    }

    func buildModel(for record: WorkspaceSession, context: WorkspaceContext) -> BuildWorkspaceViewModel? {
        let project = projects.first { $0.id == record.projectId }
        if let existing = buildModels[context.id] { if let project { existing.adopt(project) }; return existing }
        guard let api, let project, project.ide == "xcode" else { return nil }
        // The build drives its shell with no view; the session under the same pair key is only
        // the Output tab's viewer, and adopts that shell when it is opened.
        var shell: DetachedShell?
        let model = workspaceFactory.build(api: api, project: project, session: record, terminalFactory: { [weak self] in
            guard let self else { throw BackendError.operation(String(localized: "The workspace closed before the build could start.")) }
            let request = AppTerminalRequest(key: "build:\(record.url)", directory: record.worktree, paired: true)
            if terminals[request.key] == nil {
                let viewer = platformFactory.terminal(request)
                wireLinks(viewer, contextID: context.id)
                terminals[request.key] = viewer
            }
            if let shell { return shell }
            let created = platformFactory.detachedShell(request)
            created.grid = DetachedShell.grid(fitting: BuildLog.size, font: self.shell.terminalStyle.font)
            shell = created
            return created
        })
        model.onSimulatorRun = { [weak self, weak context] udid in
            guard let self, let context, let simulator = simulatorModel(for: record, context: context) else { return }
            simulator.run(udid: udid)
            context.setPane(.simulator)
        }
        buildModels[context.id] = model
        // Its Simulator panel streams only while the workspace says it is on screen.
        context.workspaceViewModel?.documentStateChanged()
        return model
    }

    /// The session's Simulator pane, made the first time the session is shown or asked for one.
    @discardableResult func simulatorModel(for record: WorkspaceSession, context: WorkspaceContext) -> DevicePageModel? {
        if let existing = simulatorModels[context.id] { return existing }
        guard let api, !record.worktree.isEmpty, viewer.contexts[context.id] === context else { return nil }
        let model = workspaceFactory.simulator(api: api, owner: record.worktree)
        model.onEvent = { [weak context] event in
            switch event {
            case .openLink(let url): NSWorkspace.shared.open(url)
            case .closePanel:
                context?.closeByHand(.tool(.simulator))
            }
        }
        simulatorModels[context.id] = model
        model.load()
        // It streams only while the workspace says it is on screen.
        context.workspaceViewModel?.documentStateChanged()
        return model
    }

    /// A `device` event goes to the pane of the session working in its owner folder; an agent's
    /// `device-open-pane` also opens that session's Simulator tab, when the session is open here.
    private func receiveDevice(_ event: ServerEvent) {
        guard ["device", "device-open-pane"].contains(event.type), let owner = event.owner.map(deviceOwner) else { return }
        let matching = sessions.filter { !$0.worktree.isEmpty && deviceOwner($0.worktree) == owner }
        for session in matching {
            let key = "task:\(session.id)"
            if event.type == "device" {
                if let state = event.state { simulatorModels[key]?.receive(state: state) }
                continue
            }
            guard let context = viewer.contexts[key], let udid = event.udid,
                  let simulator = simulatorModel(for: session, context: context) else { continue }
            simulator.agentOpened(udid: udid, reason: event.reason)
            context.setPane(.simulator)
        }
    }

    /// Whether a removal is under way for this session. The pane tells that from a terminal that
    /// is merely still opening, which looks the same: a session with no terminal.
    func isRemoving(_ sessionID: String) -> Bool {
        removalLocks.values.contains { $0.contains(sessionID) }
    }

    private func stopForRemoval(_ keys: Set<String>, operationID: UUID) async throws {
        let ids = Set(sessions.filter { keys.contains($0.id) }.map(\.id))
        guard changingSessions.isDisjoint(with: ids) else { throw BackendError.operation(String(localized: "A session operation is already in progress.")) }
        changingSessions.formUnion(ids)
        removalLocks[operationID] = ids
        removalRows[operationID] = (unfoldedEntries, Dictionary(sessions.map { (.session($0.id), $0.projectId) }, uniquingKeysWith: { first, _ in first }))
        let worktrees = sessions.filter { ids.contains($0.id) }.map(\.worktree)
        guard !diffModels.values.contains(where: { model in
            worktrees.contains(model.worktree) && model.actions?.busy == true
        }) else {
            changingSessions.subtract(ids); removalLocks.removeValue(forKey: operationID)
            throw BackendError.operation(String(localized: "Wait for the Git operation to finish before removing this worktree."))
        }
        guard await viewer.closeDocuments(contextIDs: Set(ids.map { "task:\($0)" }), worktrees: worktrees) else {
            changingSessions.subtract(ids); removalLocks.removeValue(forKey: operationID)
            throw CancellationError()
        }
        for id in ids {
            workspaceLaunch.cancel(sessionID: id)
            buildModels.removeValue(forKey: "task:\(id)")?.disconnect()
            simulatorModels.removeValue(forKey: "task:\(id)")?.retire()
        }
        // The sessions' pane shells go with them, those not shown since a relaunch included.
        let shellPrefixes = ids.map { Self.shellPrefix(contextID: "task:\($0)") }
        func isShell(_ key: String) -> Bool { shellPrefixes.contains { key.hasPrefix($0) } }
        let running = (try? await terminalControl.pairedShells())?.keys.filter(isShell) ?? []
        let stopping = keys.union(running).union(terminals.values.map(\.pairKey).filter(isShell))
        for (key, terminal) in terminals where stopping.contains(terminal.pairKey) {
            await terminal.stopConnecting()
            if terminals[key] === terminal { terminals.removeValue(forKey: key) }
        }
        try await terminalControl.stopPaired(keys: stopping)
    }

    /// What a session's pane Terminal tabs are keyed by, in `terminals` and in ptyd: the context and
    /// the tab's number, so a relaunch after a crash reattaches each tab to its own shell.
    func shellRuns(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> Bool { survivingShells.contains(Self.shellKey(tab, contextID: context.id)) }
    /// The pane shells still running from before this launch, a crash's or a relaunch's: their tabs come back to them.
    private func findSurvivingShells() {
        Task { [weak self, terminalControl] in
            guard let running = try? await terminalControl.pairedShells() else { return }
            let shells = Set(running.keys.filter { $0.hasPrefix("shell:") })
            if !shells.isEmpty { self?.survivingShells = shells }
        }
    }
    static func shellPrefix(contextID: String) -> String { "shell:\(contextID):" }
    static func shellKey(_ tab: WorkspaceToolTab, contextID: String) -> String { shellPrefix(contextID: contextID) + "\(tab.number)" }

    func workspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> TerminalSession? {
        guard viewer.contexts[context.id] === context else { return nil }
        return terminals[Self.shellKey(tab, contextID: context.id)]
    }

    /// A pane Terminal tab's shell, started in its session's worktree the first time the tab shows.
    /// A tab reopened under a number whose shell is still being ended waits for it, rather than
    /// reattaching to the shell on its way out.
    func prepareWorkspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) async {
        let key = Self.shellKey(tab, contextID: context.id)
        while let closing = closingShells[key] {
            // Cleared here as well: a finished task is awaited without suspending, so the loop must
            // not wait on the cleanup below to run.
            await closing.value
            if closingShells[key] == closing { closingShells[key] = nil }
        }
        guard tab.tool == .terminal, viewer.contexts[context.id] === context, context.tools.contains(tab),
              terminals[key] == nil,
              let session = sessions.first(where: { "task:\($0.id)" == context.id }),
              !isRemoving(session.id) else { return }
        let terminal = platformFactory.terminal(.init(key: key, directory: session.worktree, paired: true))
        terminal.presentation.style = shell.terminalStyle
        wireLinks(terminal, contextID: context.id)
        terminals[key] = terminal
    }

    /// A closed Terminal tab's shell is ended, not left running behind a tab nobody can reach.
    func closeWorkspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) {
        let key = Self.shellKey(tab, contextID: context.id)
        let terminal = terminals.removeValue(forKey: key)
        survivingShells.remove(key)
        let previous = closingShells[key]
        let closing = Task { [terminalControl] in
            await previous?.value
            await terminal?.stopConnecting()
            try? await terminalControl.stopPaired(keys: [key])
        }
        closingShells[key] = closing
        Task { [weak self] in
            await closing.value
            if self?.closingShells[key] == closing { self?.closingShells[key] = nil }
        }
    }

    private func makeTerminal(_ record: WorkspaceSession, fresh: Bool = false, afresh: Bool = false, origin: AgentLaunchOrigin = .interactive) -> TerminalSession {
        let terminal = platformFactory.terminal(.init(key: record.id, directory: record.worktree, paired: true))
        terminal.agentTurns.setStreamAvailable(connection == "Connected")
        terminal.chatInput.keep(under: "workspace.chatDraft.transcript-\(record.id)")
        terminal.mirrorPrompt(of: record.cli)
        terminal.screenAsks.bridge = .init(offer: { [weak self, weak terminal] id, prompt in
            guard let api = self?.api, let run = terminal?.termID, let cli = record.cli else { throw PtyError.closed }
            try await api.offerPermission(id: id, runID: run, cli: cli, prompt: prompt)
        }, withdraw: { [weak self] id in try? await self?.api?.answerPermission(id: id, decision: "gone") })
        wireLinks(terminal, contextID: "task:\(record.id)")
        // Worked out before the shell exists, so the shell starts the agent itself once its
        // startup files have loaded.
        let prepared = PreparedLaunch()
        terminal.startupCommand = { [weak self] in
            prepared.launch = nil
            guard let self else { return nil }
            prepared.launch = try await agentLaunch(record: record, fresh: fresh, afresh: afresh, origin: origin)
            return prepared.launch?.command
        }
        // The agent runs from the moment its shell exists, so its new conversation id is kept then,
        // not once the pane has attached, which can still fail.
        terminal.startupCommandStarted = { [weak self] in
            guard let self, let launch = prepared.launch else { return }
            if launch.prompted { launchPrompts[record.id] = nil }
            launchChoices[record.id] = nil
            do { try await keepReservedID(launch, record: record) } catch { self.error = error.localizedDescription }
            await settleFork(launch, record: record)
        }
        terminal.onReattached = { [weak self] terminal in await self?.replayLastHook(terminal) }
        terminal.onCreated = { [weak self] terminal in
            guard let self, let launch = prepared.launch else { return }
            try await noteAgent(terminal, cli: launch.agent.rawValue, account: launch.account, started: true)
            watchLaunch(terminal, agent: launch.agent, resuming: launch.resuming, record: record, origin: origin)
        }
        return terminal
    }

    /// `reservedID` is a new conversation id the command starts, not yet on the session record.
    /// `prompted` is a launch carrying the composer's prompt, which is spent once the agent starts.
    private struct AgentLaunch { let command: String; let agent: SessionAgent; let account: SessionAccount; let resuming: Bool; var reservedID: String?; var prompted = false }
    @MainActor private final class PreparedLaunch { var launch: AgentLaunch? }

    /// Enters the agent's launch at an existing shell, one whose agent was quit.
    /// `afresh` starts a new conversation under a new id, whatever the session had.
    private func launchAgent(_ terminal: TerminalSession, record: WorkspaceSession, fresh: Bool, afresh: Bool = false, origin: AgentLaunchOrigin = .interactive) async throws {
        guard let launch = try await agentLaunch(record: record, fresh: fresh, afresh: afresh, origin: origin) else { return }
        try await keepReservedID(launch, record: record)
        await settleFork(launch, record: record)
        try await enterAgent(terminal, command: launch.command, cli: launch.agent.rawValue, account: launch.account)
        if launch.prompted { launchPrompts[record.id] = nil }
        launchChoices[record.id] = nil
        watchLaunch(terminal, agent: launch.agent, resuming: launch.resuming, record: record, origin: origin)
    }

    private func agentLaunch(record: WorkspaceSession, fresh: Bool, afresh: Bool = false, origin: AgentLaunchOrigin) async throws -> AgentLaunch? {
        let latest = self.sessions.first { $0.id == record.id } ?? record
        let agent = latest.agent
        var id = latest.sessionId
        var firstLaunch = fresh
        var reservedID: String?
        let names = agent.driver?.namesConversationAtLaunch == true
        // An agent that names its conversation later starts afresh by being given no id to resume.
        if afresh && !names { id = nil; firstLaunch = true }
        if names && (afresh || id == nil || id == "") {
            guard self.sessionOperations != nil else { throw BackendError.operation(String(localized: "Connect before starting the agent.")) }
            id = UUID().uuidString.lowercased(); firstLaunch = true
            reservedID = id
        } else if names, !firstLaunch, let id, let operations = self.sessionOperations,
                  (try? await operations.conversationExists(cli: agent.rawValue, id: id)) == false {
            // The id was reserved at a launch that never sent a prompt, so nothing is on disk
            // under it and `--resume` would fail hard. Reserving it again starts it for real.
            firstLaunch = true
        }
        // Claude Code reports its real context window only to its status line, so the app's
        // wrapper rides along on the sessions it launches; Codex is given a footer that shows it.
        let script = Bundle.main.url(forResource: "cascade-statusline", withExtension: "sh")
            ?? Bundle.main.url(forResource: "cascade-statusline", withExtension: "sh", subdirectory: "AgentStatusLine")
        let statusLine = script.map { AgentStatusLine(script: $0.path, taskID: latest.id) }
        // The app's MCP server (inline visuals, the iOS Simulator tools), reached through its proxy.
        let gatewayProxy = (Bundle.main.url(forResource: "cascade-mcp-proxy", withExtension: "sh")
            ?? Bundle.main.url(forResource: "cascade-mcp-proxy", withExtension: "sh", subdirectory: "AgentGateway"))?.path
        // The composer's prompt opens the conversation; a scheduled automation's run may also give
        // one to a resumed conversation, which both CLIs take the same way. It is kept until that
        // launch has started, so a launch that fails before it can try again with it.
        let prompt = launchPrompts[latest.id]
        // A fork copies the source's conversation until it has one of its own: a launch that ended
        // before its first message, even across a restart, forks again.
        let resuming = !firstLaunch && !(id ?? "").isEmpty
        var forking = resuming ? nil : latest.forkFrom.flatMap { $0.isEmpty ? nil : (source: $0, directory: latest.worktree) }
        // A source the CLI no longer has would fail every launch, so the fork starts afresh instead.
        if let source = forking?.source, let driver = agent.driver, let operations = sessionOperations,
           (try? await operations.conversationExists(cli: agent.rawValue, id: driver.forkedConversation(source))) == false {
            forking = nil
            await forgetFork(latest, operations: operations)
        }
        // Start's model and effort hold for the conversation it opens, never one resumed or forked.
        let choice = !resuming && forking == nil ? launchChoices[latest.id] : nil
        // What happened while another agent had the session, until this one has heard it. A new
        // conversation asked for by name starts without it.
        let handoff = afresh ? nil : try await sessionOperations?.pendingHandoff(latest)
        let account = shell.launchAccount(for: agent, task: latest.id, origin: origin)
        guard account != .unavailable else {
            throw BackendError.operation(String(localized: "The selected account is missing. Choose another account before starting a session."))
        }
        return agent.command(sessionID: id, fresh: firstLaunch, statusLine: statusLine, prompt: prompt, forking: forking,
                             launch: choice, gatewayProxy: gatewayProxy, handoff: handoff, account: account).map {
            AgentLaunch(command: $0, agent: agent, account: account, resuming: resuming, reservedID: reservedID, prompted: prompt != nil)
        }
    }

    /// Saves a launch's new conversation id once its shell exists, so a shell that is never created
    /// leaves the session record as it was. A relaunch at an open shell saves it before typing.
    private func keepReservedID(_ launch: AgentLaunch, record: WorkspaceSession) async throws {
        guard let id = launch.reservedID else { return }
        guard let operations = sessionOperations else { throw BackendError.operation(String(localized: "Connect before starting the agent.")) }
        let latest = sessions.first { $0.id == record.id } ?? record
        try await operations.saveAgentID(id, session: latest)
        if let index = sessions.firstIndex(where: { $0.id == latest.id }) { sessions[index].sessionId = id }
    }

    /// A fork resuming its own conversation has no more use for its source. Failing to forget it
    /// only costs the same check at the next launch.
    /// Only once the CLI is known to have the fork's own conversation: an answer that did not come
    /// keeps the source, so the next launch can still fork.
    private func settleFork(_ launch: AgentLaunch, record: WorkspaceSession) async {
        guard launch.resuming, let operations = sessionOperations,
              let latest = sessions.first(where: { $0.id == record.id }), latest.forkFrom?.isEmpty == false,
              let own = latest.sessionId, !own.isEmpty,
              (try? await operations.conversationExists(cli: launch.agent.rawValue, id: own)) == true else { return }
        await forgetFork(latest, operations: operations)
    }

    /// Clears a fork's source on the record and here. A reload already in flight read the row
    /// before, and would bring the source back: its sessions are dropped, and the backend's `tasks`
    /// event reloads them once saved.
    private func forgetFork(_ session: WorkspaceSession, operations: any SessionServing) async {
        guard (try? await operations.clearFork(session)) != nil else { return }
        inventoryGenerations[.sessions] = UUID()
        if let index = sessions.firstIndex(where: { $0.id == session.id }) { sessions[index].forkFrom = "" }
    }

    /// A launch the CLI refuses ends at the shell, which otherwise looks like a session that
    /// simply never started: a resume it cannot find, or an id it says is already in use. Both
    /// are caught, the one that flashed past and the one that never took the foreground at all.
    /// The stored id is kept; this reports that something is wrong, it does not abandon it.
    /// A Claude resume that ends at the shell with its conversation gone from disk is one Claude could
    /// not find: the session starts a new conversation under a new id instead, and follows that one.
    /// Only then, since quitting at once reads the same at the shell; and only once, since a new
    /// conversation that fails too is reported.
    private func watchLaunch(_ terminal: TerminalSession, agent: SessionAgent, resuming: Bool, record: WorkspaceSession, origin: AgentLaunchOrigin) {
        var seen = terminal.launchedAgentForeground != nil
        Task { [weak self, weak terminal] in
            for _ in 0..<15 {
                try? await Task.sleep(for: .milliseconds(200))
                guard let terminal, let atShell = try? await terminal.atShell() else { return }
                if !atShell { seen = true } else if seen { break }
            }
            guard let self, let terminal, (try? await terminal.atShell()) == true else { return }
            let current = sessions.first { $0.id == record.id }?.sessionId
            if resuming, agent.driver?.namesConversationAtLaunch == true, let current, let operations = sessionOperations,
               (try? await operations.conversationExists(cli: agent.rawValue, id: current)) == false {
                do { try await launchAgent(terminal, record: record, fresh: true, afresh: true, origin: origin) }
                catch { self.error = String(localized: "\(agent.label) could not resume its conversation, and starting a new one failed: \(error.localizedDescription)") }
                return
            }
            // Quitting the agent within the window reads the same, so this does not claim a failure.
            self.error = resuming
                ? String(localized: "\(agent.label) returned to the shell after resuming. If you did not quit it, check the terminal for details.")
                : String(localized: "\(agent.label) returned to the shell after starting. If you did not quit it, check the terminal for details.")
        }
    }

    /// Runs an agent's launch line at the shell and notes what came to the foreground, so the agent
    /// it launched can later be told apart from one the user started.
    private func enterAgent(_ terminal: TerminalSession, command: String, cli: String, account: SessionAccount) async throws {
        try await terminal.submit(command)
        try await noteAgent(terminal, cli: cli, account: account, started: false)
    }

    private func noteAgent(_ terminal: TerminalSession, cli: String, account: SessionAccount, started: Bool) async throws {
        terminal.launchedAccount = account
        terminal.launchedAgent = AgentDrivers.of(cli)?.cli
        terminal.launchedAgentForeground = nil
        reportSessionStates()
        defer { reportSessionStates(); terminal.promptMirror.renew() }
        // A shell that starts the agent itself runs its startup files first, and what they run
        // holds the foreground briefly; there the agent is the program that keeps it.
        // Include daemon round trips and timer coalescing in the wait. In a VM,
        // 500 sleeps alone can outlast the peer's 20-second start check and
        // leave an exited agent's shell live because its launch is still pending.
        let deadline = ContinuousClock.now + .seconds(started ? 10 : 2)
        var held = 0
        var candidate: Int32?
        repeat {
            let foreground = try await terminal.foregroundProcess()
            if foreground.atShell { held = 0; candidate = nil }
            else {
                held = foreground.pgid == candidate ? held + 1 : 0
                candidate = foreground.pgid
                if !started || held == 25 { terminal.launchedAgentForeground = foreground; break }
            }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
    }

    private func wireLinks(_ terminal: TerminalSession, contextID: String) {
        terminal.openLink = { [weak self] raw, directory, _ in
            self?.openTerminalLink(raw, directory: directory, contextID: contextID, clicked: true)
        }
        terminal.programOpenedLink = { [weak self, weak terminal] raw in
            guard let terminal else { return }
            self?.openTerminalLink(raw, directory: terminal.cwd, contextID: contextID, clicked: false)
        }
    }

    /// Opens a terminal's link in the panel beside it. Only a click shows that session: a link a
    /// program opened waits in its own session's panel, and the person stays where they are.
    private func openTerminalLink(_ raw: String, directory: String, contextID: String, clicked: Bool) {
        guard let context = viewer.contexts[contextID] else { return }
        guard let link = WorkspaceLink.parse(raw, directory: directory, home: platformFactory.homeDirectory) else {
            context.error = String(localized: "This terminal link is not a supported web or local file address.")
            return
        }
        if clicked {
            if contextID == "scratch" { select(.terminal) }
            else if let record = sessions.first(where: { "task:\($0.id)" == contextID }) { select(.session(record.id)) }
        }
        context.error = nil
        switch link {
        case .web(let url): context.open(url.absoluteString)
        case .file(let location): context.openFile(location.path, line: location.line, column: location.column)
        }
    }

    /// What a scheduled automation's `automation-launch` carries: the run's session and prompt, and
    /// where to say how the launch went.
    struct AutomationLaunch {
        let taskID: String
        let prompt: String
        let fresh: Bool
        let automation: String
        let automationID: String
        let key: String
        /// Older sessions of this automation's runs that the backend found nothing to lose in.
        var prune: [String] = []
    }

    /// A scheduled automation's run made or chose a session: its agent starts with the prompt, in
    /// a new conversation when `fresh`, else resuming the session's own. The session is shown,
    /// since a terminal attaches from its pane. A terminal not connected yet is made again to
    /// carry the prompt; one that attaches to a shell the daemon still runs gets the prompt once
    /// attached. The prompt is never left waiting for some later launch to send unasked. The
    /// backend is told once whether the agent started; a terminal that never comes up says nothing,
    /// and the backend gives up on it by itself.
    func automationLaunch(_ launch: AutomationLaunch, origin: AgentLaunchOrigin = .automation) {
        guard let api else { return }
        let (taskID, prompt, fresh, automation) = (launch.taskID, launch.prompt, launch.fresh, launch.automation)
        Task {
            defer { pruneRunSessions(launch.prune, keeping: taskID) }
            // The agent the session is moving to runs it.
            while continuingSessions.contains(taskID) { try? await Task.sleep(for: .milliseconds(100)) }
            var record = sessions.first { $0.id == taskID }
            if record == nil, let listed: [WorkspaceSession] = try? await api.get(Routes.TASKS),
               let found = listed.first(where: { $0.id == taskID }) {
                if !sessions.contains(where: { $0.id == taskID }) { sessions.append(found) }
                record = found
            }
            guard let record, record.agent.driver != nil else {
                let reason = String(localized: "the session is gone or runs no agent.")
                self.error = String(localized: "\(automation) could not start its agent: \(reason)")
                reportLaunch(launch, error: reason)
                return
            }
            let key = "task:\(taskID)"
            do {
                if let terminal = terminals[key], terminal.ready, terminal.isLive {
                    try await deliverAutomationPrompt(prompt, to: terminal, record: record, fresh: fresh, origin: origin)
                    reportLaunch(launch, error: nil)
                } else {
                    await terminals[key]?.stopConnecting()
                    launchPrompts[taskID] = prompt
                    let terminal = makeTerminal(record, fresh: fresh, afresh: fresh, origin: origin)
                    // A shell the daemon kept is attached to, not started, so its startup command
                    // and the prompt in it never run: the prompt goes to that shell instead. Only
                    // at this first connect: either way it ends, the terminal gets its own callbacks
                    // back, so a later reconnect sends nothing.
                    let reattached = terminal.onReattached
                    let created = terminal.onCreated
                    let started = terminal.startupCommandStarted
                    let restore = { (terminal: TerminalSession) in
                        terminal.onReattached = reattached; terminal.onCreated = created; terminal.startupCommandStarted = started
                    }
                    // A new shell runs the agent's launch as its startup command: once that has
                    // started, so has the agent.
                    terminal.startupCommandStarted = { [weak self, weak terminal] in
                        if let terminal { terminal.startupCommandStarted = started }
                        await started?()
                        self?.reportLaunch(launch, error: nil)
                    }
                    terminal.onCreated = { terminal in
                        restore(terminal)
                        try await created?(terminal)
                    }
                    terminal.onReattached = { [weak self] terminal in
                        restore(terminal)
                        await reattached?(terminal)
                        guard let self else { return }
                        if launchPrompts[taskID] == prompt { launchPrompts[taskID] = nil }
                        do {
                            try await deliverAutomationPrompt(prompt, to: terminal, record: record, fresh: fresh, origin: origin)
                            reportLaunch(launch, error: nil)
                        } catch {
                            self.error = String(localized: "\(automation) could not start its agent: \(error.localizedDescription)")
                            reportLaunch(launch, error: error.localizedDescription)
                        }
                    }
                    terminals[key] = terminal
                }
                select(.session(taskID))
            } catch {
                self.error = String(localized: "\(automation) could not start its agent: \(error.localizedDescription)")
                reportLaunch(launch, error: error.localizedDescription)
            }
        }
    }

    /// Tells the backend how a scheduled run's launch went: started, or why not. It settles the run
    /// once, so a report after its own deadline changes nothing.
    private func reportLaunch(_ launch: AutomationLaunch, error: String?) {
        // One asked for by hand (the Pull Requests page) has no run to settle.
        guard let api, !launch.key.isEmpty else { return }
        struct Body: Encodable, Sendable { let key: String; let ok: Bool; let detail: String }
        struct Reply: Decodable, Sendable { let ok: Bool? }
        let body = Body(key: launch.key, ok: error == nil, detail: error ?? "")
        Task {
            let _: Reply? = try? await api.request(Routes.automationLaunch(launch.automationID), method: "POST", body: body)
        }
    }

    /// Removes old sessions of a scheduled automation's runs, as Remove Session would but without
    /// asking: the backend chose only ones with nothing uncommitted or unpushed. One that is open,
    /// busy, mid-change, shared with another session, held open by another program, has a document
    /// open, or whose shell still runs unattached is left, and everything is asked again once the
    /// removal is prepared, since preparing it takes a while.
    private func pruneRunSessions(_ ids: [String], keeping current: String) {
        let ids = ids.filter { $0 != current }
        guard !ids.isEmpty else { return }
        Task {
            // A shell the daemon still runs that no terminal here is attached to may have its agent
            // at work: nothing here can tell, so it stays.
            // A daemon that cannot be asked might be running anything: nothing is removed this time.
            guard let running = try? await terminalControl.pairedShells() else { return }
            for id in ids {
                guard let record = sessions.first(where: { $0.id == id }), mayPrune(record, running: running),
                      let model = removalModel(for: record) else { continue }
                await model.load()
                guard let plan = model.plan, plan.holders.isEmpty, plan.sessions.map(\.id) == [id],
                      let latest = sessions.first(where: { $0.id == id }), mayPrune(latest, running: running) else {
                    model.retire(); continue
                }
                await model.remove()
            }
        }
    }

    /// Whether nobody is using a run's session: not shown, not changing, its agent idle or its
    /// terminal gone, no document open on it, no pane Terminal tab's shell, and no shell of its own
    /// still running unattached.
    private func mayPrune(_ record: WorkspaceSession, running: [String: Int32]) -> Bool {
        let id = record.id
        guard selection != .session(id), !changingSessions.contains(id), !isRemoving(id),
              !viewer.hasDocuments(contextIDs: ["task:\(id)"], worktrees: [record.worktree]) else { return false }
        // A pane Terminal tab's shell, attached or still running from before a relaunch, is someone's
        // to end: removal would kill whatever runs in it.
        let shells = Self.shellPrefix(contextID: "task:\(id)")
        guard !terminals.keys.contains(where: { $0.hasPrefix(shells) }),
              !running.keys.contains(where: { $0.hasPrefix(shells) }) else { return false }
        guard let terminal = terminals["task:\(id)"] else { return running[id] == nil }
        return !terminal.isLive || agentIdle(record)
    }

    /// The prompt to a connected terminal: the agent launched with it from the shell, or typed to
    /// the agent this app launched there when the run resumes. Anything else at the foreground —
    /// a fresh run's agent still at work, or a program the user started — is left alone.
    private func deliverAutomationPrompt(_ prompt: String, to terminal: TerminalSession, record: WorkspaceSession,
                                         fresh: Bool, origin: AgentLaunchOrigin) async throws {
        if try await terminal.atShell() {
            launchPrompts[record.id] = prompt
            do { try await launchAgent(terminal, record: record, fresh: fresh, afresh: fresh, origin: origin) }
            catch { if launchPrompts[record.id] == prompt { launchPrompts[record.id] = nil }; throw error }
            return
        }
        guard !fresh, let line = SessionAgent.promptLine(prompt), let agent = terminal.launchedAgentForeground?.pgid,
              let foreground = try? await terminal.foregroundProcess(), !foreground.atShell, foreground.pgid == agent else {
            throw BackendError.operation(String(localized: "its session’s terminal is busy with another program or a conversation still under way"))
        }
        guard origin.canReuse(terminal.launchedAccount) else {
            throw BackendError.operation(String(localized: "Scheduled runs require an agent using the default login."))
        }
        try await terminal.submitToAgent([.line(line)])
    }

    /// A session a project's Start made: its prompt waits for the agent's first launch.
    func projectSessionCreated(_ session: WorkspaceSession, prompt: String?, launch: AgentLaunchChoice?) {
        if let prompt { launchPrompts[session.id] = prompt }
        if let launch { launchChoices[session.id] = launch }
        createdSession(session)
    }

    /// Sidebar right-click Fork: a new session, named after
    /// this one with the next number, whose agent carries this one's conversation on in a copy of
    /// its worktree. The backend makes the worktree and the record; the fork opens like any new one.
    func forkSession(_ id: String) {
        if let (peer, session) = Self.remoteSession(id) {
            // Forked there, started there off its screen, and opened here once its Mac lists it.
            Task { [weak self] in
                do {
                    let forked = try await self?.remotePeers.perform(peer: peer, RemoteCommand(op: "fork", task: session))
                    guard let self, let new = forked?["task"]?.string else { return }
                    if let warning = forked?["warning"]?.string {
                        self.error = String(localized: "Forked, but not all of its uncommitted work came across: \(warning)")
                    }
                    selectWhenListed(peer: peer, session: new)
                } catch {
                    self?.error = String(localized: "Could not fork session: \(error.localizedDescription)")
                }
            }
            return
        }
        guard let operations = sessionOperations, let record = sessions.first(where: { $0.id == id }),
              record.agent.driver != nil, !changingSessions.contains(id), forkingSessions.insert(id).inserted else { return }
        Task {
            defer { forkingSessions.remove(id) }
            do {
                let forked = try await operations.fork(record)
                AccountProvider.inherit(from: record.id, to: forked.task.id)
                createdSession(forked.task)
                if let warning = forked.warning {
                    self.error = String(localized: "Forked \(record.label), but not all of its uncommitted work came across: \(warning)")
                }
            } catch {
                self.error = String(localized: "Could not fork session: \(error.localizedDescription)")
            }
        }
    }

    /// Sidebar right-click Continue in …: the session goes on in the agent `cli`, in the same
    /// worktree with the code as it stands. Its shell is ended first, so the agent that leaves has
    /// written all it said and none of its hooks speak for the one that comes; a move that fails
    /// brings it back where it was.
    func continueSession(_ id: String, in cli: String) {
        if let (peer, session) = Self.remoteSession(id) {
            guard let source = remotePeers.sessions[peer]?.first(where: { $0.id == session })?.agent.driver,
                  source.cli != cli else { return }
            Task {
                do {
                    let result = try await remotePeers.perform(peer: peer, RemoteCommand(
                        op: "handoff", task: session, args: ["from": .string(source.cli), "cli": .string(cli)]))
                    remotePeers.read(peer)
                    selectWhenListed(peer: peer, session: session)
                    if let warning = result["warning"]?.string { error = warning }
                } catch { self.error = error.localizedDescription }
            }
            return
        }
        Task {
            do {
                _ = try await handoffSession(id, in: cli)
                showSession(id, saying: nil)
            } catch {
                showSession(id, saying: error.localizedDescription, briefly: true)
            }
        }
    }

    /// A peer names the agent it saw. A stale menu cannot switch a session back
    /// after someone else has moved it. Keep the host's selection unchanged.
    func handoffSession(_ id: String, in cli: String, fromPeer source: String? = nil) async throws -> String? {
        guard let operations = sessionOperations, let record = sessions.first(where: { $0.id == id }),
              let leaving = record.agent.driver, let target = AgentDrivers.of(cli), target.cli != leaving.cli,
              source == nil || source == leaving.cli else {
            throw BackendError.operation(String(localized: "Check the task and its current agent before switching."))
        }
        guard !forkingSessions.contains(id), !changingSessions.contains(id), startingUnseen[id] == nil else {
            throw BackendError.operation(String(localized: "The task is being changed on this Mac. Try again."))
        }
        let key = "task:\(id)"
        guard terminals[key]?.agentBusy != true, terminals[key]?.agentTurns.needsInput != true else {
            throw BackendError.operation(String(localized: "\(leaving.shortName) is still working. Wait for it to finish, or stop it, then continue in \(target.shortName)."))
        }
        changingSessions.insert(id); continuingSessions.insert(id)
        defer { changingSessions.remove(id); continuingSessions.remove(id) }
        viewer.contexts[key]?.error = nil
        // A shell that outlived a relaunch might be mid-turn.
        if terminals[key]?.termID == nil || terminals[key]?.isLive == false, try await terminalControl.pairedShells()[id] != nil {
            throw BackendError.operation(String(localized: "\(leaving.shortName) may still be working on this task. Check its terminal, then continue in \(target.shortName)."))
        }
        // Unopened tasks also have a placeholder in .connecting, with no start attempted.
        let wasRunning = terminals[key].map { $0.started && $0.isLive } == true
        if source != nil, wasRunning, let terminal = terminals[key] {
            let revision = terminal.agentTurns.revision
            let run = terminal.termID
            // A draft is the session's, and goes on with it: only what is not one keeps the agent here.
            await terminal.promptMirror.hold()
            defer { terminal.promptMirror.release() }
            guard terminal.ready, terminal.agentIdle, !terminal.agentTurns.mayBeAsking,
                  terminal.launchedAgent == leaving.cli, let group = terminal.launchedAgentForeground?.pgid, group > 0,
                  let transcript = try? await agentTranscript(cli: leaving.cli, worktree: record.worktree, since: nil,
                                                            conversation: terminal.agentTurns.sessionID ?? record.sessionId),
                  transcript.asking != true,
                  let foreground = try? await terminal.foregroundProcess(), !foreground.atShell, foreground.pgid == group,
                  let screen = await terminal.liveGridText(), RemoteAgentPrompt.canLeave(driver: leaving, screen: screen),
                  terminals[key] === terminal, terminal.termID == run, terminal.ready, terminal.agentIdle,
                  terminal.launchedAgent == leaving.cli,
                  terminal.launchedAgentForeground?.pgid == group, terminal.agentTurns.revision == revision,
                  !terminal.agentTurns.mayBeAsking else {
                throw BackendError.operation(String(localized: "The Mac can’t confirm the original agent is idle in the foreground. Check Terminal before switching."))
            }
        }
        do {
            await terminals[key]?.stopConnecting()
            try await terminalControl.stopPaired(keys: [id])
        } catch {
            if terminals[key] != nil { terminals[key] = makeTerminal(record) }
            throw BackendError.operation(String(localized: "Could not continue in \(target.shortName): \(error.localizedDescription)"))
        }
        terminals[key] = nil
        var problem: String?
        do {
            let moved = try await operations.continueSession(record, in: target.cli)
            // An in-flight inventory read still names the previous agent.
            inventoryGenerations[.sessions] = UUID()
            launchChoices[id] = nil
            latestSaid["session:\(id)"] = nil
            if let index = sessions.firstIndex(where: { $0.id == id }) { sessions[index] = moved }
        } catch {
            problem = String(localized: "Could not continue in \(target.shortName): \(error.localizedDescription)")
        }
        guard let latest = sessions.first(where: { $0.id == id }) else {
            throw BackendError.operation(String(localized: "That task is no longer on this Mac."))
        }
        if source != nil, !wasRunning, let problem {
            throw BackendError.operation(problem)
        }
        let terminal = makeTerminal(latest)
        terminals[key] = terminal
        if source != nil {
            do { try await startForPeer(terminal, id: id, expecting: latest.agent.driver?.cli) }
            catch {
                if let problem { throw BackendError.operation(problem) }
                // The record already moved. Report a launch warning so the client
                // refreshes its session and can retry Start without another move.
                return String(localized: "Switched to \(target.shortName), but it could not start. \(error.localizedDescription)")
            }
        }
        if let problem { throw BackendError.operation(problem) }
        return nil
    }

    /// Hand Over to … (`AppViewModel+Remote.swift`): the agent here stopped, the work sent, the task there started.
    func handOver(_ id: String, to peer: String, project: String) async throws -> (task: String, warning: String?) {
        guard let service = remotePeers.service, let record = sessions.first(where: { $0.id == id }) else {
            throw BackendError.operation(String(localized: "That task is no longer on this Mac."))
        }
        guard !forkingSessions.contains(id), !changingSessions.contains(id), startingUnseen[id] == nil else {
            throw BackendError.operation(String(localized: "The task is being changed on this Mac. Try again."))
        }
        let key = "task:\(id)", name = record.agent.driver?.shortName ?? String(localized: "The agent")
        guard terminals[key]?.agentBusy != true, terminals[key]?.agentTurns.needsInput != true else {
            throw BackendError.operation(String(localized: "\(name) is still working. Wait for it to finish, or stop it, then hand the task over."))
        }
        changingSessions.insert(id); continuingSessions.insert(id)
        defer { changingSessions.remove(id); continuingSessions.remove(id) }
        // A shell that outlived a relaunch might be mid-turn.
        if terminals[key]?.termID == nil || terminals[key]?.isLive == false, try await terminalControl.pairedShells()[id] != nil {
            throw BackendError.operation(String(localized: "\(name) may still be working on this task. Check its terminal, then hand it over."))
        }
        // Stopped first, so that nothing more is written while its work is bundled, and its transcript is whole.
        // No terminal until it has gone: one on screen would start its agent again.
        let hadTerminal = terminals[key] != nil
        if hadTerminal {
            await terminals[key]?.stopConnecting()
            do { try await terminalControl.stopPaired(keys: [id]) } catch {
                terminals[key] = makeTerminal(record)
                throw error
            }
            terminals[key] = nil
        }
        let answer: JSONValue
        do { answer = try await service.handOver(peer: peer, task: id, project: project) } catch {
            if hadTerminal, terminals[key] == nil { terminals[key] = makeTerminal(record) }
            throw error
        }
        guard let task = answer["task"]?.string else {
            if hadTerminal, terminals[key] == nil { terminals[key] = makeTerminal(record) }
            throw BackendError.operation(String(localized: "The other Mac did not say which task it made."))
        }
        remotePeers.read(peer)
        // The session there is shown before this one's terminal is made again, stopped.
        selectWhenListed(peer: peer, session: task)
        if hadTerminal, terminals[key] == nil { terminals[key] = makeTerminal(record) }
        var warning = answer["warning"]?.string
        do {
            // Started there as a task a paired Mac makes: off its screen, told what was said here first.
            _ = try await remotePeers.perform(peer: peer, RemoteCommand(op: "start", task: task), wait: .seconds(40))
        } catch {
            warning = [warning, String(localized: "Its agent did not start there: \(error.localizedDescription)")].compactMap(\.self).joined(separator: " ")
        }
        return (task, warning)
    }

    /// Shows the session, with `problem` over it: its screen draws its own context's error, never `error`.
    /// `briefly` is for what is soon no longer so: that its agent is working.
    func showSession(_ id: String, saying problem: String?, briefly: Bool = false) {
        select(.session(id))
        guard let problem else { return }
        guard let context = viewer.contexts["task:\(id)"] else { error = problem; return }
        context.error = problem
        guard briefly else { return }
        Task { [weak context, briefNotice] in
            try? await Task.sleep(for: briefNotice)
            if context?.error == problem { context?.error = nil }
        }
    }
    /// How long such a notice stays.
    @ObservationIgnored var briefNotice = Duration.seconds(15)

    func createdSession(_ session: WorkspaceSession) {
        if !sessions.contains(where: { $0.id == session.id }) { sessions.append(session) }
        terminals["task:\(session.id)"] = makeTerminal(session, fresh: true)
        select(.session(session.id))
        refresh()
    }

    func restartSession(_ record: WorkspaceSession) {
        guard changingSessions.insert(record.id).inserted else { return }
        Task {
            defer { changingSessions.remove(record.id) }
            do {
                let key = "task:\(record.id)"
                await terminals[key]?.stopConnecting()
                try await terminalControl.stopPaired(keys: [record.id])
                terminals[key] = makeTerminal(sessions.first { $0.id == record.id } ?? record)
            } catch { self.error = String(localized: "Could not restart session: \(error.localizedDescription)") }
        }
    }

    /// Sidebar right-click Reattach Session, on a row that has gone grey: its terminal failed, or
    /// its shell ended. Unlike Restart it stops nothing: a shell the
    /// daemon still runs is attached to as it is, and only one that is gone is started again, its
    /// agent resuming as a stopped session's does when opened. The session is shown, since a
    /// terminal attaches from its pane.
    func reattachSession(_ id: String) {
        if let (peer, session) = Self.remoteSession(id) {
            // Started there, then opened here, attaching to it.
            Task { [weak self] in
                do {
                    try await self?.startRemoteSession(peer: peer, session: session)
                    if let model = self?.remoteTerminals["\(peer)/\(session)"], model.isOver { model.onReconnect(nil) }
                    self?.select(.remoteSession(peer: peer, session: session))
                } catch {
                    self?.error = String(localized: "Could not start the session: \(error.localizedDescription)")
                }
            }
            return
        }
        let key = "task:\(id)"
        guard terminals[key]?.isLive != true, sessions.contains(where: { $0.id == id }),
              changingSessions.insert(id).inserted else { return }
        Task {
            defer { changingSessions.remove(id) }
            await terminals[key]?.stopConnecting()
            guard let record = sessions.first(where: { $0.id == id }) else { return }
            terminals[key] = makeTerminal(record)
            select(.session(id))
        }
    }

    /// Hidden, its agent at its prompt by the agent's own hooks, and nothing else under way on it.
    private func agentIdle(_ record: WorkspaceSession) -> Bool {
        record.agent != .shell && selection != .session(record.id) && terminals["task:\(record.id)"]?.agentIdle == true
            && !isRemoving(record.id)
    }

    /// How the sidebar lists Tasks, or a paired Mac's section: the menu beside its heading.
    func setSidebarList(_ list: SidebarListOptions, on peer: String?) { sidebarOrder.setList(list, on: peer) }
    func pruneRemoteLists(paired: Set<String>) {
        let order = sidebarOrder.pruned(paired: paired) { peer in remotePeers.projects[peer].map { Set($0.map(\.id)) } }
        if order != sidebarOrder { sidebarOrder = order }
    }
    /// A project just made on a paired Mac is listed, though only some of that Mac's were picked.
    func listRemoteProject(_ id: String, on peer: String) {
        if sidebarOrder.remoteOnly[peer] != nil { sidebarOrder.remoteOnly[peer]?.insert(id) }
        sidebarOrder.hiddenSections.remove(SidebarEntry.remotePrefix + peer)
    }

    /// A sidebar heading clicked: its section hides or shows.
    func toggleSection(_ id: String) {
        if sidebarOrder.hiddenSections.contains(id) { sidebarOrder.hiddenSections.remove(id) } else { sidebarOrder.hiddenSections.insert(id) }
    }

    /// Sidebar right-click Rename Session. Only the display name changes, so the worktree,
    /// branch, agent and build settings are untouched; an empty name shows the folder again.
    /// The row updates at once and goes back if the backend refuses.
    func renameSession(_ id: String, to name: String) {
        if let (peer, session) = Self.remoteSession(id) { renameRemoteSession(peer: peer, session: session, to: name); return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let api, let index = sessions.firstIndex(where: { $0.id == id }), (sessions[index].name ?? "") != name else { return }
        struct Payload: Encodable, Sendable { let name: String }
        let previous = sessions[index].name
        sessions[index].name = name
        // A reload already in flight read the row before the rename and would put the old name
        // back. Its sessions are dropped; the backend's `tasks` event reloads them once saved.
        inventoryGenerations[.sessions] = UUID()
        Task {
            do {
                let _: OperationOK = try await api.request(Routes.task(id), method: "PATCH", body: Payload(name: name))
            } catch {
                if let index = sessions.firstIndex(where: { $0.id == id }), sessions[index].name == name { sessions[index].name = previous }
                self.error = String(localized: "Could not rename session: \(error.localizedDescription)")
            }
        }
    }

    /// The Rename prompt's Generate: the backend has the session's own CLI name it from its page,
    /// conversation, branch and changes. Only a name: saving it is Rename's.
    func suggestSessionName(_ id: String) async throws -> String {
        guard Self.remoteSession(id) == nil, let api else { throw SessionNameUnavailable() }
        struct Named: Decodable, Sendable { let name: String }
        struct Empty: Encodable, Sendable {}
        let named: Named = try await api.request(Routes.taskName(id), method: "POST", body: Empty())
        return named.name
    }

    /// Renames a paired Mac's session there; its list says the new name once it is saved.
    func renameRemoteSession(peer: String, session: String, to name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            do {
                _ = try await self?.remotePeers.perform(peer: peer, RemoteCommand(op: "rename", task: session, args: ["name": .string(name)]))
            } catch {
                self?.error = String(localized: "Could not rename session: \(error.localizedDescription)")
            }
        }
    }

    // MARK: A paired Mac's commands

    /// New Task on a paired Mac's project: made there, its agent started there, opened here.
    func newRemoteTask(_ key: String, _ task: RemoteNewTask) {
        guard let (peer, project) = Self.remoteRow(key, kind: "remote-project") else { return }
        Task { [weak self] in
            do {
                let made = try await self?.remotePeers.perform(peer: peer, RemoteCommand(
                    op: "create", project: project,
                    args: ["branch": .string(task.branch), "cli": .string(task.agent.rawValue), "prompt": .string(task.prompt)]))
                if let new = made?["task"]?.string { self?.selectWhenListed(peer: peer, session: new) }
            } catch {
                self?.error = String(localized: "Could not create the task: \(error.localizedDescription)")
            }
        }
    }

    /// Something asked of a paired Mac was not done, and why.
    func remoteFailed(_ why: String) { error = why }

    /// A paired Mac asks this app to do something with a session here (`remote::commands`): done
    /// as this Mac's own menu does it, and answered by the command's key.
    private func receiveRemoteCommand(_ event: ServerEvent) {
        guard event.type == "remote-command", let key = event.key, let op = event.op, let service = remotePeers.service else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let data = try await performRemoteCommand(op: op, task: event.task, project: event.project, args: event.args ?? .null)
                try? await service.commandResult(key: key, ok: true, error: nil, data: data)
            } catch {
                try? await service.commandResult(key: key, ok: false, error: error.localizedDescription, data: nil)
            }
        }
    }

    func performRemoteCommand(op: String, task: String?, project: String?, args: JSONValue) async throws -> JSONValue? {
        switch op {
        case "handoff":
            guard let task, let cli = args["cli"]?.string, let source = args["from"]?.string else { break }
            let warning = try await handoffSession(task, in: cli, fromPeer: source)
            var reply: [String: JSONValue] = ["task": .string(task)]
            if let warning { reply["warning"] = .string(warning) }
            return .object(reply)
        case "agent-prompt":
            guard let task, let run = args["runId"]?.string else { break }
            return try await JSONValue.from(remoteAgentPrompt(task: task, run: run, pasted: args["pasted"]?.string))
        case "switch-model":
            guard let task, let run = args["runId"]?.string, let model = args["model"]?.string else { break }
            try await switchRemoteAgent(task: task, run: run, to: AgentSelection(model: model, effort: args["effort"]?.string))
            return nil
        case "interrupt":
            guard let task, let run = args["runId"]?.string else { break }
            try await interruptRemoteAgent(task: task, run: run)
            return nil
        case "browser-frame":
            guard let task, let session = sessions.first(where: { $0.id == task }), let client = args["viewer"]?.string else {
                throw BackendError.operation(String(localized: "Task unavailable."))
            }
            let request = try args.decode(RemoteBrowserRequest.self)
            // Remote Access: this Mac's screen, which is no tab of the session's.
            if request.tab == DesktopShare.tab { return try await JSONValue.from(DesktopShare.shared.frame(viewer: client, request: request)) }
            let id = "task:\(task)"
            let context = viewer.contexts[id] ?? viewer.restore(id: id, url: session.url, title: session.title)
            let frame = try await BrowserViewport.frame(in: context, viewer: client, request: request) { tab in
                // A background task has no active workspace coordinator to prepare its tools.
                guard case .tool(let tool) = tab else { return }
                if tool.tool == .changes { self.prepareChanges(for: session, context: context) }
                if tool.tool == .simulator { self.simulatorModel(for: session, context: context) }
            }
            return try JSONValue.from(frame)
        case "fit-terminal":
            guard let task, let cols = args["cols"]?.number.flatMap({ UInt16(exactly: $0) }), let rows = args["rows"]?.number.flatMap({ UInt16(exactly: $0) }) else { break }
            let grid = PtyGrid(cols: cols, rows: rows)
            guard grid.isUsable, let terminal = terminals["task:\(task)"], terminal.isLive, terminal.ready else {
                throw BackendError.operation(String(localized: "The terminal is not running."))
            }
            terminal.fit(grid)
            return nil
        case "open-tab", "close-tab", "go-tab":
            guard let task else { break }
            return try await changeRemoteTab(op, task: task, args: args)
        case "start":
            guard let task else { break }
            try await startUnseen(task)
            return nil
        case "removal", "remove":
            guard let task, let record = sessions.first(where: { $0.id == task }), let model = removalModel(for: record) else {
                throw BackendError.operation(String(localized: "That task is no longer on this Mac."))
            }
            await model.load()
            guard let plan = model.plan else { throw BackendError.operation(model.error ?? String(localized: "The removal could not be prepared.")) }
            let ids = plan.sessions.map(\.id)
            if op == "removal" {
                return ["sessions": .array(ids.map { .string($0) }), "removesWorktree": .bool(plan.removesWorktree),
                        "holders": .array(plan.holders.map { .string($0) }), "paneChats": .number(Double(model.paneChats))]
            }
            // As confirmed there: the sessions on the folder are the ones it was shown.
            guard Set(ids) == Set(args["sessions"]?.array?.compactMap(\.string) ?? []) else {
                throw BackendError.operation(String(localized: "Tasks using this worktree changed. Close this dialog and review removal again."))
            }
            await model.remove()
            guard model.completed else { throw BackendError.operation(model.error ?? String(localized: "The task could not be removed.")) }
            return nil
        case "fork":
            guard let task, let operations = sessionOperations, let record = sessions.first(where: { $0.id == task }),
                  record.agent.driver != nil else {
                throw BackendError.operation(String(localized: "That task cannot be forked on this Mac."))
            }
            guard !changingSessions.contains(task) else {
                throw BackendError.operation(String(localized: "The task is being changed on this Mac. Try again."))
            }
            guard forkingSessions.insert(task).inserted else {
                throw BackendError.operation(String(localized: "The task is already being forked."))
            }
            let forked: ForkedSession
            do {
                defer { forkingSessions.remove(task) }
                forked = try await operations.fork(record)
            }
            AccountProvider.inherit(from: record.id, to: forked.task.id)
            if !sessions.contains(where: { $0.id == forked.task.id }) { sessions.append(forked.task) }
            refresh()
            // As this Mac's Fork starts it, but with no screen here showing it.
            try await startUnseen(forked.task.id, fresh: true)
            var answer: [String: JSONValue] = ["task": .string(forked.task.id)]
            if let warning = forked.warning { answer["warning"] = .string(warning) }
            return .object(answer)
        case "create":
            guard let project, let record = projects.first(where: { $0.id == project }), let operations = sessionOperations else {
                throw BackendError.operation(String(localized: "That project is not on this Mac any more."))
            }
            var draft = SessionDraft()
            draft.branch = args["branch"]?.string ?? ""
            draft.agent = SessionAgent(rawValue: args["cli"]?.string ?? "") ?? .claude
            draft.prompt = args["prompt"]?.string ?? ""
            let made = try await operations.create(project: record, draft: draft)
            if !sessions.contains(where: { $0.id == made.id }) { sessions.append(made) }
            if let prompt = args["prompt"]?.string, !prompt.isEmpty { launchPrompts[made.id] = prompt }
            refresh()
            // As this Mac's New Task starts it, but with no screen here showing it.
            try await startUnseen(made.id, fresh: true)
            return ["task": .string(made.id)]
        // New Project, asked for on a paired Mac: where to make it, what a folder there holds, and the project
        // itself, made and stored as this Mac's own New Project does.
        case "folders":
            let asked = args["path"]?.string ?? ProjectEditorViewModel.location(beside: projects.map(\.workspace))
            return try await .from(RemoteFolders.read(asked))
        case "detect":
            guard let path = args["path"]?.string, let api else { break }
            return try await .from(backendFactory.projects(api: api).detect(path))
        case "create-project", "clone-project":
            guard let api else { break }
            let clones = op == "clone-project"
            let body = (args.object ?? [:]).filter { RemoteProjectService.fields.contains($0.key) && (clones || $0.key != "cloneRepo") }
            guard !clones || !(body["cloneRepo"]?.string ?? "").isEmpty else { break }
            // A clone takes as long as the repository is large.
            let made: Project = try await api.request(Routes.PROJECTS, method: "POST", body: body, timeout: clones ? 30 * 60 : 120)
            applyProjectSave(made, source: .configuration)
            return try .from(made)
        // A project's settings, read and changed from a paired Mac, and the project deleted, its sessions first, as
        // its own Delete Project here does.
        case "project":
            guard let project, let record = projects.first(where: { $0.id == project }) else { break }
            return try .from(record)
        case "update-project":
            guard let project, let api else { break }
            let changed: Project = try await api.request(Routes.project(project), method: "PUT",
                                                         body: (args.object ?? [:]).filter { RemoteProjectService.changed.contains($0.key) })
            applyProjectSave(changed, source: .configuration)
            return try .from(changed)
        case "delete-project":
            guard let project, let api else { break }
            try await removeProjectSessions(project)
            let _: OperationOK = try await api.request(Routes.project(project), method: "DELETE", body: [String: String]())
            if selection == .project(project) { select(.overview) }
            projects.removeAll { $0.id == project }
            sidebarOrder = sidebarOrder.removing(project: project)
            for model in coordinator.removeMissingProjects(Set(projects.map(\.id))) { retireProject(model) }
            refresh()
            return nil
        default: break
        }
        throw BackendError.operation(String(localized: "This Mac's Cascade cannot do that."))
    }

    /// The size a session started for a paired Mac starts at here: its terminal is that size until that Mac has
    /// attached and says what it has room for (`fit-terminal`), or a screen of this Mac shows it.
    static let unseenTerminalSize = NSSize(width: 1000, height: 640)

    /// Starts a session's terminal and agent for a paired Mac, as Reattach does, but with no screen
    /// here showing it: this Mac's window stays on what it shows. Answers once it runs.
    func startUnseen(_ id: String, fresh: Bool = false) async throws {
        // A start of it under way, for another Mac or this one's: waited on, not started again.
        if let starting = startingUnseen[id] { return try await starting.value }
        let start = Task { try await startingUnseenNow(id, fresh: fresh) }
        startingUnseen[id] = start
        defer { if startingUnseen[id] == start { startingUnseen[id] = nil } }
        try await start.value
    }

    private func startingUnseenNow(_ id: String, fresh: Bool) async throws {
        let key = "task:\(id)"
        // A task a paired Mac's handover just made may be asked to start before its `tasks` event is read.
        if !sessions.contains(where: { $0.id == id }), let api, let listed: [WorkspaceSession] = try? await api.get(Routes.TASKS),
           let found = listed.first(where: { $0.id == id }), !sessions.contains(where: { $0.id == id }) {
            sessions.append(found)
        }
        guard sessions.contains(where: { $0.id == id }) else {
            throw BackendError.operation(String(localized: "That task is no longer on this Mac."))
        }
        if let terminal = terminals[key], terminal.isLive, terminal.started {
            try await terminal.waitUntilReady()
            guard terminals[key] === terminal, terminal.termID != nil else {
                throw BackendError.operation(String(localized: "The terminal changed before the task started."))
            }
            return
        }
        guard changingSessions.insert(id).inserted else {
            throw BackendError.operation(String(localized: "The task is being changed on this Mac. Try again."))
        }
        let terminal: TerminalSession
        do {
            defer { changingSessions.remove(id) }
            await terminals[key]?.stopConnecting()
            guard let record = sessions.first(where: { $0.id == id }) else {
                throw BackendError.operation(String(localized: "That task is no longer on this Mac."))
            }
            terminal = makeTerminal(record, fresh: fresh)
            terminals[key] = terminal
        }
        try await startForPeer(terminal, id: id)
    }

    private func startForPeer(_ terminal: TerminalSession, id: String, expecting agent: String? = nil) async throws {
        let key = "task:\(id)"
        // On screen here, it starts as a session shown here does; otherwise in a window never shown.
        if selection != .session(id) {
            unseenTerminals.mount(terminal, key: key, size: Self.unseenTerminalSize)
            await terminal.start()
        }
        do {
            for _ in 0..<200 {
                if let error = terminal.error { throw BackendError.operation(error) }
                guard terminals[key] === terminal, terminal.isLive else {
                    throw BackendError.operation(String(localized: "The terminal closed before the task started."))
                }
                if terminal.ready, terminal.termID != nil {
                    guard let agent else { return }
                    // The shell attaches before its startup command has taken
                    // the foreground. Wait for noteAgent to verify that launch.
                    if !terminal.checkingLaunch {
                        guard terminal.launchedAgent == agent, let group = terminal.launchedAgentForeground?.pgid,
                              group > 0 else {
                            throw BackendError.operation(String(localized: "The replacement agent didn’t take the foreground. Check Terminal."))
                        }
                        let current = try await terminal.foregroundProcess()
                        guard terminals[key] === terminal, terminal.ready, !current.atShell,
                              current.pgid == group else {
                            throw BackendError.operation(String(localized: "The replacement agent left the foreground. Check Terminal."))
                        }
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(100))
            }
            throw BackendError.operation(String(localized: "The task did not start in time."))
        } catch {
            if agent != nil, terminals[key] === terminal {
                await terminal.retireFailedLaunch()
            }
            unseenTerminals.release(key)
            throw error
        }
    }

    public func quit() async throws { try await prepareToTerminate() }

    /// Whether any session's agent is in the middle of a turn — the sidebar's working dot, or one
    /// waiting on a person. Quit stops every shell, so it asks first only then.
    public var hasRunningSessions: Bool {
        sessions.contains { session in
            guard let terminal = terminals["task:\(session.id)"] else { return false }
            return terminal.agentBusy || terminal.agentTurns.needsInput
        }
    }

    public func prepareForUpdate() async throws { try await prepareToTerminate() }

    public func cancelBrowserPresentation() { coordinator.browserDialogCoordinator.cancel() }

    /// Leaves so that the build a Run just made of this very copy can take its place. It is Quit
    /// in everything but the shells: unsaved files are asked about, and the backend stops with
    /// its forwarders, but the daemon stays for the new build to pick up, and the Run waiting in
    /// one of its terminals with it. Hence `exit`, which `terminate` would not reach this way.
    /// Asked again while it is still asking about files, it is already leaving.
    private func leaveForRelaunch() {
        guard relaunching == nil else { return }
        relaunching = Task {
            do { try await prepareToTerminate(keepingShells: true) } catch { relaunching = nil; return }
            exit(0)
        }
    }

    private func prepareToTerminate(keepingShells: Bool = false) async throws {
        unseenTerminals.releaseAll()
        let browserDialogs = coordinator.browserDialogCoordinator
        let browserWasEnabled = browserDialogs.enabled
        let picker = viewer.fileOpenCoordinator
        let pickerWasEnabled = picker.enabled
        picker.enabled = false
        browserDialogs.enabled = false
        defer { if started { browserDialogs.enabled = browserWasEnabled; picker.enabled = pickerWasEnabled } }
        let actions = diffModels.values.compactMap(\.actions)
        for action in actions { await action.suspendAndWait() }
        defer { actions.forEach { $0.resume() } }
        guard await viewer.closeDocuments() else { throw CancellationError() }
        if !keepingShells {
            for terminal in terminals.values { await terminal.stopConnecting() }
            try await terminalControl.stopExisting()
            for terminal in terminals.values { terminal.disconnect() }
        }
        // A page visited just before quitting would otherwise miss the debounced write.
        await viewer.browserHistory.flush()
        await viewer.browserBookmarks.flush()
        await stop()
    }

    private func restoreSessionTerminals() {
        for record in sessions {
            let key = "task:\(record.id)"
            _ = viewer.restore(id: key, url: record.url, title: record.title)
            if terminals[key] == nil, !continuingSessions.contains(record.id) { terminals[key] = makeTerminal(record) }
        }
    }

    public func start() async {
        if let shutdownTask { await shutdownTask.value }
        guard !started else { return }
        coordinator.browserDialogCoordinator.enabled = true
        viewer.fileOpenCoordinator.enabled = true
        coordinator.setRoutingReady(false)
        started = true
        let generation = UUID()
        startGeneration = generation
        findSurvivingShells()
        backendRuntime.onEvent = { [weak self] event in
            guard let self, self.started, self.startGeneration == generation else { return }
            self.handleBackendEvent(event)
        }
        settings?.resources.connect(platformFactory.resources(api: nil))
        coordinator.settingsCoordinator?.setActive(coordinator.settingsPresented)
        do {
            let connectedAPI = try await backendRuntime.start()
            guard started, startGeneration == generation else { return }
            api = connectedAPI
            DictationService.shared.api = connectedAPI
            DictationService.shared.voice = voice
            DictationService.shared.compose = { [weak self] request in
                guard let self else { throw PtyError.closed }
                return try await self.remoteCompose(request)
            }
            DictationService.shared.sendChat = { [weak self] target, text, files, was in
                guard let self else { throw PtyError.closed }
                try await self.sendRemoteChat(target, text: text, files: files, was: was)
            }
            DictationService.shared.resolve = { [weak self] target in
                guard let terminal = self?.terminals["task:\(target.task)"], terminal.ready, terminal.termID == target.run else { return nil }
                if target.mode == .chat { return terminal.chatInput }
                terminal.lineInput.terminal = terminal
                return terminal.lineInput
            }
            if let api {
                shell.connect(shellFactory.data(api: api)); viewer.connect(api); dashboard?.connect(backendFactory.dashboard(api: api))
                dashboard?.connectBoards(backendFactory.boards(api: api))
                usageWatch?.cancel(); usageWatch = Task { [shell] in await shell.watchUsage() }
                loadRefreshInterval()
            }
            if let api { ideWarmup.connect(backendFactory.ideWarmup(api: api)) }
            if let api {
                chatService = backendFactory.chat(api: api)
                chats.connect(chatService)
                connectRemote(backendFactory.remote(api: api))
                coordinator.newSession?.chatServiceChanged()
                coordinator.refreshRoot()
            }
            if let api { for model in projectModels.values { model.connect(backendFactory.projects(api: api), sessions: backendFactory.sessions(api: api)) } }
            if api != nil, selection == .newSession { coordinator.newSession?.update(projects: projects) }
            if let api { pullRequests?.connect(backendFactory.pullRequests(api: api)) }
            if let api { automation?.connect(backendFactory.automation(api: api)) }
            if let api { logs?.connect(backendFactory.logs(api: api)) }
            if let api { for model in historyModels.values { model.connect(baseURL: api.baseURL, service: backendFactory.history(api: api)) } }
            if let api { for model in diffModels.values { model.connect(baseURL: api.baseURL, service: backendFactory.diff(api: api)); model.actions?.connect(backendFactory.changes(api: api)) } }
            if let api {
                settings?.connect(backendFactory.settings(api: api))
                connectNotifyConfig(backendFactory.settings(api: api))
                settings?.clis.connect(backendFactory.cliSettings(api: api))
                settings?.webhooks.connect(backendFactory.automation(api: api))
                settings?.worktrees.connect(self)
                settings?.diagnostics.connect(backendFactory.diagnostics(api: api))
                settings?.resources.connect(platformFactory.resources(api: api))
                workspaceLaunch.connect(backendFactory.workspaceTargets(api: api))
                if coordinator.settingsPresented { settings?.refresh() }
                settings?.refreshCurrentSection()
                presentWelcome(firstRunOnly: true)
            }
            backendRuntime.startEvents()
        } catch {
            guard started, startGeneration == generation else { return }
            connection = "Disconnected"
            self.error = error.localizedDescription
            started = false
        }
    }

    /// Someone is looking at the main window (`AttentionMonitor`): what the shown screen reads is
    /// read again, and the backend syncs behind that read whatever of it has gone stale. Only
    /// snapshots: My Tickets is a live search, and is not run again for a glance.
    public func attend() {
        guard started, api != nil else { return }
        switch selection {
        case .overview:
            dashboard?.prs.refresh(quiet: true, look: true)
            if dashboard?.tab == .board { dashboard?.board?.attend() }
        case .pullRequests:
            pullRequests?.attend()
        case .chat:
            // A CLI may have been installed or signed in to while the app was away.
            coordinator.chatCoordinator?.model.live.refreshProviders()
        case .session:
            acknowledgeShownSession()
            viewer.active?.workspaceViewModel?.refreshPaneChatProviders()
        default: break
        }
    }

    /// Takes up the poll interval the backend goes by: how old a snapshot may be before a read
    /// syncs it, and so how often a screen someone keeps looking at is worth reading again.
    private func loadRefreshInterval() {
        guard let api else { return }
        Task { [weak self] in
            guard let values: [String: String] = try? await api.get(Routes.CONFIG), let self, self.api === api else { return }
            self.refreshInterval = TimeInterval(min(max(Int(values["poll_interval"] ?? "") ?? 60, 15), 86_400))
        }
    }

    /// Reads everything again. `look`: someone asked (the tray opened, a project was edited, the
    /// app connected), so the backend may sync behind the reads; catching up on missed events
    /// is not a look, and only reads what the backend has stored.
    public func refresh(look: Bool = true) {
        pendingRefreshEvents.removeAll()
        shell.refresh(look: look)
        shell.refreshUsage()
        dashboard?.reload(look: look)
        if look { pullRequests?.attend() } else { pullRequests?.synced() }
        if selection == .overview, dashboard?.tab == .board { dashboard?.board?.refresh() }
        if coordinator.activityVisible { logs?.refresh() }
        refreshInventory([.projects, .sessions])
    }

    private func refreshInventory(_ inventory: Set<Inventory>) {
        for item in inventory { inventoryGenerations[item] = UUID() }
        refreshPending.formUnion(inventory)
        guard refreshTask == nil, let api else { return }
        refreshTask = Task { [weak self] in
            guard let self else { return }
            defer { refreshTask = nil }
            while !refreshPending.isEmpty && !Task.isCancelled {
                let inventory = refreshPending
                refreshPending.removeAll()
                let generations = inventoryGenerations
                do {
                    async let projectRequest: [Project]? = inventory.contains(.projects) ? api.get(Routes.PROJECTS) : nil
                    async let sessionRequest: [WorkspaceSession]? = inventory.contains(.sessions) ? api.get(Routes.TASKS) : nil
                    let (snapshot, sessionSnapshot) = try await (projectRequest, sessionRequest)
                    try Task.checkCancellation()
                    // A newer request invalidates only its own inventory. Keep the other
                    // results, and let the pending set reload only what changed mid-flight.
                    let current = inventory.filter { generations[$0] == inventoryGenerations[$0] }
                    if current.contains(.projects), let snapshot {
                        if projects != snapshot { projects = snapshot; adoptProjectDestinations() }
                        for model in coordinator.removeMissingProjects(Set(snapshot.map(\.id))) { retireProject(model) }
                    }
                    if current.contains(.sessions), let sessionSnapshot, sessions != sessionSnapshot {
                        let retained = Set(sessionSnapshot.map(\.id))
                        for session in sessions where !retained.contains(session.id) {
                            workspaceLaunch.cancel(sessionID: session.id)
                        }
                        sessions = sessionSnapshot
                        readLatest(sessions: sessionSnapshot.map(\.id).filter { latestSaid["session:\($0)"] == nil })
                    }
                    restoreSessionTerminals()
                    showSelectedContext()
                    guard refreshPending.isEmpty else { continue }
                    await loadSidebar()
                    // Only sidebar-backed destinations can go stale: a project or session that
                    // the inventory no longer lists. Settings, Activity and Terminal are reached from
                    // the menu and have no sidebar row, so they must never be bounced to Dashboard.
                    // Checked against the inventory, not the rows drawn: a project and its
                    // sessions are still there while Tasks is closed, or its filters leave them out.
                    // One being removed is left to its removal, which goes to the one next to it, and then refreshes.
                    let removing = if case .session(let id) = selection { isRemoving(id) } else { false }
                    if !removing, !Self.inventoryLists(selection, projects: projects, sessions: sessions) { select(.overview) }
                    lastUpdate = Date()
                    showPendingNotificationSession()
                    // The pass is clean; what is left to say is the page tabs' store's notice, told
                    // once, after the pass so nothing here clears it: it has no screen of its own.
                    error = viewer.takeRecoveryNotice() ?? viewer.lastError
                    coordinator.setRoutingReady(started && connection == "Connected")
                } catch {
                    if !Task.isCancelled { self.error = error.localizedDescription; coordinator.setRoutingReady(false) }
                }
            }
        }
    }

    /// Batch staggered project completions without postponing refresh indefinitely during a
    /// steady stream. Events received during a read get one more batch after that read finishes.
    private func queueRefresh(_ event: ServerEvent) {
        if !pendingRefreshEvents.contains(event) { pendingRefreshEvents.append(event) }
        guard eventRefreshTask == nil else { return }
        eventRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { eventRefreshTask = nil }
            while !pendingRefreshEvents.isEmpty && !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                let events = pendingRefreshEvents
                pendingRefreshEvents.removeAll()
                await refreshSnapshots(for: events)
            }
        }
    }

    private func refreshSnapshots(for events: [ServerEvent]) async {
        // Project edits and legacy backends do not distinguish snapshot and inventory changes.
        let edited = events.contains { $0.type == "sync" && !["prs", "usage", "tickets"].contains($0.scope ?? "") }
        let reload = events.contains(where: { $0.type == "reload" })
        // Chat events were missed too: their lists and the chat on screen read again.
        if reload { resyncChats() }
        if edited || reload {
            // A project edit is someone's doing, and its snapshots want syncing again. A
            // `reload` alone only says events were missed: nobody is looking.
            refresh(look: edited)
            return
        }
        var inventory: Set<Inventory> = []
        if events.contains(where: { $0.type == "tasks" }) { inventory.insert(.sessions) }
        if !inventory.isEmpty { refreshInventory(inventory) }
        let prs = events.filter { $0.type == "sync" && $0.scope == "prs" }
        // Quiet: a sync the backend ran behind a look says so even when nothing changed, and
        // the refresh buttons are busy only for a refresh someone asked for. And not a look:
        // these reads answer the backend's own report, and one that could start a sync would
        // have each sync's report start the next.
        if !prs.isEmpty { dashboard?.prs.refresh(quiet: true); pullRequests?.synced() }
        // GitHub or Jira stopped answering the backend's syncs, or answers again.
        if events.contains(where: { $0.type == "upstream" }) { dashboard?.prs.refreshUnreachable() }
        if !prs.isEmpty || events.contains(where: { $0.type == "reviews" }) { shell.refresh() }
        if events.contains(where: { $0.type == "sync" && $0.scope == "usage" }) { shell.refreshUsage() }
        // The backend searched My Tickets again behind a look, and the answer changed.
        if events.contains(where: { $0.type == "sync" && $0.scope == "tickets" }) { dashboard?.tickets.refresh(.echo) }
        let jira = events.filter { $0.type == "jira-sync" }
        for event in jira { dashboard?.refreshBoard(event: event.id) }
    }

    public func reconnect() async {
        await stop()
        await start()
    }

    private func handleBackendEvent(_ event: BackendRuntimeEvent) {
        switch event {
        case .starting(let url):
            backendAddress = url.absoluteString
            connection = "Connecting"
        case .connected: connected()
        case .message(let event): received(event)
        case .reconnecting(let message):
            if let message { error = message }
            terminals.values.forEach { $0.agentTurns.setStreamAvailable(false) }
            connection = "Reconnecting"
            coordinator.setRoutingReady(false)
        }
    }

    private func connected() {
        guard started else { return }
        connection = "Connected"
        terminals.values.forEach { $0.agentTurns.setStreamAvailable(true) }
        refresh() // SSE has no replay IDs: refresh the snapshot on every reconnect.
        // Events missed while the stream was down include the one that ends a warm-up, so the
        // open sessions ask for their state rather than showing a run that already finished.
        ideWarmup.resync(worktrees: sessions.filter { viewer.contexts["task:\($0.id)"] != nil }.map(\.worktree))
        settings?.diagnostics.invalidate()
        // Now that it can say so: the agent hooks the person installed are brought up to date, and
        // each update comes back as a toast, since the CLI may ask them to allow it.
        if let api { Task { try? await api.updateAgentHooks() } }
        // Chat events missed while the stream was down: the lists and the chat on screen read again.
        resyncChats()
        readLatest(sessions: sessions.map(\.id))
    }

    /// Chat events were missed (a reconnect, or the backend's `reload`): the list is read again,
    /// even one whose first listing failed, and the chat on screen reads its thread again.
    private func resyncChats() {
        chats.reload()
        // A paired Mac's events came the same way: its lists and whether it answers are read again.
        remotePeers.reload()
        for chat in coordinator.openChats { chat.model.live.changed() }
        for context in viewer.contexts.values { context.workspaceViewModel?.resyncPaneChats() }
    }

    private struct LastHook: Decodable { let event: ServerEvent?; let at: Double? }

    /// A shell that outlived the app, or its connection, is attached again with its agent's hooks
    /// unheard: until its next turn, nothing would say whether it is working or at its prompt, and
    /// the chat would hold every message. The backend kept the last hook it relayed for this
    /// terminal, which is taken as if it arrived now, but for when it was heard — unless the live stream has spoken
    /// since, which is newer.
    private func replayLastHook(_ terminal: TerminalSession) async {
        guard let api, let runID = terminal.termID,
              let reply: LastHook = try? await api.get(APIClient.query(Routes.AGENT_LAST_HOOK, ["runId": runID])),
              let event = reply.event, event.runId == runID, terminal.termID == runID,
              !terminal.agentTurns.busy, !terminal.agentTurns.betweenTurns else { return }
        received(event, at: reply.at.map(Date.init(timeIntervalSince1970:)) ?? Date())
        // It says what the agent was doing, not whether it has asked anything since.
        terminal.agentTurns.promptsUnheard()
    }

    private func saveConversation(_ id: String, for session: WorkspaceSession) {
        guard let operations = sessionOperations else { return }
        Task {
            // A session moved to another agent since: this is the conversation of the one that left.
            guard sessions.first(where: { $0.id == session.id })?.cli == session.cli else { return }
            do {
                try await operations.saveAgentID(id, session: session)
                if let index = sessions.firstIndex(where: { $0.id == session.id }) { sessions[index].sessionId = id }
            } catch { self.error = String(localized: "Could not save agent session: \(error.localizedDescription)") }
        }
    }

    private func received(_ event: ServerEvent, at heard: Date = Date()) {
        // A CLI in a terminal opening a link runs the BROWSER cascade-ptyd gave it, which lands here:
        // the link opens in the panel beside that terminal, without switching to its session.
        if event.type == "terminal-open-url", let runID = event.runId, let url = event.url {
            // A shell that outlived a relaunch, in a session not opened since, has no terminal
            // here to open beside: its link goes to the default browser, as it would have
            // without Cascade, rather than nowhere.
            if let terminal = terminals.values.first(where: { $0.termID == runID }) { terminal.programOpenedLink(url) }
            else if let web = safeWebURL(url) { desktop.openBrowser(web) }
        }
        // A Run in one of this copy's terminals has rebuilt this very copy, and waits for it to
        // leave before it opens the new build.
        if event.type == "terminal-relaunch", event.pid == Int(ProcessInfo.processInfo.processIdentifier) { leaveForRelaunch() }
        if ["agent-permission", "agent-permission-done"].contains(event.type) {
            // One nothing here showed is left to the terminal by nobody.
            let unshown = event.id.map(leftPermissions.contains) == true
            receivePermission(event)
            // Whether or not a chat shows it, the agent's own prompt is up in that terminal.
            if let terminal = terminals.values.first(where: { $0.termID == event.runId }) {
                terminal.agentTurns.receivePermission(event)
                if event.type == "agent-permission-done", let id = event.id {
                    if terminal.screenAsks.offered?.id == id { terminal.screenAsks.ended(id, outcome: event.outcome, choice: event.choice) }
                    else if event.outcome == "terminal", !unshown { terminal.screenAsks.hookLeft(id) }
                }
                // Its hook tells of it after all: what was read from the screen of it goes.
                else if let offered = terminal.screenAsks.offered, offered.id != event.id { Task { await terminal.screenAsks.look() } }
            }
        }
        // A tool call of a terminal's agent, as it happens: what the Dashboard shows of it. Only its session's
        // own CLI, as for the turn hooks: another run nested in one of its tools inherits the
        // terminal's run id.
        if event.type == "agent-tool", let runID = event.runId,
           let terminal = terminals.values.first(where: { $0.termID == runID }),
           let session = sessions.first(where: { $0.id == terminal.pairKey }), event.cli == session.cli {
            terminal.agentTurns.tools.receive(event)
        }
        if ["agent-turn-start", "agent-turn-done"].contains(event.type), let runID = event.runId,
           let terminal = terminals.values.first(where: { $0.termID == runID }),
           let session = sessions.first(where: { $0.id == terminal.pairKey }), event.cli == session.cli,
           terminal.agentTurns.receive(event, at: heard) {
            if let id = event.sessionId, !id.isEmpty, id != session.sessionId { saveConversation(id, for: session) }
            if event.type == "agent-turn-done" { heardLast(event.message, session: session.id, at: heard) }
        }
        // Claude's SessionStart: the conversation changed under a running agent (`/resume`,
        // `/clear`, a compaction), or the user started one by hand, so the next resume must follow
        // it. It is not a turn, so it bypasses the tracker's turn handling. The hook itself drops a
        // nested `claude -p`, which is what makes any of this safe to believe.
        if event.type == "agent-session", let runID = event.runId, let id = event.sessionId, !id.isEmpty,
           let terminal = terminals.values.first(where: { $0.termID == runID }),
           let session = sessions.first(where: { $0.id == terminal.pairKey }), event.cli == session.cli {
            // A resume keeps its conversation, but still says the agent is up at its prompt.
            terminal.agentTurns.adopt(sessionID: id, midTurn: event.source == "compact")
            readLatest(sessions: [session.id])
            if id != session.sessionId { saveConversation(id, for: session) }
        }
        if event.type == "activity", let activity = event.event {
            shell.notifications.receiveActivity(activity, enabled: shell.activityNotify)
            if coordinator.activityVisible { logs?.refresh() }
        }
        ideWarmup.receive(event)
        receiveDevice(event)
        receiveChat(event)
        receiveRemote(event)
        receiveRemoteCommand(event)
        receiveControl(event)
        if event.type == "automations" { automation?.receive(scope: event.scope) }
        if event.type == "automation-launch", let taskID = event.taskId, let prompt = event.prompt,
           let automationID = event.automationId, let key = event.key {
            automationLaunch(.init(taskID: taskID, prompt: prompt, fresh: event.fresh ?? true, automation: event.automation ?? "",
                                   automationID: automationID, key: key, prune: event.prune ?? []))
        }
        // The account belongs to the shell. Show it as soon as the login probe finishes,
        // independently of project refreshes and their coalescing delay.
        if event.type == "sync", event.scope == "github-profile" {
            shell.refreshProfile()
            return
        }
        if event.type == "config" { settings?.refresh(); loadRefreshInterval() }
        if ["sync", "jira-sync", "activity", "config", "reload"].contains(event.type) { settings?.diagnostics.invalidate() }
        if ["sync", "jira-sync", "tasks", "reviews", "reload", "upstream"].contains(event.type) { queueRefresh(event) }
    }

    /// Marked shown when it goes up, not when it is finished: a welcome that was seen and
    /// abandoned must not come back on every launch. One still up from before a restart is
    /// only handed the new backend.
    var canPresentWelcome: Bool { api != nil && (coordinator.welcomeModel != nil || coordinator.canPresent) }
    func presentWelcome(firstRunOnly: Bool) {
        guard let api else { return }
        if let model = coordinator.welcomeModel { model.connect(backendFactory.cliSettings(api: api)); return }
        guard !firstRunOnly || !welcomeStore.shown, coordinator.presentWelcome({ welcomeFactory.welcome() }) else { return }
        welcomeStore.shown = true
        coordinator.welcomeModel?.connect(backendFactory.cliSettings(api: api))
    }

    public func stop() async {
        viewer.fileOpenCoordinator.enabled = false
        if let shutdownTask { await shutdownTask.value; return }
        coordinator.browserDialogCoordinator.enabled = false
        started = false
        startGeneration = UUID()
        backendRuntime.onEvent = { _ in }
        coordinator.setRoutingReady(false)
        let task = Task { await finishStop() }
        shutdownTask = task
        await task.value
        shutdownTask = nil
    }

    private func finishStop() async {
        await backendRuntime.stopEvents()
        eventRefreshTask?.cancel()
        usageWatch?.cancel(); usageWatch = nil
        sidebarMove?.cancel(); sidebarMove = nil
        await eventRefreshTask?.value
        eventRefreshTask = nil
        pendingRefreshEvents.removeAll()
        terminals.values.forEach { $0.agentTurns.setStreamAvailable(false) }
        workspaceLaunch.stop()
        for model in diffModels.values { await model.actions?.suspendAndWait() }
        refreshTask?.cancel()
        await refreshTask?.value
        refreshTask = nil
        refreshPending.removeAll()
        await shell.stop()
        await dashboard?.stop()
        // The Board tab's board idles with the backend gone, keeping its filters for the next one.
        dashboard?.connectBoards(nil)
        pullRequests?.connect(nil)
        await automation?.stop()
        await logs?.stop()
        await settings?.stop()
        await coordinator.welcomeModel?.stop()
        for model in projectModels.values {
            model.connect(nil, sessions: nil)
        }
        await viewer.stop()
        ideWarmup.connect(nil)
        chats.connect(nil)
        chatService = nil
        connectRemote(nil)
        coordinator.newSession?.chatServiceChanged()
        for model in buildModels.values { model.disconnect() }
        buildModels.removeAll()
        // The backend stops its simulators' streams itself as it stops.
        for model in simulatorModels.values { model.retire() }
        simulatorModels.removeAll()
        for model in diffModels.values { model.disconnect() }
        diffModels.removeAll()
        for model in historyModels.values { model.hide() }
        historyModels.removeAll()
        changesAsked.removeAll()
        await backendRuntime.stop()
        api = nil
    }
}

/// Settings → Worktrees' list of the worktree folder's worktrees no session works in, which go to
/// the backend alone.
extension AppViewModel: ExistingWorktreeManaging {
    /// The worktrees in the worktree folder (`~/.cascade/worktrees`, or the custom one) no session
    /// works in, in the sidebar's order of projects, then what no project claims. A session's
    /// worktree is the session's: it goes when the session is removed, never from this list. The
    /// backend says which project claims each, and its word stands even for a project the app has
    /// not read yet.
    func existingWorktrees() async throws -> [ExistingWorktree] {
        guard let api else { throw BackendError.operation(String(localized: "Cascade isn’t connected to its backend.")) }
        struct Shared: Decodable, Sendable {
            let path: String; let branch: String; let repo: String
            let projectId: String?; let projectName: String?; let workspace: String?
            /// The backend's word that a session works in it, a stale path of one included.
            let inUse: Bool
        }
        let shared: [Shared] = try await api.get(Routes.WORKTREES_SHARED)
        let order = projects.map(\.id)
        let rank = { (id: String?) in id.flatMap { order.firstIndex(of: $0) } ?? (id == nil ? Int.max : order.count) }
        let claimed = sessionFolders()
        return shared.filter { !$0.inUse && !Self.claims(claimed, $0.path) }.map { tree in
            ExistingWorktree(path: tree.path, branch: tree.branch, projectID: tree.projectId,
                             project: projects.first { $0.id == tree.projectId }?.name ?? tree.projectName ?? "",
                             workspace: tree.workspace ?? "", repo: tree.repo)
        }.enumerated().sorted {
            // A project's rows stay together even among projects the app has not read yet.
            (rank($0.element.projectID), $0.element.projectID ?? "", $0.offset) < (rank($1.element.projectID), $1.element.projectID ?? "", $1.offset)
        }.map(\.element)
    }

    func worktreeSizes(of paths: [String]) async throws -> [String: Int64] {
        guard let api else { throw BackendError.operation(String(localized: "Cascade isn’t connected to its backend.")) }
        return try await api.request(Routes.WORKTREES_SHARED_SIZES, method: "POST", body: ["paths": paths])
    }

    /// Only a worktree no session works in: one a session took since the list was read is refused,
    /// never removed from under it.
    func removeWorktree(_ worktree: ExistingWorktree) async throws {
        guard let api else { throw BackendError.operation(String(localized: "Cascade isn’t connected to its backend.")) }
        guard !Self.claims(sessionFolders(), worktree.path) else {
            throw BackendError.operation(String(localized: "A session works in this worktree. Remove the session instead."))
        }
        if worktree.projectID != nil, !worktree.workspace.isEmpty {
            struct Payload: Encodable, Sendable { let path: String; let worktree: String; let force: Bool }
            let _: OperationOK = try await api.request(Routes.WORKTREE_REMOVE, method: "POST", body:
                Payload(path: worktree.workspace, worktree: worktree.path, force: true))
        } else {
            let _: OperationOK = try await api.request(Routes.WORKTREE_LEFTOVER_REMOVE, method: "POST", body: ["path": worktree.path])
        }
    }

    /// Every session's worktree, resolved and looked for once per read rather than once per row.
    private func sessionFolders() -> [(path: String, gone: Bool)] {
        sessions.filter { !$0.worktree.isEmpty }.map { session in
            let stored = SessionRemovalPlan.path(session.worktree)
            return (stored, !FileManager.default.fileExists(atPath: stored))
        }
    }

    /// The app's own check beside the backend's `inUse`, by the same rule: a session's worktree is
    /// this folder, or a folder no longer there with the same project folder and worktree names.
    private static func claims(_ sessions: [(path: String, gone: Bool)], _ worktree: String) -> Bool {
        let folder = SessionRemovalPlan.path(worktree)
        let place = { (path: String) in URL(fileURLWithPath: path).pathComponents.suffix(2) }
        return sessions.contains { $0.path == folder || ($0.gone && place($0.path) == place(folder)) }
    }
}
