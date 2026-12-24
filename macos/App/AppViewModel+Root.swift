import Foundation

extension AppViewModel: RootCoordinating, ProjectCoordinating, NewSessionCoordinating {
    func rootState() -> RootState {
        RootState(selection: selection, sidebarSelection: sidebarSelection, entries: sidebarEntries, sessionOrder: sidebarSessions, list: sidebarOrder.list,
                  listProjects: SidebarEntry.displayOrder(projects, dragged: sidebarOrder.projects), remoteLists: remoteLists(), projects: projects, sessions: sessions,
                  projectModels: projectModels, dashboard: dashboard, logs: logs, settings: settings, error: coordinator.routingError ?? error,
                  canCreateProject: canPerform(.newProject),
                  canCreateSession: canPerform(.newSession), canRefresh: canPerform(.refresh),
                  gitClientLabel: workspaceLaunch.gitClientLabel(shell.gitClient),
                  chats: chats.visible(includeSubagents: true), chatsLoaded: chats.loaded,
                  remoteTitles: remoteTitles())
    }
    func performRootCommand(_ command: ShellCommand) { perform(command) }

    /// The search panel's content search: the backend reads the chats' messages and each session's
    /// agent transcript. A failure finds nothing; titles still match in the panel.
    func searchContent(_ query: String) async -> [ThreadSearchHit] {
        guard let api else { return [] }
        let refs = sessions.compactMap { session -> ContentSearchSession? in
            guard let cli = session.cli, !cli.isEmpty, !session.worktree.isEmpty else { return nil }
            return ContentSearchSession(id: session.id, cli: cli, worktree: session.worktree, conversation: session.sessionId)
        }
        // The chats the panel lists (`RootViewModel.searchItems`): no subagent's, no session pane's.
        let listed = chats.visible().map(\.id)
        guard let found = try? await api.searchContent(query, sessions: refs, chats: listed) else { return [] }
        return found.hits.compactMap { hit in
            switch hit.kind {
            case "chat": ThreadSearchHit(destination: .chat(hit.id), snippet: hit.snippet)
            case "session": ThreadSearchHit(destination: .session(hit.id), snippet: hit.snippet)
            default: nil
            }
        }
    }

    /// Sidebar right-click Remove Session. Same sheet the workspace toolbar opens, so a session
    /// can be removed without first opening it.
    func makeSessionRemoval(_ id: String) -> SessionRemovalViewModel? {
        if let (peer, session) = Self.remoteSession(id) { return remoteRemoval(peer: peer, session: session) }
        guard let session = sessions.first(where: { $0.id == id }), !changingSessions.contains(id) else { return nil }
        return removalModel(for: session)
    }

    /// Sidebar right-click "Open in <git client>": opens the session's worktree without opening it.
    func openGitClient(_ id: String) {
        guard let session = sessions.first(where: { $0.id == id }), !changingSessions.contains(id) else { return }
        Task {
            await workspaceLaunch.openGitClient(session: session, id: shell.gitClient, custom: shell.gitClientCommand)
            // The launch banner belongs to the session's own screen. From the sidebar that
            // screen may not be showing, so the failure is reported where the user is instead.
            guard viewer.active?.id != "task:\(id)", let message = workspaceLaunch.takeError(sessionID: id) else { return }
            let failure = String(localized: "Could not open \(session.label): \(message)")
            if let context = viewer.active { context.error = failure } else { reportRootError(failure) }
        }
    }

    /// The AppKit delegate forwards delivery here; parsing and navigation stay in the coordinator.
    @discardableResult public func handleOpenURL(_ url: URL) -> Bool { coordinator.handle(url: url) }
    public func resumePendingDeepLink() { coordinator.schedulePendingDeepLink() }
}
