import Foundation

extension AppViewModel: WorkspaceCoordinating {
    func updateWorkspaceReviewState() {
        for context in viewer.contexts.values { context.workspaceViewModel?.reviewStateChanged() }
    }

    func updateWorkspaceDocumentState() {
        for context in viewer.contexts.values { context.workspaceViewModel?.documentStateChanged() }
    }
    func updateWorkspaceTerminalState() {
        for context in viewer.contexts.values { context.workspaceViewModel?.terminalStateChanged() }
    }

    /// Starts the session worktree's IDE preparation, for the session being opened and no other.
    /// Lazy on purpose: warming every session at once would run several package
    /// resolves at once over one SwiftPM cache, and most of them for a checkout nobody is about
    /// to build. Creating a session selects it, so the one being worked on is always warmed.
    /// The backend coalesces, so selecting it again costs nothing.
    func warmIDE(for session: WorkspaceSession) {
        guard let project = projects.first(where: { $0.id == session.projectId }) else { return }
        // This is asked again on every inventory refresh. A build that is starting or running
        // resolves the packages itself, and a warm-up started under it would clone into the same
        // checkouts.
        if let build = buildModels["task:\(session.id)"], build.starting || build.running { return }
        ideWarmup.warm(worktree: session.worktree, ide: project.ide ?? "", target: project.ideTarget ?? "")
    }

    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState {
        guard viewer.contexts[context.id] === context else { return SessionWorkspaceState() }
        let session = sessions.first { "task:\($0.id)" == context.id }
        let project = session.flatMap { session in projects.first { $0.id == session.projectId } }
        let base = session.flatMap { session in
            session.url.isEmpty ? nil : dashboard?.prs.projects.lazy.flatMap(\.prs).first { $0.url == session.url }?.baseRefName }
        // A session's context whose record has not loaded yet reads as a session, not a page.
        let title = context.id == "scratch" ? String(localized: "Terminal") : session?.label ?? String(localized: "Session")
        return SessionWorkspaceState(session: session, project: project, terminal: terminals[context.id],
            buildTerminal: terminals["build:\(context.sourceURL)"], build: buildModels[context.id],
            simulator: simulatorModels[context.id],
            history: historyModels[context.id], diff: diffModels[context.id],
            appearance: shell.appearance, documentFont: shell.font(.diff), editorStyle: shell.editorStyle, terminalStyle: shell.terminalStyle, connected: connection == "Connected",
            changingSession: session.map { changingSessions.contains($0.id) } ?? false,
            removingSession: session.map { isRemoving($0.id) } ?? false,
            openingExternal: workspaceLaunch.opening.contains(context.id), canPresent: coordinator.canPresent,
            title: title, pinned: session.map { sidebarOrder.pinned.contains("session:\($0.id)") } ?? false, editorID: project?.ide,
            editorLabel: workspaceLaunch.editorLabel(project),
            launchError: workspaceLaunch.errors[context.id],
            reviewBase: base,
            warmup: ideWarmup.state(for: session?.worktree ?? ""))
    }

    func ownsWorkspace(_ context: WorkspaceContext) -> Bool {
        viewer.contexts[context.id] === context && viewer.active === context
    }

    func makeWorkspaceBuild(in context: WorkspaceContext) -> BuildWorkspaceViewModel? {
        guard ownsWorkspace(context), let session = workspaceState(in: context).session else { return nil }
        return buildModel(for: session, context: context)
    }

    func makeWorkspaceRemoval(in context: WorkspaceContext) -> SessionRemovalViewModel? {
        guard ownsWorkspace(context), let session = workspaceState(in: context).session else { return nil }
        return removalModel(for: session)
    }

    func restartWorkspaceSession(_ id: String, in context: WorkspaceContext) {
        guard viewer.contexts[context.id] === context,
              let current = sessions.first(where: { $0.id == id }), !changingSessions.contains(id) else { return }
        restartSession(current)
    }

    func toggleWorkspacePin(_ session: String) { togglePin("session:\(session)") }
    func renameWorkspaceSession(_ session: String, to name: String) { renameSession(session, to: name) }
    func suggestWorkspaceName(_ session: String) async throws -> String { try await suggestSessionName(session) }

    func performWorkspaceOperation(_ action: WorkspaceOperation, in context: WorkspaceContext) {
        guard ownsWorkspace(context) else { return }
        let state = workspaceState(in: context)
        switch action {
        case .openEditor:
            if let session = state.session {
                Task { await workspaceLaunch.openEditor(session: session, project: state.project) }
            }
        case .openFile: viewer.openFile(in: context, directory: state.session?.worktree)
        case .changes: if let session = state.session { showChanges(for: session, context: context) }
        case .openTerminal: openTerminal()
        case .prepareChanges: if let session = state.session { prepareChanges(for: session, context: context) }
        }
    }
}
