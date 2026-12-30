import Foundation
import Observation

/// What a session's agent on a paired Mac asks, the oldest first.
struct RemoteAsked: Decodable, Sendable {
    struct Ask: Decodable, Sendable { let id: String; let request: AgentPermissionPrompt.Details }
    let revision: String
    let asks: [Ask]
}

/// The person's answer to it: a session's (`task`, `reply`), or a chat's in the chat's own terms (`thread`).
struct RemoteReply: Encodable, Equatable, Sendable {
    var task: String?
    var id: String
    var reply: AgentPromptReply?
    var thread: String?
    var generation: String?
    var decision: String?
    var answers: JSONValue?
}

/// Shows a paired Mac's session's prompts in its chat here, and takes the answers there. Its terminal asks too: what is not
/// answered here waits there. They come with the conversation (`told`); a Mac with an older Cascade is asked for them by themselves.
@MainActor final class RemoteAsks {
    private let peer: String, session: String, service: any RemoteServing
    private var prompts: [AgentPermissionPrompt] = []
    private var since: String?
    private var watching: Task<Void, Never>?
    private var watcher: PermissionWatcher?
    /// That Mac's answers have none of them.
    private var older = false
    private var toldAt = 0.0

    init(peer: String, session: String, service: any RemoteServing) { (self.peer, self.session, self.service) = (peer, session, service) }

    func watch(_ watcher: PermissionWatcher) {
        stop()
        self.watcher = watcher
        guard older else {
            if let waiting = prompts.first { watcher.show(waiting) }
            return
        }
        ask(watcher)
    }

    /// Those that came with the conversation, left out when they are as they were. Two reads may end in either order: `revision` only grows.
    func told(_ asks: JSONValue?, revision: Double) {
        guard revision >= toldAt, let asks, !asks.isNull, let asked = try? asks.decode([RemoteAsked.Ask].self) else { return }
        toldAt = revision
        guard asked.map(\.id) != prompts.map(\.id) else { return }
        prompts = asked.map { AgentPermissionPrompt(id: $0.id, details: $0.request) }
        watcher?.show(prompts.first)
    }

    func askApart() {
        guard !older else { return }
        older = true
        if let watcher { ask(watcher) }
    }

    private func ask(_ watcher: PermissionWatcher) {
        watching = Task { [weak self, peer, session, service] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    let seen = self?.since
                    let told = try await service.sessionAsks(peer: peer, session: session, since: seen, wait: 10)
                    guard let self, !Task.isCancelled else { return }
                    failures = 0
                    // An answer that failed meanwhile has it read anew.
                    guard since == seen else { continue }
                    since = told.revision
                    if told.revision != seen {
                        prompts = told.asks.map { AgentPermissionPrompt(id: $0.id, details: $0.request) }
                        watcher.show(prompts.first)
                    }
                } catch {
                    failures += 1
                    try? await Task.sleep(for: .seconds(min(30, 1 << min(failures - 1, 5))))
                }
            }
        }
    }

    func stop() {
        watching?.cancel()
        (watching, watcher, since) = (nil, nil, nil)
        // Told again only as they change, which the next read of the conversation says.
        if older { prompts = [] }
    }

    /// `allow`, `allow-lasting`, `deny`, or `pass`, which leaves it to the terminal there, shown here next.
    func answer(_ id: String, _ decision: String) async throws {
        // Named by what the choice is; one that lasts is only this session's.
        let choice = decision != "allow-lasting" ? decision
            : prompts.first { $0.id == id }?.prompt.choices.first { $0.allows && $0.sessionOnly == true }?.id
        guard let choice else { throw TranscriptChatModel.unavailable }
        try await reply(id, .init(choice: choice))
    }

    func reply(_ id: String, _ reply: AgentPromptReply) async throws {
        do { try await service.answer(peer: peer, .init(task: session, id: id, reply: reply)) } catch {
            since = nil
            // The chat puts back what could not be answered: it may be answered elsewhere, and is not told of again.
            if !older {
                Task {
                    try? await Task.sleep(for: .milliseconds(200))
                    watcher?.show(prompts.first)
                }
            }
            throw error
        }
    }
}

/// Keeps the message box here and a paired Mac's session's the same, as an iPhone does its own. Nothing is ever sent to the agent by it.
@MainActor final class RemoteDraft {
    private let sync: DraftSync
    private let input: SessionInput
    private let target: () -> InputTarget?
    private let exchange: DraftSync.Input
    private let store: UserDefaults, key: String
    private var begun: String?
    /// An edit is on its way there, or a message, which takes the draft with it: neither goes while the other does.
    private var writing = false, sending = false

    /// `key`: where the text both had last is kept. The box keeps its draft across launches, and without that a draft sent there
    /// since would come back as if it were written here.
    init(input: SessionInput, key: String, store: UserDefaults = .standard, target: @escaping () -> InputTarget?, exchange: @escaping DraftSync.Input) {
        (self.input, self.key, self.store, self.target, self.exchange) = (input, key, store, target, exchange)
        // An earlier version kept the terminal before it.
        sync = DraftSync(synced: store.stringArray(forKey: key)?.last ?? "")
    }

    /// What came with the conversation. Whether it is news.
    func hear(_ draft: JSONValue?) -> Bool { sync.hear(draft.flatMap { try? $0.decode(SharedDraft.self) }) }

    private func keep() {
        let text = sync.synced
        if text.isEmpty { store.removeObject(forKey: key) } else if store.stringArray(forKey: key) != [text] { store.set([text], forKey: key) }
    }

    /// Hands `text` to `deliver` with the run it is for and what the draft there may be of this Mac's, for that Mac to tell it from
    /// another's. The box is empty by now; that goes there with the message and not ahead of it, where it would read as sent already.
    func send(_ text: String, _ deliver: (InputTarget, _ was: [String]) async throws -> Void) async throws {
        guard let target = target() else { throw BackendError.operation(String(localized: "The terminal is not open.")) }
        sending = true
        defer { sending = false }
        while writing { try await Task.sleep(for: .milliseconds(20)) }
        try await deliver(target, sync.known(beside: text))
        sync.sent()
        keep()
    }

    /// For as long as the box is on screen. `page`: the draft in it.
    func follow(page: @escaping @MainActor @Sendable () -> String) async {
        var failures = 0
        while !Task.isCancelled {
            guard !sending else {
                try? await Task.sleep(for: .milliseconds(20))
                continue
            }
            guard let target = target() else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            // Attaching to the terminal empties what was: the box's draft is shared before anything is said of it.
            if begun != target.run { begun = target.run; _ = input.reconcile(page()) }
            if let told = sync.take(over: input.text) { input.text = told }
            keep()
            do {
                if input.text != sync.synced {
                    writing = true
                    defer { writing = false }
                    try await sync.write(input.text, target: target, using: exchange)
                } else {
                    try await sync.listen(target, using: exchange) { [input] in _ = input.text }
                }
                failures = 0
            } catch {
                failures += 1
                try? await Task.sleep(for: .seconds(min(30, 1 << min(failures - 1, 5))))
            }
        }
    }
}

/// A paired Mac's chat engine: what its agent asks is answered by the one route there that takes it, everything else as ever.
struct RemoteChatAnswers: ChatServing {
    let chat: any ChatServing
    let peer: String
    let service: any RemoteServing

    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
        guard method == "orchestration.dispatchCommand", let command = params["command"],
              let thread = command["threadId"]?.string, let id = command["requestId"]?.string,
              ["thread.approval.respond", "thread.user-input.respond"].contains(command["type"]?.string ?? "") else {
            return try await chat.rpc(method, params: params)
        }
        try await service.answer(peer: peer, .init(id: id, thread: thread, generation: command["lifecycleGeneration"]?.string,
                                                   decision: command["decision"]?.string, answers: command["answers"]))
        return .null
    }
}
