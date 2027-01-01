import Foundation

@MainActor protocol RootCoordinating: RootServing {
    func activateRootDestination()
    func performRootCommand(_ command: ShellCommand)
    /// Whether `command` can run now, without building the whole `RootState`.
    func canPerform(_ command: ShellCommand) -> Bool
    func reconnect() async
    /// How the sidebar lists Tasks, or a paired Mac's section, as chosen in the menu beside its heading.
    func setSidebarList(_ list: SidebarListOptions, on peer: String?)
    /// New Project on a paired Mac, from its heading.
    func newRemoteProject(on peer: String)
    /// Shows or hides a sidebar section, by its heading's id.
    func toggleSection(_ id: String)
    func openTerminal()
    func moveProject(_ id: String, before: String?)
    func moveSession(_ id: String, before: String?)
    func movePinned(_ key: String, before: String?)
    func togglePin(_ key: String)
    func makeSessionRemoval(_ id: String) -> SessionRemovalViewModel?
    func openGitClient(_ id: String)
    /// A paired Mac's session's terminal screen, or nil while that Mac has not listed it.
    func remoteTerminal(peer: String, session: String) -> RemoteTerminalModel?
    func renameSession(_ id: String, to name: String)
    func forkSession(_ id: String)
    func continueSession(_ id: String, in cli: String)
    /// Hands a session of this Mac's over to a paired Mac's project: its branch and work go there, and its agent here stops.
    func handOverSession(_ id: String, to peer: String, project: String)
    /// A paired Mac's project's settings, read from it, as a sheet.
    func openRemoteProjectSettings(_ key: String)
    func reattachSession(_ id: String)
    func focusSession(_ id: String)
    /// Shows the session in Chat, its conversation, rather than its terminal.
    func showSessionInChat(_ id: String)
    func newTask(in projectID: String)
    func newChat()
    /// New Task on a paired Mac's project folder (`remote-project:<peer>:<project>`).
    func newRemoteTask(_ key: String, _ task: RemoteNewTask)
    func openProjectSettings(_ projectID: String)
    /// A session, from Projects: shown, with the keyboard on its agent.
    func openSession(_ id: String)
    func renameChat(_ id: String, to name: String)
    func deleteChat(_ id: String)
}

extension RootCoordinating {
    func remoteTerminal(peer: String, session: String) -> RemoteTerminalModel? { nil }
    func toggleSection(_ id: String) {}
    func moveProject(_ id: String, before: String?) {}
    func moveSession(_ id: String, before: String?) {}
    func movePinned(_ key: String, before: String?) {}
    func togglePin(_ key: String) {}
    func setSidebarList(_ list: SidebarListOptions, on peer: String?) {}
    func newRemoteProject(on peer: String) {}
    func makeSessionRemoval(_ id: String) -> SessionRemovalViewModel? { nil }
    func openGitClient(_ id: String) {}
    func renameSession(_ id: String, to name: String) {}
    func forkSession(_ id: String) {}
    func continueSession(_ id: String, in cli: String) {}
    func handOverSession(_ id: String, to peer: String, project: String) {}
    func openRemoteProjectSettings(_ key: String) {}
    func reattachSession(_ id: String) {}
    func focusSession(_ id: String) {}
    func showSessionInChat(_ id: String) {}
    func newTask(in projectID: String) {}
    func newChat() {}
    func newRemoteTask(_ key: String, _ task: RemoteNewTask) {}
    func openProjectSettings(_ projectID: String) {}
    func openSession(_ id: String) {}
    func renameChat(_ id: String, to name: String) {}
    func deleteChat(_ id: String) {}
    func canPerform(_ command: ShellCommand) -> Bool { command == .newProject && rootState().canCreateProject }
}

extension AppCoordinator {
    func makeRoot(factory: any RootFeatureFactory, runtime: any RootCoordinating,
                  shell: ShellStore, viewer: ViewerStore) -> RootViewModel {
        rootRuntime = runtime
        let bindingID = UUID()
        rootBindingID = bindingID
        let model = factory.root(service: runtime, shell: shell, viewer: viewer)
        model.onAction = { [weak self] action in
            guard let self, rootBindingID == bindingID else { return }
            handle(.root(action))
        }
        // `root` follows the viewer: a workspace selection resolves to its coordinator only
        // once its context is active, and back to the placeholder when that context goes.
        viewer.activeContextChanged = { [weak self] in self?.refreshRoot() }
        viewer.contextRemoved = { [weak self] _ in self?.refreshRoot() }
        rootModel = model
        refreshRoot()
        return model
    }

    func handle(_ action: RootViewModel.Action) {
        switch action {
        case .select(let destination): discardQueuedDeepLink(); navigate(to: destination)
        case .command(let command): rootRuntime?.performRootCommand(command)
        case .setList(let list, let peer): rootRuntime?.setSidebarList(list, on: peer)
        case .newRemoteProject(let peer): rootRuntime?.newRemoteProject(on: peer)
        case .toggleSection(let id): rootRuntime?.toggleSection(id)
        case .moveProject(let id, let before): rootRuntime?.moveProject(id, before: before)
        case .moveSession(let id, let before): rootRuntime?.moveSession(id, before: before)
        case .movePinned(let key, let before): rootRuntime?.movePinned(key, before: before)
        case .togglePin(let key): rootRuntime?.togglePin(key)
        case .reconnect: Task { [weak rootRuntime] in await rootRuntime?.reconnect() }
        case .openTerminal: rootRuntime?.openTerminal()
        case .removeSession(let id): presentRemoval { rootRuntime?.makeSessionRemoval(id) }
        case .openGitClient(let id): rootRuntime?.openGitClient(id)
        case .renameSession(let id, let name): rootRuntime?.renameSession(id, to: name)
        case .forkSession(let id): rootRuntime?.forkSession(id)
        case .continueSession(let id, let cli): rootRuntime?.continueSession(id, in: cli)
        case .handOverSession(let id, let peer, let project): rootRuntime?.handOverSession(id, to: peer, project: project)
        case .remoteProjectSettings(let key): rootRuntime?.openRemoteProjectSettings(key)
        case .reattachSession(let id): rootRuntime?.reattachSession(id)
        case .focusSession(let id): rootRuntime?.focusSession(id)
        case .newTask(let id): rootRuntime?.newTask(in: id)
        case .newChat: rootRuntime?.newChat()
        case .searchThreads: if let rootModel { presentSearch(rootModel.searchItems) }
        case .newRemoteTask(let key, let task): rootRuntime?.newRemoteTask(key, task)
        case .renameChat(let id, let name): rootRuntime?.renameChat(id, to: name)
        case .deleteChat(let id): rootRuntime?.deleteChat(id)
        }
    }
}
