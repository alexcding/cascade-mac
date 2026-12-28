import AppKit
import Foundation
import OSLog

/// Chat sessions: the list's events, the chat screen's model and what its page asks for, New Task's
/// Chat side, and the sidebar's Rename and Delete.
extension AppViewModel: ChatCoordinating {
    // MARK: Events

    func receiveChat(_ event: ServerEvent) {
        switch event.type {
        case "chat-thread":
            guard let id = event.threadId, let events = event.events, !events.isEmpty else { return }
            for context in viewer.contexts.values { context.workspaceViewModel?.receivePaneChatEvents(threadID: id, events: events) }
            // This Mac's chat only: a paired Mac's on screen may carry the same thread id.
            guard let chat = coordinator.openChat(.chat(id)) else { return }
            chat.model.receive(events: events)
        case "chat-shell":
            guard let value = event.shell else { return }
            chats.receive(shell: value)
            guard let id = value["id"]?.string else { return }
            if let shell = chats.shell(id) {
                if !shell.subagent { readLatest(chats: [id]) }
                for context in viewer.contexts.values {
                    context.workspaceViewModel?.paneChatShellChanged(shell, projectName: chatPlaceName(shell))
                }
            }
            // A chat selected before it was heard of (one the page opened) gets its screen now.
            if selection == .chat(id), coordinator.chatCoordinator?.destination != .chat(id), chats.shell(id) != nil {
                coordinator.refreshRoot()
            }
            updateChatScreen(id)
        case "chat-removed":
            guard let id = event.threadId else { return }
            chats.remove(id)
            unpin(["chat:\(id)"])
            coordinator.chatRemoved(id)
            for context in viewer.contexts.values { context.workspaceViewModel?.paneChatRemoved(id) }
        default: break
        }
    }

    /// The list was read: a chat selected before it was (at launch, or from a link) gets its screen,
    /// and one that is gone leaves.
    func chatsLoaded() {
        readLatest(chats: chats.visible(excludingWorktrees: sessionChatWorktrees).map(\.id))
        if case .chat(let id) = selection, chats.loaded, chats.shell(id) == nil {
            select(.overview)
            return
        }
        coordinator.refreshRoot()
        if case .chat(let id) = selection { updateChatScreen(id) }
    }

    private func updateChatScreen(_ id: String) {
        guard let chat = coordinator.openChat(.chat(id)) else { return }
        let model = chat.model
        let shell = chats.shell(id)
        model.update(shell: shell, projectName: chatPlaceName(shell))
    }

    /// Where a chat is, as the page and the toolbar name it: its project, or its folder.
    func chatPlaceName(_ shell: ChatThreadShell?) -> String {
        guard let shell else { return "" }
        if let project = projects.first(where: { $0.id == shell.projectId }) { return project.name }
        if shell.inScratchFolder { return String(localized: "Chat") }
        let folder = (shell.cwd as NSString).lastPathComponent
        return folder.isEmpty ? String(localized: "Chat") : folder
    }

    // MARK: ChatCoordinating

    func makeChatModel(threadID: String) -> ChatViewModel? {
        guard chatService != nil, let shell = chats.shell(threadID) else { return nil }
        return chatModel(for: shell)
    }

    private func chatModel(for shell: ChatThreadShell) -> ChatViewModel {
        let threadID = shell.id
        // A subagent's thread follows its parent's agent: it is shown without a message box.
        let context = ChatPageContext(threadId: threadID, projectId: shell.projectId, cwd: chatFolder(shell),
                                      projectName: chatPlaceName(shell), readOnly: shell.subagent)
        return chatFactory.chat(threadID: threadID, shell: shell, context: context,
                                backend: ChatServiceBackend(service: { [weak self] in self?.chatService }))
    }

    func chatShownAgain(_ model: ChatViewModel, at destination: SidebarDestination) -> Bool {
        switch destination {
        case .chat(let id):
            guard let shell = chats.shell(id) else { return true }
            // Its project was moved: its files and commands are asked for in that folder.
            guard chatFolder(shell) == model.live.context.cwd else { return false }
            model.update(shell: shell, projectName: chatPlaceName(shell))
            model.live.refreshProviders()
        case .remoteChat(let peer, let thread):
            model.update(shell: remotePeers.chat(peer: peer, thread: thread), projectName: remotePeers.peer(peer)?.name ?? "")
        default: break
        }
        return true
    }

    /// The folder a chat works in: its own, or its project's when it names none.
    func chatFolder(_ shell: ChatThreadShell) -> String {
        shell.cwd.isEmpty ? projects.first { $0.id == shell.projectId }?.workspace ?? "" : shell.cwd
    }

    func performChatAction(_ action: ChatViewModel.Action, threadID: String) {
        // A file the chat names is the agent's word: only one inside the chat's folder is followed.
        func confined(_ path: String) -> URL? {
            guard let shell = chats.shell(threadID), let file = ChatFileAccess.confined(path, to: chatFolder(shell)) else { return nil }
            return URL(fileURLWithPath: file)
        }
        switch action {
        case .openLink(let url): desktop.openBrowser(url)
        case .openFile(let path, _):
            guard let url = confined(path) else { return }
            // A chat has no workspace pane of its own: the file opens in its default app, unless
            // opening it would run something (an app, a script Terminal runs), which Finder shows.
            if ChatFileAccess.runsWhenOpened(url.path) { desktop.reveal(url) } else { desktop.openBrowser(url) }
        case .openThread(let id):
            // The coordinator goes to it; a chat the list has not heard of yet (a fork just made)
            // is read again, and its screen comes when the list has it.
            if chats.shell(id) == nil { chats.reload() }
        }
    }

    // MARK: A session pane's Chat tabs

    var paneChatsConnected: Bool { chatService != nil }
    var paneChatsLoaded: Bool { chats.loaded }
    func paneChatShell(_ id: String) -> ChatThreadShell? { chats.shell(id) }

    func makePaneChat(threadID: String, in context: WorkspaceContext) -> ChatViewModel? {
        guard viewer.contexts[context.id] === context, chatService != nil, let shell = chats.shell(threadID) else { return nil }
        return chatModel(for: shell)
    }

    func makePaneNewChat(in context: WorkspaceContext) -> NewChatViewModel? {
        guard viewer.contexts[context.id] === context, let service = chatService,
              let session = workspaceState(in: context).session, !session.worktree.isEmpty else { return nil }
        let projectName = projects.first { $0.id == session.projectId }?.name ?? ""
        return chatFactory.paneChat(projectID: session.projectId, projectName: projectName, worktree: session.worktree,
                                    agent: session.cli, knowledge: { [weak self, weak context] in
            guard let self, let context, let session = workspaceState(in: context).session else { return nil }
            return .init(cli: session.cli, conversationID: session.sessionId)
        }, service: service)
    }

    func paneChatStarted(_ shell: ChatThreadShell) { chats.receive(shell) }

    func paneWorktreeChats(_ worktree: String) -> [ChatThreadShell] { chats.inWorktree(worktree) }

    func performPaneChatAction(_ action: ChatViewModel.Action, threadID: String, in context: WorkspaceContext) {
        guard viewer.contexts[context.id] === context else { return }
        // Links, reveals, Settings and the list read again for a chat not heard of yet are the
        // chat screen's; a turn's diff goes to this session's Diff, which is the one its folder names.
        performChatAction(action, threadID: threadID)
    }

    /// The worktrees of the sessions there are, standardized: a chat tagged with one is reached from
    /// its session's pane, and lists leave it out.
    var sessionChatWorktrees: Set<String> {
        Set(sessions.compactMap { $0.worktree.isEmpty ? nil : ChatListStore.standardized($0.worktree) })
    }

    /// The session whose worktree is `folder`, if any.
    private func sessionWorking(in folder: String) -> WorkspaceSession? {
        guard !folder.isEmpty else { return nil }
        let target = URL(fileURLWithPath: folder).standardizedFileURL.path
        return sessions.first { !$0.worktree.isEmpty && URL(fileURLWithPath: $0.worktree).standardizedFileURL.path == target }
    }

    // MARK: New Task's Chat side

    /// New Task's chat: the page places it in a project, working in its folder, or in none, working in
    /// a scratch folder the backend makes.
    func newSessionChat(agent: String?) -> NewChatViewModel? {
        guard let service = chatService else { return nil }
        return chatFactory.newChat(agent: agent, service: service)
    }

    func newSessionChatCreated(_ shell: ChatThreadShell) { chats.receive(shell) }

    // MARK: Sidebar

    func renameChat(_ id: String, to name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let service = chatService, !title.isEmpty, chats.shell(id)?.title != title else { return }
        Task { [weak self] in
            do {
                try await service.renameThread(id, to: title)
                guard let self, var shell = chats.shell(id) else { return }
                shell.title = title
                chats.receive(shell)
                updateChatScreen(id)
            } catch { self?.reportRootError(String(localized: "Could not rename the chat: \(error.localizedDescription)")) }
        }
    }

    /// Asked for once the sidebar's confirmation was answered.
    func deleteChat(_ id: String) {
        guard let service = chatService, chats.shell(id) != nil else { return }
        Task { [weak self] in
            do {
                try await service.deleteThread(id)
                guard let self else { return }
                chats.remove(id)
                unpin(["chat:\(id)"])
                coordinator.chatRemoved(id)
                for context in viewer.contexts.values { context.workspaceViewModel?.paneChatRemoved(id) }
            } catch { self?.reportRootError(String(localized: "Could not delete the chat: \(error.localizedDescription)")) }
        }
    }
}
