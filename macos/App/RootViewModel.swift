import Foundation
import Observation

@MainActor struct RootState {
    var selection: SidebarDestination = .overview
    /// The row the sidebar shows selected, which can be a project's while its page or the New Task
    /// it opened is on screen.
    var sidebarSelection: SidebarDestination = .overview
    var entries: [SidebarEntry] = []
    /// Every session in sidebar order, folded sections' included: what the number keys count.
    var sessionOrder: [String] = []
    var pinnedIDs: Set<String> = []
    var projects: [Project] = []
    var sessions: [WorkspaceSession] = []
    var projectModels: [String: ProjectPageViewModel] = [:]
    var dashboard: ProjectsHomeViewModel?
    var logs: LogsViewModel?
    var settings: SettingsViewModel?
    var error: String?
    var canCreateProject = false
    var canCreateSession = false
    var canRefresh = false
    var gitClientLabel: String?
    /// Every chat the store holds, and whether it has been read yet.
    var chats: [ChatThreadShell] = []
    var chatsLoaded = false
    /// The paired Macs' chats and sessions, each by its `.remoteChat` or `.remoteSession`
    /// destination, with its title.
    var remoteTitles: [SidebarDestination: String] = [:]
}

@MainActor protocol RootServing: AnyObject {
    func rootState() -> RootState
    /// A name for the session from what it is about now, written by its agent's CLI; not saved.
    func suggestSessionName(_ id: String) async throws -> String
    /// The sessions and chats whose conversations hold every word, each with its words in context.
    func searchContent(_ query: String) async -> [ThreadSearchHit]
}

extension RootServing {
    func suggestSessionName(_ id: String) async throws -> String { throw SessionNameUnavailable() }
    func searchContent(_ query: String) async -> [ThreadSearchHit] { [] }
}

/// No name can be generated here: a paired Mac's session, or a service that cannot ask.
struct SessionNameUnavailable: LocalizedError {
    var errorDescription: String? { String(localized: "A name cannot be generated for this session.") }
}

@MainActor @Observable final class RootViewModel {
    enum Action: Equatable {
        case select(SidebarDestination), command(ShellCommand), togglePin(String)
        /// A project's Archive or Unarchive, and the Archived heading opened or closed.
        case toggleArchive(String), toggleSection(String)
        /// The Chats heading's "+": New Task, on its Chat side.
        case newChat
        case moveProject(String, before: String?), moveSession(String, before: String?), movePinned(String, before: String?)
        case reconnect, openTerminal, removeSession(String), openGitClient(String)
        case renameSession(String, name: String), forkSession(String), focusSession(String)
        case reattachSession(String)
        /// A session row's Continue in …, with the agent's CLI.
        case continueSession(String, cli: String)
        /// A project row's hover New Task.
        case newTask(String)
        /// A paired Mac's folder's New Task, with what its form asked.
        case newRemoteTask(String, RemoteNewTask)
        case renameChat(String, name: String)
        case deleteChat(String)
        /// The sidebar's Search button: the search sheet is the coordinator's.
        case searchThreads
    }
    let shell: ShellStore
    let viewer: ViewerStore
    /// Voice control, for the footer's button; nil where there is none to switch.
    var voice: VoiceControl?
    @ObservationIgnored private weak var service: (any RootServing)?
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }

    init(service: any RootServing, shell: ShellStore, viewer: ViewerStore) {
        self.service = service; self.shell = shell; self.viewer = viewer
    }
    private var state: RootState { service?.rootState() ?? RootState() }
    var selection: SidebarDestination { state.selection }
    var sidebarSelection: SidebarDestination { state.sidebarSelection }
    var entries: [SidebarEntry] { state.entries }
    var pinnedIDs: Set<String> { state.pinnedIDs }
    /// The sessions whose agent can fork its conversation: every one running an agent.
    var forkableIDs: Set<String> { Set(state.sessions.filter { $0.agent.driver != nil }.map(\.id)) }
    /// The key that selects each of the first ten sessions, by session id, in the sidebar's order:
    /// what it shows beside them while ⌘ is held.
    var sessionShortcuts: [String: String] {
        Dictionary(zip(state.sessionOrder, ShellCommand.sessions).compactMap { id, command in
            ShortcutRegistry.shared.shortcut(for: command).map { (id, $0.title) }
        }, uniquingKeysWith: { first, _ in first })
    }
    var error: String? {
        let state = self.state
        switch state.selection {
        // A chat's rename or delete is reported where its row was used from, or on its screen.
        case .overview, .pullRequests, .project, .chat: return state.error
        default: return nil
        }
    }
    var canCreateSession: Bool { state.canCreateSession }
    var canRefresh: Bool { state.canRefresh }
    var title: String {
        let state = self.state
        switch state.selection {
        case .newSession: return String(localized: "New Task")
        case .overview: return String(localized: "Dashboard")
        case .pullRequests: return String(localized: "Pull Requests")
        case .automation: return String(localized: "Automation")
        case .terminal: return String(localized: "Terminal")
        case .project(let id): return state.projects.first { $0.id == id }?.name ?? String(localized: "Project")
        case .session(let id): return state.sessions.first { $0.id == id }?.label ?? String(localized: "Session")
        case .chat(let id): return state.chats.first { $0.id == id }?.label ?? String(localized: "Chat")
        case .remoteChat: return state.remoteTitles[state.selection] ?? String(localized: "Chat")
        case .remoteSession: return state.remoteTitles[state.selection] ?? String(localized: "Session")
        }
    }
    func session(_ id: String) -> WorkspaceSession? { state.sessions.first { $0.id == id } }
    func select(_ destination: SidebarDestination) { onAction(.select(destination)) }
    func togglePin(_ id: String) { onAction(.togglePin(id)) }
    func toggleArchive(_ id: String) { onAction(.toggleArchive(id)) }
    func toggleSection(_ id: String) { onAction(.toggleSection(id)) }
    /// A session row's right-click Remove Session: the confirmation sheet is the coordinator's.
    func removeSession(_ id: String) { onAction(.removeSession(id)) }
    /// A session row's right-click Rename Session, with the name typed into the prompt.
    func renameSession(_ id: String, to name: String) { onAction(.renameSession(id, name: name)) }
    /// The Rename prompt's Generate: a name from what the session is about, for the field.
    func suggestSessionName(_ id: String) async throws -> String {
        guard let service else { throw SessionNameUnavailable() }
        return try await service.suggestSessionName(id)
    }
    /// A session row's right-click Fork Session.
    func forkSession(_ id: String) { onAction(.forkSession(id)) }
    /// A session row's right-click Continue in …: the same session, with the agent `cli`.
    func continueSession(_ id: String, in cli: String) { onAction(.continueSession(id, cli: cli)) }
    /// A stopped session row's right-click Reattach Session.
    func reattachSession(_ id: String) { onAction(.reattachSession(id)) }
    /// A session row clicked: the keyboard goes to its terminal or chat.
    func focusSession(_ id: String) { onAction(.focusSession(id)) }
    /// "Open in Sourcetree" for a session row; nil until a git client is chosen in Settings.
    var gitClientLabel: String? { state.gitClientLabel }
    func openGitClient(_ id: String) { onAction(.openGitClient(id)) }
    /// Drops a project before `before` in the Projects list, or at its end when nil.
    func moveProject(_ id: String, before: String?) { onAction(.moveProject(id, before: before)) }
    /// Drops a session before its sibling `before`, or last in its project when nil.
    func moveSession(_ id: String, before: String?) { onAction(.moveSession(id, before: before)) }
    /// Drops a pinned session or project before `before` in the Pinned section, or at its end when nil.
    func movePinned(_ id: String, before: String?) { onAction(.movePinned(id, before: before)) }
    func reconnect() { onAction(.reconnect) }
    func openSettings() { onAction(.command(.settings)) }
    func newSession() { if canCreateSession { onAction(.command(.newSession)) } }
    func newChat() { if canCreateSession { onAction(.newChat) } }
    /// The Projects heading's hover "+".
    func newProject() { if state.canCreateProject { onAction(.command(.newProject)) } }
    /// A project row's hover pencil: New Task on that project, wherever the window is.
    func newTask(in projectID: String) { onAction(.newTask(projectID)) }
    func newRemoteTask(_ key: String, _ task: RemoteNewTask) { onAction(.newRemoteTask(key, task)) }
    func refresh() { if canRefresh { onAction(.command(.refresh)) } }
    /// A chat row's Rename…, with the title typed into the prompt.
    func renameChat(_ id: String, to name: String) { onAction(.renameChat(id, name: name)) }
    /// A chat row's Delete…, once its confirmation was answered.
    func deleteChat(_ id: String) { onAction(.deleteChat(id)) }
    func openTerminal() { onAction(.openTerminal) }
    func searchThreads() { onAction(.searchThreads) }
    /// The search panel's content search (`RootServing.searchContent`).
    func searchContent(_ query: String) async -> [ThreadSearchHit] {
        await service?.searchContent(query) ?? []
    }

    /// What the search sheet lists: every session and every chat this Mac holds, a chat a session's
    /// pane keeps included, each with its project's name.
    var searchItems: [ThreadSearchItem] {
        let state = self.state
        let projects = Dictionary(state.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let sessions = state.sessions.map { session in
            ThreadSearchItem(destination: .session(session.id), kind: .session, title: session.label,
                             project: projects[session.projectId] ?? "", branch: session.branch,
                             date: session.createdAt.flatMap(backendTimestamp),
                             pinned: state.pinnedIDs.contains(session.id))
        }
        let chats = state.chats.filter { !$0.subagent }.map { chat in
            ThreadSearchItem(destination: .chat(chat.id), kind: .chat, title: chat.label,
                             project: projects[chat.projectId] ?? "",
                             date: (chat.updatedAt ?? chat.createdAt).flatMap(backendTimestamp))
        }
        return sessions + chats
    }
}
