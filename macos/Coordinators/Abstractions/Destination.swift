import AppKit

/// Every place the app can show, across all coordinators. A destination holds either a
/// view model or a child coordinator; `controller` is the one place screens are built from them.
enum Destination: Hashable {
    // MARK: App-level destinations (child coordinators)

    case projectsHomeCoordinator(ProjectsHomeCoordinator)
    case pullRequestsCoordinator(PullRequestsCoordinator)
    case automationCoordinator(AutomationCoordinator)
    case projectCoordinator(ProjectCoordinator)
    case sessionWorkspaceCoordinator(SessionWorkspaceCoordinator)
    case chatCoordinator(ChatCoordinator)

    // MARK: Screen destinations (view models)

    case dashboard(ProjectsHomeViewModel, ShellStore)
    case pullRequests(PullRequestsViewModel)
    case automation(AutomationViewModel)
    case newSession(NewSessionViewModel)
    case logs(LogsViewModel)
    case project(ProjectPageViewModel)
    case sessionWorkspace(SessionWorkspaceViewModel, WorkspaceContext)
    case chat(ChatViewModel)
    case remoteTerminal(RemoteTerminalModel)

    // MARK: Root placeholders; the root model resolves their live state

    case terminal(RootViewModel)
    case session(id: String, RootViewModel)
    case unavailable(title: String, message: String)

    // MARK: Empty state

    case none
}

// MARK: - Native screens

@MainActor
extension Destination {
    /// The screen's controller: made as it is gone to, freed as another is. A workspace is in the window's deck (`SessionWorkspaceDeck`).
    var controller: (() -> NSViewController)? {
        switch self {
        case .projectsHomeCoordinator(let coordinator): { ProjectsHomeController(model: coordinator.model, shell: coordinator.shell) }
        case .dashboard(let model, let shell): { ProjectsHomeController(model: model, shell: shell) }
        case .pullRequestsCoordinator(let coordinator): { PullRequestsController(model: coordinator.model) }
        case .pullRequests(let model): { PullRequestsController(model: model) }
        case .automationCoordinator(let coordinator): coordinator.root.controller
        case .automation(let model): { AutomationController(model: model) }
        case .projectCoordinator(let coordinator): { ProjectController(coordinator: coordinator) }
        case .chatCoordinator(let coordinator): { ChatStage(coordinator) }
        case .newSession(let model): { NewSessionController(model) }
        case .remoteTerminal(let model): { RemoteTerminalController(model) }
        case .terminal(let root): { RootTerminalPlaceholderController(model: root) }
        case .session(let id, let root): { RootSessionPlaceholderController(id: id, model: root) }
        case .unavailable(_, let message): { MessageController(message) }
        // A chat and a project are their coordinators'; Activity is the Settings window's (`LogsController`).
        case .logs, .project, .chat, .sessionWorkspaceCoordinator, .sessionWorkspace, .none: nil
        }
    }

    /// Whether another destination is another screen, or this one still.
    /// Every chat is the one screen, which holds the last until the next is drawn.
    var screenID: AnyHashable? {
        if case .chatCoordinator = self { return "chat" }
        return controller == nil ? nil : AnyHashable(self)
    }
}

// MARK: - Toolbar

@MainActor
extension Destination {
    /// What this destination shows in the window's toolbar, from the same models as `view()`. A
    /// child coordinator's screens share their coordinator's toolbar, so its screens have none.
    var windowToolbar: WindowToolbar {
        switch self {
        case .projectsHomeCoordinator(let coordinator):
            // The page's name leads: its lists and their filters are all on the page itself.
            return WindowToolbar(
                leading: [.title(String(localized: "Dashboard"))],
                // Offline, or while another sheet is up, it would do nothing, so it says so.
                trailing: [.words("dashboard-new-project", String(localized: "New Project"), symbol: "plus",
                                  enabled: coordinator.canCreateProject(), priority: .high) { _ in coordinator.newProject() }])
        case .pullRequestsCoordinator:
            // The page's name leads; its search, filters and Refresh are the page's own.
            return WindowToolbar(leading: [.title(String(localized: "Pull Requests"))])
        case .automationCoordinator(let coordinator):
            return coordinator.root.windowToolbar
        case .automation(let model):
            // The page's name leads, or the way back to it from an open pipeline; New trails it. The
            // search sits on the page, over the table it narrows.
            let new = WindowToolbarItem.words("automation-new", String(localized: "New Automation"), symbol: "plus", help: String(localized: "New automation"),
                                              priority: .high) { AutomationNewMenu(model: model).drop(under: $0) }
            if model.draft != nil {
                return WindowToolbar(leading: [.words("automation-back", String(localized: "Automations"), symbol: "chevron.left",
                                                       help: String(localized: "Back to all automations")) { _ in model.close() }], trailing: [new])
            }
            return WindowToolbar(leading: [.title(String(localized: "Automations"))], trailing: [new])
        case .projectCoordinator(let coordinator):
            // The project's name.
            return WindowToolbar(leading: [.title(coordinator.model.project.name)])
        case .sessionWorkspaceCoordinator(let coordinator):
            return SessionWorkspaceToolbar(context: coordinator.context, model: coordinator.model).toolbar
        case .chatCoordinator(let coordinator):
            // The chat's title alone. The message box says which agent answers.
            return WindowToolbar(leading: [.title(coordinator.model.title, help: coordinator.model.cwd)])
        case .remoteTerminal(let model):
            // The session, and the Mac it runs on; Terminal / Chat as for a session here.
            var toolbar = WindowToolbar(leading: [.title(String(localized: "\(model.title) · \(model.macName)"))])
            if model.canShowChat {
                toolbar.trailing = [.agentMode(showsChat: model.showsChat, of: ObjectIdentifier(model)) { model.setChatShown($0) }]
            }
            if model.browserRead != nil {
                // Its tabs are in the context pane, as a session's here are.
                let shown = model.showsPane
                let label = shown ? String(localized: "Hide Context Pane") : String(localized: "Show Context Pane")
                toolbar.pane = [.paneControls([.init(id: "pane-visibility", label: label, symbol: "sidebar.right", width: PaneControls.toggleWidth) { model.setPaneShown(!model.showsPane) }])]
            }
            return toolbar
        case .terminal(let root), .session(_, let root):
            return WindowToolbar(leading: [.title(root.title)])
        case .unavailable(let title, _):
            return WindowToolbar(leading: [.title(title)])
        case .newSession:
            return WindowToolbar(leading: [.title(String(localized: "New Task"))])
        case .dashboard, .pullRequests, .logs, .project, .sessionWorkspace, .chat, .none:
            return .empty
        }
    }
}

// MARK: - Identity

// Destinations compare their payloads by identity, never by state.
extension ProjectsHomeViewModel: HashableObject {}
extension PullRequestsViewModel: HashableObject {}
extension AutomationViewModel: HashableObject {}
extension NewSessionViewModel: HashableObject {}
extension LogsViewModel: HashableObject {}
extension ProjectPageViewModel: HashableObject {}
extension SessionWorkspaceViewModel: HashableObject {}
extension ChatViewModel: HashableObject {}
extension RootViewModel: HashableObject {}
extension ShellStore: Hashable {
    nonisolated public static func == (lhs: ShellStore, rhs: ShellStore) -> Bool { lhs === rhs }
    nonisolated public func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}
extension WorkspaceContext: HashableObject {}
