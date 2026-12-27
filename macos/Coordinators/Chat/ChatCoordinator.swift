import Foundation
import Observation

/// Builds a chat screen's model, so tests can stand in a page that makes no web view.
@MainActor protocol ChatFeatureFactory {
    /// A chat's model.
    func chat(threadID: String, shell: ChatThreadShell?, context: ChatPageContext, backend: any ChatPageBackend) -> ChatViewModel
    /// New Task's Chat side, on `agent` when it is usable: made in no project, in a scratch folder the
    /// backend makes, and placed by the page in a project.
    func newChat(agent: String?, service: any ChatServing) -> NewChatViewModel
    /// The new-chat form of a Chat tab in a session's pane: the chat works in the session's
    /// worktree and is tagged with it, on the session's agent unless another is picked, and
    /// starts with what that agent knows (`knowledge`).
    func paneChat(projectID: String, projectName: String, worktree: String, agent: String?,
                  knowledge: @escaping @MainActor () -> NewChatViewModel.SessionKnowledge?, service: any ChatServing) -> NewChatViewModel
}

extension ChatFeatureFactory {
    func paneChat(projectID: String, projectName: String, worktree: String, agent: String?,
                  knowledge: @escaping @MainActor () -> NewChatViewModel.SessionKnowledge?, service: any ChatServing) -> NewChatViewModel {
        NewChatViewModel(projectID: projectID, projectName: projectName, folder: worktree, service: service,
                         worktreePath: worktree, agent: agent,
                         knowledgeSession: knowledge)
    }
}

@MainActor struct NativeChatFeatureFactory: ChatFeatureFactory {
    func chat(threadID: String, shell: ChatThreadShell?, context: ChatPageContext, backend: any ChatPageBackend) -> ChatViewModel {
        ChatViewModel(threadID: threadID, shell: shell, projectName: context.projectName,
                      live: LiveChat(context: context, backend: backend))
    }
    func newChat(agent: String?, service: any ChatServing) -> NewChatViewModel {
        NewChatViewModel(projectID: nil, projectName: nil, folder: "", service: service, agent: agent)
    }
}

/// What the app does for a chat screen: make its model when a chat is selected, and act on what
/// its page asks for. `AppViewModel` is the one runtime.
@MainActor protocol ChatCoordinating: AnyObject {
    /// The model for the chat `threadID`, or nil while the app cannot show it (not connected).
    func makeChatModel(threadID: String) -> ChatViewModel?
    func performChatAction(_ action: ChatViewModel.Action, threadID: String)
    /// A kept chat is about to be shown again: it is told what changed about it meanwhile. False when it is to be made anew.
    func chatShownAgain(_ model: ChatViewModel, at destination: SidebarDestination) -> Bool
    /// The model for a paired Mac's chat, shown read-only, or nil while the app cannot show it.
    func makeRemoteChatModel(peer: String, threadID: String) -> ChatViewModel?
    /// What a paired Mac's chat asked for: nothing of it is this Mac's but a link.
    func performRemoteChatAction(_ action: ChatViewModel.Action, peer: String)
}

extension ChatCoordinating {
    func chatShownAgain(_ model: ChatViewModel, at destination: SidebarDestination) -> Bool { true }
    func makeRemoteChatModel(peer: String, threadID: String) -> ChatViewModel? { nil }
    func performRemoteChatAction(_ action: ChatViewModel.Action, peer: String) {}
}

/// One chat's screen. It is kept once its chat was opened, resting while another is shown, so going back to it is at once and
/// where it was left; it retires when the chat is deleted, or when enough others were opened since (`AppCoordinator.mostChats`).
@MainActor @Observable final class ChatCoordinator: Coordinatable {
    var root: Destination = .none
    @ObservationIgnored var action: ((Action) -> Void)?

    let model: ChatViewModel
    /// The selection it shows: `.chat`, or `.remoteChat` for a paired Mac's.
    let destination: SidebarDestination
    private(set) var retired = false
    @ObservationIgnored var isOwned: () -> Bool = { true }
    @ObservationIgnored var canPresent: () -> Bool = { true }
    /// What the chat asked for, handed to the app.
    @ObservationIgnored var perform: (ChatViewModel.Action) -> Void = { _ in }

    init(model: ChatViewModel, destination: SidebarDestination? = nil) {
        self.model = model
        self.destination = destination ?? .chat(model.threadID)
        root = .chat(model)
        model.onAction = { [weak self] in self?.handle($0) }
    }

    var threadID: String { model.threadID }

    func handle(_ action: Action) { self.action?(action) }
    func handle(_ action: ChatViewModel.Action) {
        guard !retired, isOwned() else { return }
        perform(action)
    }
    func rest(_ resting: Bool) { if !retired { model.live.rest(resting) } }
    func retire() {
        guard !retired else { return }
        retired = true; isOwned = { false }; canPresent = { false }; perform = { _ in }
        model.retire()
    }
}

extension AppCoordinator {
    /// How many chats not on screen are kept as they were left.
    static let mostChats = 12
    /// The chat on screen and those kept.
    var openChats: [ChatCoordinator] { (chatCoordinator.map { [$0] } ?? []) + keptChats }
    func openChat(_ destination: SidebarDestination) -> ChatCoordinator? { openChats.first { $0.destination == destination } }

    /// The chat on screen gives way, and is kept for when it is gone back to; the one left longest ago goes.
    private func restChat() {
        guard let current = chatCoordinator else { return }
        chatCoordinator = nil
        guard !current.retired else { return }
        current.rest(true)
        keptChats.insert(current, at: 0)
        while keptChats.count > Self.mostChats { keptChats.removeLast().retire() }
    }
    /// The chat selected is shown again as it was left, if it was kept.
    private func wakeChat(_ destination: SidebarDestination) -> Bool {
        guard let index = keptChats.firstIndex(where: { $0.destination == destination }) else { return false }
        let chat = keptChats.remove(at: index)
        guard chatRuntime?.chatShownAgain(chat.model, at: destination) != false else { chat.retire(); return false }
        chatCoordinator = chat
        chat.rest(false)
        return true
    }
    /// Chats that are no more. The one on screen is not kept in another's place when the window leaves it.
    private func dropChats(_ gone: (SidebarDestination) -> Bool) {
        for chat in openChats where gone(chat.destination) { chat.retire() }
        keptChats.removeAll(where: \.retired)
    }

    /// Shows `model` as the chat on screen, in place of the one before it. `peer` is the paired Mac a
    /// remote chat is on, nil for this Mac's.
    @discardableResult func installChat(_ model: ChatViewModel, peer: String? = nil) -> ChatCoordinator {
        if let existing = chatCoordinator, existing.model === model { return existing }
        restChat()
        let id = model.threadID
        let destination: SidebarDestination = peer.map { .remoteChat(peer: $0, thread: id) } ?? .chat(id)
        let child = ChatCoordinator(model: model, destination: destination)
        child.isOwned = { [weak self, weak model] in
            guard let self, let model else { return false }
            return chatCoordinator?.model === model
        }
        child.canPresent = { [weak self] in
            self?.selection == destination && self?.canPresent == true && self?.canOpenExternalRoute() == true
        }
        child.perform = { [weak self] action in
            guard let self else { return }
            if let peer {
                chatRuntime?.performRemoteChatAction(action, peer: peer)
                if case .openThread(let other) = action, other != id { navigate(to: .remoteChat(peer: peer, thread: other)) }
                return
            }
            // The app hears of it first, so it can read the list again for a chat it has not heard
            // of yet; the window then goes to that chat.
            chatRuntime?.performChatAction(action, threadID: id)
            if case .openThread(let other) = action, other != id { navigate(to: .chat(other)) }
        }
        chatCoordinator = child
        return child
    }

    /// The chat coordinator follows the selection: made for the chat selected, or the one kept of it, and kept when the
    /// selection is not a chat or is another one. Called before `root` is rebuilt.
    func syncChatCoordinator() {
        switch selection {
        case .chat(let id):
            if chatCoordinator?.destination == selection, chatCoordinator?.retired == false { return }
            restChat()
            if !wakeChat(selection), let model = chatRuntime?.makeChatModel(threadID: id) { installChat(model) }
        case .remoteChat(let peer, let id):
            if chatCoordinator?.destination == selection, chatCoordinator?.retired == false { return }
            restChat()
            if !wakeChat(selection), let model = chatRuntime?.makeRemoteChatModel(peer: peer, threadID: id) { installChat(model, peer: peer) }
        default:
            restChat()
        }
    }

    /// A chat was deleted: its screen goes, and the window goes back to Projects if it showed it.
    func chatRemoved(_ id: String) {
        dropChats { $0 == .chat(id) }
        if selection == .chat(id) { navigate(to: .overview) }
    }

    /// A paired Mac's chat was deleted there, or the Mac forgotten here (`thread` nil): its screen
    /// goes, as a chat of this Mac's does.
    func remoteChatRemoved(peer: String, thread: String?) {
        func gone(_ destination: SidebarDestination?) -> Bool {
            guard case .remoteChat(let other, let id)? = destination else { return false }
            return other == peer && (thread == nil || id == thread)
        }
        dropChats(gone)
        if gone(selection) { navigate(to: .overview) }
    }
}
