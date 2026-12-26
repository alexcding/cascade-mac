import Foundation
import Observation

/// A chat session's screen: one thread (`LiveChat`), with what the toolbar shows of it (its
/// title, its agent, its folder). The thread runs in the backend; this model only shows it, and
/// reports what is asked of the app there through `Action`.
@MainActor @Observable final class ChatViewModel {
    enum Action: Equatable {
        case openLink(URL)
        case openFile(path: String, line: Int?)
        /// Another chat, made here (a fork): shown in place of this one.
        case openThread(String)
    }

    let threadID: String
    let live: LiveChat
    private(set) var shell: ChatThreadShell?
    private(set) var projectName: String
    private(set) var retired = false
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }

    init(threadID: String, shell: ChatThreadShell?, projectName: String, live: LiveChat) {
        self.threadID = threadID
        self.shell = shell
        self.projectName = projectName
        self.live = live
        live.onEvent = { [weak self] event in self?.asked(event) }
    }

    var title: String { shell?.label ?? String(localized: "Chat") }
    var cwd: String {
        if let folder = shell?.cwd, !folder.isEmpty { return folder }
        return live.context.cwd
    }
    /// The CLI answering it, for its glyph.
    var cli: String? { shell?.cli }
    var model: String? { shell?.modelSelection?.model }

    /// The backend's latest word on this chat (`chat-shell`), or the project it is in, renamed.
    func update(shell: ChatThreadShell?, projectName: String) {
        guard !retired else { return }
        if let shell, shell.id == threadID, self.shell != shell { self.shell = shell }
        if self.projectName != projectName { self.projectName = projectName }
    }

    /// The thread's events from a `chat-thread` event.
    func receive(events: [JSONValue]) {
        guard !retired else { return }
        live.changed()
    }

    private func asked(_ event: ChatPageEvent) {
        guard !retired else { return }
        switch event {
        case .openLink(let url): onAction(.openLink(url))
        case .openFile(let path, let line): onAction(.openFile(path: path, line: line))
        case .openThread(let id): if id != threadID { onAction(.openThread(id)) }
        }
    }

    func retire() {
        guard !retired else { return }
        retired = true
        onAction = { _ in }
        live.retire()
    }
}
