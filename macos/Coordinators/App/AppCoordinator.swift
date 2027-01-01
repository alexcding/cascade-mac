import Foundation
import Observation

/// The window's coordinator. Owns the sidebar selection, the current `root` destination
/// it maps to, the child coordinators behind each screen, and app-wide presentations.
/// Follows record-ios: route -> model-bearing destination -> `Destination.controller`.
@MainActor @Observable final class AppCoordinator: Coordinatable {
    var root: Destination = .none
    /// The sidebar column is collapsed (`MainSplitViewController`): the toolbar shows its toggle alone.
    var sidebarCollapsed = false
    @ObservationIgnored var action: ((Action) -> Void)?

    struct Sheet: Identifiable {
        enum Destination {
            case newProject(ProjectEditorViewModel)
            /// A paired Mac's project's settings (`RemoteProjectSettingsController`).
            case remoteProject(ProjectEditorViewModel)
            case welcome(WelcomeViewModel)
        }
        let id: UUID
        let destination: Destination

        @MainActor func retire() {
            switch destination {
            case .newProject(let model), .remoteProject(let model): model.retire()
            case .welcome(let model): model.retire()
            }
        }

        @MainActor var canDismiss: Bool {
            switch destination {
            case .newProject(let model), .remoteProject(let model): !model.busy
            case .welcome(let model): !model.busy
            }
        }
    }

    private(set) var sheet: Sheet?
    /// The search panel's model while it is up.
    private(set) var search: ThreadSearchViewModel?
    struct RestartConfirmation: Identifiable {
        let id = UUID()
        let perform: () -> Void
    }
    private(set) var restartConfirmation: RestartConfirmation?

    /// Removing a session is a system confirmation, not a sheet of ours: the plan loads first
    /// (`preparing`), the dialog asks (`confirming`), and the work runs with the dialog already
    /// gone (`removing`). A failure at either end becomes an alert.
    struct RemovalRequest: Identifiable {
        enum Phase { case preparing, confirming, removing }
        let id: UUID
        let model: SessionRemovalViewModel
        var phase: Phase
    }
    struct RemovalFailure: Identifiable {
        let id = UUID()
        let message: String
    }
    private(set) var removal: RemovalRequest?
    private(set) var removalFailure: RemovalFailure?
    var canPresent: Bool {
        sheet == nil && restartConfirmation == nil && removal == nil && removalFailure == nil && !browserDialogCoordinator.isPresenting && !documentCloseCoordinator.isPresenting && !fileOpenCoordinator.isPresenting && !hasDocumentPresentation() && !projectCoordinators.values.contains { $0.isPresenting }
    }
    /// Deep links also wait for the Activity Clear confirmation. That sheet belongs to the Settings
    /// window, so it holds back routing without disabling the main window's commands.
    var canRoute: Bool { canPresent && logsCoordinator?.isPresenting != true }
    @ObservationIgnored var hasDocumentPresentation: () -> Bool = { false }
    @ObservationIgnored private let factory: any CreationFlowFactory
    @ObservationIgnored private let workspaceFactory: any WorkspaceFeatureFactory
    private(set) var selection: SidebarDestination
    @ObservationIgnored let selectionStore: any SidebarSelectionPersisting
    @ObservationIgnored weak var rootRuntime: (any RootCoordinating)?
    @ObservationIgnored var rootBindingID = UUID()
    @ObservationIgnored let router: any DeepLinkRouting
    @ObservationIgnored let projectCoordinatorFactory: any ProjectCoordinatorFactory
    @ObservationIgnored let canOpenExternalRoute: () -> Bool
    var projectCoordinators: [String: ProjectCoordinator] = [:]
    /// One per live workspace context, matched by the context object: ids change on promotion.
    var workspaceCoordinators: [SessionWorkspaceCoordinator] = []
    @ObservationIgnored weak var workspaceRuntime: (any WorkspaceCoordinating)?
    struct WeakProjectRuntime { weak var runtime: (any ProjectCoordinating)? }
    @ObservationIgnored var projectRuntimes: [String: WeakProjectRuntime] = [:]
    /// The sidebar and root placeholders bind to this; `makeRoot` installs it.
    var rootModel: RootViewModel?
    var appearance = AppAppearance.system {
        didSet {
            guard oldValue != appearance else { return }
            projectsHomeCoordinator?.model.appearance = appearance
        }
    }
    var projectsHomeCoordinator: ProjectsHomeCoordinator?
    var pullRequestsCoordinator: PullRequestsCoordinator?
    var automationCoordinator: AutomationCoordinator?
    /// The chat on screen, while one is selected (`syncChatCoordinator`).
    var chatCoordinator: ChatCoordinator?
    /// The chats opened before it, the one left last first.
    @ObservationIgnored var keptChats: [ChatCoordinator] = []
    @ObservationIgnored weak var chatRuntime: (any ChatCoordinating)?
    /// New Task, at the top of the sidebar: a project's own Start, on the project picked there.
    var newSessionCoordinator: NewSessionCoordinator? { didSet { refreshRoot() } }
    var newSession: NewSessionViewModel? { newSessionCoordinator?.model }
    var logsCoordinator: LogsCoordinator?
    var settingsCoordinator: SettingsCoordinator?
    /// Whether the Settings window is on screen. Settings is its own window, not a selection,
    /// so this is what its coordinator's activity and `canPresent` follow.
    private(set) var settingsPresented = false
    /// Whether the Settings window is the key window: the font-size keys drive its sliders then.
    var settingsFocused = false
    /// Opens the Settings window; the app installs it, since only a view can reach the action.
    @ObservationIgnored var presentSettingsWindow: () -> Void = {}
    /// Activity is a section of the Settings window, so it is on screen only while both hold.
    var activityVisible: Bool { settingsPresented && settingsCoordinator?.model.section == .activity }
    func presentActivity() {
        settingsCoordinator?.model.section = .activity
        presentSettingsWindow()
    }
    /// The Settings window came on screen or left it.
    func setSettingsPresented(_ value: Bool) {
        settingsPresented = value
        if !value { settingsFocused = false; logsCoordinator?.endPresentation() }
        settingsCoordinator?.setActive(value)
    }
    var trayCoordinator: TrayCoordinator?
    var notificationCoordinator: NotificationCoordinator?
    let browserDialogCoordinator: BrowserDialogCoordinator
    let documentCloseCoordinator: EditorCloseCoordinator
    let fileOpenCoordinator: FileOpenCoordinator
    @ObservationIgnored var pendingDeepLink: DeepLink?
    @ObservationIgnored var routingReady = false
    var routingError: String?

    init(factory: any CreationFlowFactory, selectionStore: any SidebarSelectionPersisting = TransientSidebarSelectionStore(),
         workspaceFactory: any WorkspaceFeatureFactory = NativeWorkspaceFeatureFactory(),
         router: any DeepLinkRouting = CascadeRouter(),
         projectCoordinatorFactory: any ProjectCoordinatorFactory = NativeProjectCoordinatorFactory(),
         documentCloseCoordinator: EditorCloseCoordinator = EditorCloseCoordinator(),
         browserDialogCoordinator: BrowserDialogCoordinator = BrowserDialogCoordinator(),
         fileOpenCoordinator: FileOpenCoordinator = FileOpenCoordinator(),
         canOpenExternalRoute: @escaping () -> Bool = { true }) {
        self.factory = factory; self.selectionStore = selectionStore
        self.workspaceFactory = workspaceFactory
        self.router = router; self.projectCoordinatorFactory = projectCoordinatorFactory
        self.canOpenExternalRoute = canOpenExternalRoute
        self.documentCloseCoordinator = documentCloseCoordinator
        self.browserDialogCoordinator = browserDialogCoordinator
        self.fileOpenCoordinator = fileOpenCoordinator
        selection = selectionStore.load() ?? .overview
        documentCloseCoordinator.presentationEnded = { [weak self] in self?.schedulePendingDeepLink() }
        browserDialogCoordinator.canPresent = { [weak self] in
            guard let self else { return false }
            return canPresent && canOpenExternalRoute()
        }
        browserDialogCoordinator.presentationEnded = { [weak self] in self?.schedulePendingDeepLink() }
        fileOpenCoordinator.canPresent = { [weak self] in
            guard let self else { return false }
            return canPresent && canOpenExternalRoute()
        }
        fileOpenCoordinator.presentationEnded = { [weak self] in self?.schedulePendingDeepLink() }
        // Removal sheets may legitimately ask to save documents. Only the file
        // picker reservation blocks this nested document-close operation.
        documentCloseCoordinator.canPresent = { [weak fileOpenCoordinator] in fileOpenCoordinator?.isPresenting == false }
    }

    func navigate(to destination: SidebarDestination) {
        if selection != destination {
            projectCoordinator?.endPresentation(); projectsHomeCoordinator?.model.cancelActions()
            switch destination { case .session, .terminal: WorkspaceSwitchSignpost.begin(); default: break }
        }
        routingError = nil
        // The backend syncs snapshots when they are read stale, so arriving is what refreshes them.
        let arriving = destination == .overview && selection != destination
        selection = destination
        if arriving { projectsHomeCoordinator?.model.reload() }
        projectsHomeCoordinator?.model.onScreen = destination == .overview
        selectionStore.save(destination)
        rootRuntime?.activateRootDestination()
        refreshRoot()
        // A session with no workspace to show ends its switch here rather than in the deck.
        if shownDeckWorkspace == nil { WorkspaceSwitchSignpost.endAfterCommit() }
    }

    func navigate(to route: Route) {
        switch route {
        case .destination(let destination): navigate(to: destination)
        case .projectBoard(let id):
            // A project's board is Projects' Board tab, narrowed to that project.
            navigate(to: SidebarDestination.overview)
            projectsHomeCoordinator?.model.selectProject(id)
            projectsHomeCoordinator?.model.selectTab(.board)
        }
    }

    /// The selection's destination, built from whichever child coordinator serves it.
    func makeDestination(for route: Route) -> Destination {
        guard case .destination(let destination) = route else { return .none }
        switch destination {
        case .newSession:
            return newSession.map(Destination.newSession) ?? .unavailable(title: String(localized: "New Task"), message: String(localized: "Connect to start sessions."))
        case .overview:
            return projectsHomeCoordinator.map(Destination.projectsHomeCoordinator) ?? .unavailable(title: String(localized: "Dashboard"), message: String(localized: "Connect to load the dashboard."))
        case .pullRequests:
            return pullRequestsCoordinator.map(Destination.pullRequestsCoordinator) ?? .unavailable(title: String(localized: "Pull Requests"), message: String(localized: "Connect to load pull requests."))
        case .automation:
            return automationCoordinator.map(Destination.automationCoordinator) ?? .unavailable(title: String(localized: "Automation"), message: String(localized: "Connect to load automations."))
        case .project(let id):
            return projectCoordinators[id].map(Destination.projectCoordinator) ?? .unavailable(title: rootModel?.title ?? String(localized: "Project"), message: String(localized: "Connect to load this project."))
        case .chat:
            if let chat = chatCoordinator, chat.destination == destination { return .chatCoordinator(chat) }
            return .unavailable(title: rootModel?.title ?? String(localized: "Chat"), message: String(localized: "Connect to load this chat."))
        case .remoteChat:
            if let chat = chatCoordinator, chat.destination == destination { return .chatCoordinator(chat) }
            return .unavailable(title: rootModel?.title ?? String(localized: "Chat"),
                                message: String(localized: "The other Mac has not answered yet. Open Settings → Remote to look for it."))
        case .remoteSession(let peer, let session):
            if let model = rootRuntime?.remoteTerminal(peer: peer, session: session) { return .remoteTerminal(model) }
            return .unavailable(title: rootModel?.title ?? String(localized: "Session"),
                                message: String(localized: "The other Mac has not answered yet. Open Settings → Remote to look for it."))
        // A workspace selection shows its coordinator once the viewer has activated the
        // context and a coordinator is bound to it; until then, the root placeholder.
        case .terminal:
            return activeWorkspaceCoordinator.map(Destination.sessionWorkspaceCoordinator)
                ?? rootModel.map(Destination.terminal) ?? .none
        case .session(let id):
            return activeWorkspaceCoordinator.map(Destination.sessionWorkspaceCoordinator)
                ?? rootModel.map { .session(id: id, $0) } ?? .none
        }
    }

    /// The workspace in view, for the Product menu.
    var activeWorkspaceModel: SessionWorkspaceViewModel? { activeWorkspaceCoordinator?.model }

    private var activeWorkspaceCoordinator: SessionWorkspaceCoordinator? {
        guard let context = rootModel?.viewer.active else { return nil }
        return workspaceCoordinator(for: context)
    }

    /// The connection error the root model scopes to the current selection, and its remedy.
    var connectionError: String? { rootModel?.error }
    func reconnect() { handle(.root(.reconnect)) }

    /// Child coordinators arrive after the selection is restored, and a workspace's
    /// coordinator after its context is activated, so `root` is rebuilt whenever the
    /// selection or the set of children changes.
    func refreshRoot() {
        pruneWorkspaces()
        syncChatCoordinator()
        let next = makeDestination(for: .destination(selection))
        if root != next { root = next }
    }

    func handle(_ action: Action) {
        switch action {
        case .root(let action): handle(action)
        case .workspace(let action, let context): handleWorkspace(action, in: context)
        case .projectEvent(let event, let id): handleProjectEvent(event, projectID: id)
        case .dashboard, .logs, .settings, .project:
            self.action?(action) // Screen actions belong to their child coordinators.
        }
    }

    private func cancelPageActions() {
        settingsCoordinator?.cancelNavigation()
        projectsHomeCoordinator?.model.cancelActions()
        logsCoordinator?.model.cancelActions()
    }

    /// `workspaces`: the projects' own folders, newest last; a new project's folder is offered beside them.
    func presentNewProject(service: any ProjectService, workspaces: [String] = [], didSave: @escaping (Project) -> Void) {
        guard canPresent else { return }
        let model = factory.projectEditor(project: nil, service: service)
        model.location = ProjectEditorViewModel.location(beside: workspaces)
        presentNewProject(model, didSave: didSave)
    }

    /// New Project on a paired Mac, which says itself where the folder is offered.
    func presentNewRemoteProject(service: RemoteProjectService, didSave: @escaping (Project) -> Void) {
        guard canPresent else { return }
        presentNewProject(factory.remoteProjectEditor(service: service), didSave: didSave)
    }

    /// A paired Mac's project's settings, as read from it: closed once saved or deleted there.
    func presentRemoteProjectSettings(project: Project, service: RemoteProjectService, done: @escaping (ProjectEditorViewModel.Action) -> Void) {
        guard canPresent else { return }
        cancelPageActions()
        let id = UUID(), model = factory.remoteProjectSettings(project: project, service: service)
        model.onAction = { [weak self] action in
            if case .requestDeletion = action { return }
            guard self?.complete(id) == true else { return }
            done(action)
        }
        sheet = Sheet(id: id, destination: .remoteProject(model))
    }

    private func presentNewProject(_ model: ProjectEditorViewModel, didSave: @escaping (Project) -> Void) {
        cancelPageActions()
        let id = UUID()
        model.onAction = { [weak self] action in
            guard case .saved(let project) = action, self?.complete(id) == true else { return }
            didSave(project)
        }
        sheet = Sheet(id: id, destination: .newProject(model))
    }

    /// The first-run welcome, or a rerun from Settings. Returns whether it went up, so the
    /// caller records it as shown only when the user actually saw it.
    @discardableResult func presentWelcome(_ makeModel: () -> WelcomeViewModel) -> Bool {
        guard canPresent else { return false }
        cancelPageActions()
        let id = UUID()
        let model = makeModel()
        model.onAction = { [weak self] action in
            guard let self, sheet?.id == id else { return }
            switch action {
            case .finished: _ = complete(id)
            }
        }
        sheet = Sheet(id: id, destination: .welcome(model))
        return true
    }
    var welcomeModel: WelcomeViewModel? {
        if case .welcome(let model) = sheet?.destination { model } else { nil }
    }

    /// The sidebar's Search, floating over the main window (`ThreadSearchPanelController`): a
    /// session or chat picked goes as its sidebar row would. Asked again while it is up, it closes.
    func presentSearch(_ items: [ThreadSearchItem]) {
        if let search { search.retire(); self.search = nil; return }
        guard canPresent, sheet == nil else { return }
        let model = ThreadSearchViewModel(items: items, contentSearch: { [weak rootModel] query in
            await rootModel?.searchContent(query) ?? []
        })
        model.onAction = { [weak self, weak model] action in
            guard let self, let model, search === model else { return }
            model.retire()
            search = nil
            if case .open(let destination, let inConversation) = action {
                discardQueuedDeepLink()
                navigate(to: destination)
                if case .session(let session) = destination {
                    if inConversation { rootRuntime?.showSessionInChat(session) }
                    rootRuntime?.focusSession(session)
                }
            }
        }
        search = model
    }

    func dismissSheet(id: UUID) {
        guard sheet?.id == id, sheet?.canDismiss == true else { return }
        _ = complete(id)
    }

    /// Checks the worktree first, so the dialog can state exactly what goes before it asks.
    func presentRemoval(_ makeModel: () -> SessionRemovalViewModel?) {
        guard canPresent, let model = makeModel(), !model.retired, !model.completed else { return }
        cancelPageActions()
        let id = UUID()
        model.onAction = { [weak self] action in
            guard let self, case .removed(let sessions) = action, removal?.id == id else { return }
            if case .session(let selected) = selection, sessions.contains(where: { $0.id == selected }) {
                navigate(to: .overview)
            }
        }
        removal = RemovalRequest(id: id, model: model, phase: .preparing)
        Task { [weak self] in
            await model.load()
            guard let self, let request = removal, request.id == id, request.phase == .preparing else { return }
            guard model.plan != nil, !model.retired else { return endRemoval(id, failure: model.error) }
            removal?.phase = .confirming
        }
    }

    /// Cancel, or a preparation that produced nothing. Refused once removal is under way.
    func cancelRemoval(id: UUID) {
        guard let request = removal, request.id == id, request.phase != .removing else { return }
        endRemoval(id, failure: nil)
    }

    func confirmRemoval(id: UUID) {
        guard let request = removal, request.id == id, request.phase == .confirming, request.model.canRemove else { return }
        removal?.phase = .removing
        Task { [weak self] in
            await request.model.remove()
            guard let self, removal?.id == id else { return }
            endRemoval(id, failure: request.model.completed ? nil : request.model.error)
        }
    }

    func dismissRemovalFailure(id: UUID) {
        guard removalFailure?.id == id else { return }
        removalFailure = nil
        schedulePendingDeepLink()
    }

    private func endRemoval(_ id: UUID, failure: String?) {
        guard let request = removal, request.id == id else { return }
        removal = nil
        request.model.retire()
        if let failure { removalFailure = RemovalFailure(message: failure) } else { schedulePendingDeepLink() }
    }

    /// Run is the build's to decide (`BuildWorkspaceViewModel.runRequested`): the saved destination,
    /// a pick not saved yet, or the lists' first. A Run that does not start says why under the
    /// scheme, and the run destination menu is where another is picked.
    func runBuild(_ makeModel: () -> BuildWorkspaceViewModel?) {
        guard canPresent, let runtime = makeModel() else { return }
        let model = workspaceFactory.buildDestination(runtime: runtime)
        guard !model.retired else { return }
        Task {
            await model.start()
            model.retire()
        }
    }

    /// The run destination menu's lists, from the session's build, made for it if Run has not yet:
    /// what the backend keeps, asked for once with selecting the session. The menu's Refresh asks
    /// again, for a device plugged in since.
    func prepareRunDestinations(_ makeModel: () -> BuildWorkspaceViewModel?) {
        guard canPresent, let runtime = makeModel() else { return }
        runtime.warmDestinations()
    }

    func presentRestart(perform: @escaping () -> Void) {
        guard canPresent else { return }
        cancelPageActions()
        restartConfirmation = RestartConfirmation(perform: perform)
    }

    func dismissRestart(id: UUID) {
        if restartConfirmation?.id == id { restartConfirmation = nil; schedulePendingDeepLink() }
    }

    func confirmRestart(id: UUID) {
        guard let confirmation = restartConfirmation, confirmation.id == id else { return }
        restartConfirmation = nil
        confirmation.perform()
        schedulePendingDeepLink()
    }

    private func complete(_ id: UUID) -> Bool {
        guard let sheet, sheet.id == id else { return false }
        self.sheet = nil
        sheet.retire()
        schedulePendingDeepLink()
        return true
    }
}
