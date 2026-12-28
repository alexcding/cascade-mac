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
/// answered here waits there.
@MainActor final class RemoteAsks {
    private let peer: String, session: String, service: any RemoteServing
    private var prompts: [AgentPermissionPrompt] = []
    private var since: String?
    private var watching: Task<Void, Never>?

    init(peer: String, session: String, service: any RemoteServing) { (self.peer, self.session, self.service) = (peer, session, service) }

    func watch(_ watcher: PermissionWatcher) {
        stop()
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
        (watching, since, prompts) = (nil, nil, [])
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
            throw error
        }
    }
}

/// Keeps the message box here and the one on a paired Mac the same, as an iPhone does its own: an edit goes as it is made, and
/// the other's comes on a read held there. Nothing is ever sent to the agent by it.
@MainActor final class RemoteDraft {
    private let sync = DraftSync()
    private let input: SessionInput
    private let target: () -> InputTarget?
    private let exchange: DraftSync.Input
    private let store: UserDefaults, key: String

    /// `key`: where the text both had last is kept, with the terminal it was in. The box keeps its draft across launches, and
    /// without that a draft sent there since would come back as if it were written here.
    init(input: SessionInput, key: String, store: UserDefaults = .standard, target: @escaping () -> InputTarget?, exchange: @escaping DraftSync.Input) {
        (self.input, self.key, self.store, self.target, self.exchange) = (input, key, store, target, exchange)
    }

    /// A terminal come to: the box's draft is shared before anything is said of it, as attaching to one empties what was.
    private func begin(_ run: String, page: String) {
        sync.select(run)
        _ = input.reconcile(page)
        if let kept = store.stringArray(forKey: key), kept.count == 2, kept[0] == run { sync.joined(with: kept[1]) }
    }

    private func keep(_ run: String) {
        let text = sync.lastSynced
        if text.isEmpty { store.removeObject(forKey: key) } else if store.stringArray(forKey: key) != [run, text] { store.set([run, text], forKey: key) }
    }

    /// For as long as the box is on screen. `page`: the draft in it.
    func follow(page: @escaping @MainActor @Sendable () -> String) async {
        var failures = 0
        while !Task.isCancelled {
            guard let target = target() else {
                try? await Task.sleep(for: .milliseconds(500))
                continue
            }
            if sync.run != target.run { begin(target.run, page: page()) }
            keep(target.run)
            do {
                let here = input.text
                if here == sync.lastSynced { try await listen(target) } else {
                    let there = try await sync.exchange(.init(target: target, previous: sync.lastSynced, replacement: here), using: exchange)
                    try Task.checkCancellation()
                    take(there, sent: here)
                }
                failures = 0
            } catch {
                failures += 1
                try? await Task.sleep(for: .seconds(min(30, 1 << min(failures - 1, 5))))
            }
        }
    }

    /// Waits for an edit, here or there.
    private func listen(_ target: InputTarget) async throws {
        let seen = sync.lastSynced, asked = ContinuousClock.now
        let (news, tell) = AsyncStream<Result<String, any Error>?>.makeStream()
        withObservationTracking { _ = input.text } onChange: { tell.yield(nil) }
        let reading = Task { [sync, exchange] in
            do { tell.yield(.success(try await sync.exchange(.init(target: target, seen: seen, wait: 10), using: exchange))) } catch { tell.yield(.failure(error)) }
        }
        defer { reading.cancel() }
        for await told in news {
            guard let there = try told?.get() else { return }
            try Task.checkCancellation()
            if there != seen { take(there, sent: seen) } else if .now - asked < .seconds(8) {
                // An older Mac holds nothing: it is asked again after a while.
                await waitForChange(until: .now + .seconds(1)) { [input] in _ = input.text }
            }
            return
        }
    }

    private func take(_ there: String, sent: String) {
        let here = input.text
        if sync.isBehind(sent: sent, remote: there) { return }
        if sync.merge(sent: sent, current: here, remote: there) {
            if here == sent, here != there { input.text = there }
        } else if there.isEmpty {
            let rest = sync.rest(of: here)
            sync.resolveConflict(with: there)
            input.text = rest
        } else {
            // Edits that meet are both kept, as the box keeps a phone's (`SessionInput.reconcile`).
            let both = sync.join(here, caret: nil, with: there)?.text ?? there + "\n" + here
            sync.joined(with: there)
            input.text = both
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
