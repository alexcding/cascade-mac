#if DEBUG
import SwiftUI

/// The app with a Mac that is not there, for looking at a chat in the simulator: `CASCADE_CHAT_DEMO` names a file with a
/// thread snapshot, read again when it changes, so that a script can write a reply into it. Each task but the first has a part
/// of it, and what is sent comes back after as long as a Mac takes, with a turn at work. `mix` names no file: it is `ChatPages.mix`.
enum ChatDemo {
    static var file: String? { ProcessInfo.processInfo.environment["CASCADE_CHAT_DEMO"] }

    @MainActor static func container(_ file: String) -> AppContainer {
        AppContainer(remote: Studio(file: file), store: Store(), discovery: Nobody(), reach: Reach(),
                     makeDictation: { DictationCapture(microphone: Speaker()) }, defaults: UserDefaults(suiteName: "chat-demo"))
    }

    /// Someone who says a few words, waits and goes on.
    private final class Speaker: DictationMicrophone {
        private var speech: Task<Void, Never>?
        private var output: AsyncThrowingStream<Data, Error>.Continuation?
        func permission() async -> Bool { true }
        func start() -> AsyncThrowingStream<Data, Error> {
            let (stream, output) = AsyncThrowingStream<Data, Error>.makeStream()
            self.output = output
            speech = Task {
                var at = 0
                while !Task.isCancelled {
                    let samples = (at..<at + 3_200).map { n in
                        let time = Double(n) / 16_000, words = max(0, sin(time * 1.6)) * abs(sin(time * 9))
                        return Int16((20 + 9_000 * words) * sin(time * 1_400))
                    }
                    output.yield(samples.withUnsafeBytes { Data($0) })
                    at += 3_200
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
            return stream
        }
        func stop() { speech?.cancel(); output?.finish(); output = nil }
    }
    private struct Nobody: Discovering { func browse() -> AsyncStream<[NearbyMac]> { AsyncStream { $0.finish() } } }
    private actor Store: MacStoring {
        func load() -> [PairedMac] { [PairedMac(id: "demo", name: "Studio", address: "studio.local:1", token: "")] }
        func save(_ macs: [PairedMac]) {}
    }
    private actor Reach: ReachStoring {
        func load() -> [String: MacReach] { ["demo": MacReach(model: "Mac Studio (2025)")] }
        func save(_ reach: [String: MacReach]) {}
        func unsilenced() -> [Unsilenced] { [] }
        func save(unsilenced: [Unsilenced]) {}
    }

    private actor Studio: RemoteServing {
        let file: String
        private var draft = "", heard = 0
        private var said = [String: [String]](), began = Date.now, stopped = Set<String>()
        private static let words = "Run the login tests again and tell me what still fails".split(separator: " ")
        init(file: String) { self.file = file }

        private var absent: RemoteError { RemoteError(message: "There is no Mac in this demo.") }
        func pair(address: String, code: String, label: String, held: [String: String]) throws -> PairedMac { throw absent }
        func accept(_ link: PairingLink, label: String, replaces: String?) throws -> String { throw absent }
        func offer(to mac: PairedMac) throws -> RemoteOffer { throw absent }
        func join(_ mac: PairedMac, offer: RemoteOffer, answer: RemoteAnswer) throws { throw absent }
        func redeem(_ mac: PairedMac, offer: RemoteOffer, answer: RemoteAnswer, label: String, replaces: String?) throws -> String { throw absent }
        func abandon(_ offer: RemoteOffer) {}
        func leave(_ id: String) {}
        func check(_ mac: PairedMac) {}
        func know(_ reach: [String: MacReach]) {}
        func reach(_ mac: PairedMac) throws -> MacReach { throw absent }
        func moved() {}
        func notify(_ mac: PairedMac, wanted: Bool) {}
        func report(_ drops: [ConnectionDrop], to mac: PairedMac) {}
        func input(on mac: PairedMac, request: InputRequest) async -> String {
            if request.recording != nil {
                if request.consume { try? await Task.sleep(for: .seconds(1.5)) } else { heard = min(Self.words.count, heard + 1) }
                return Self.words.prefix(request.consume ? Self.words.count : heard / 2).joined(separator: " ")
            }
            if let next = request.replacement { draft = next }
            return draft
        }
        func dictate(on mac: PairedMac, frame: DictationFrame) { if frame.action == .startAAC { heard = 0 } }
        func sessions(on mac: PairedMac) -> SessionSnapshot {
            SessionSnapshot(projects: [.init(id: "p", name: "Cascade")],
                            tasks: ([("demo", "Fix the login test"), ("asks", "Rename the settings of the notification service"), ("idle", "Speed up the first launch"),
                                     ("old", "Move the release notes")] + (1...16).map { ("more\($0)", "Follow up on pull request \(200 + $0)") }).map {
                                Session(id: $0.0, projectId: "p", name: $0.1, title: "", branch: $0.0, worktree: "/work/\($0.0)", cli: "claude")
                            },
                            states: states)
        }
        /// One at work, one that asks and two at rest.
        private var states: [String: SessionState] {
            func state(_ id: String, busy: Bool = false, asks: Bool = false, ago: Double) -> SessionState {
                SessionState(live: true, busy: busy, needsInput: asks, runId: id, said: "All 48 tests pass", active: Date().timeIntervalSince1970 - ago,
                             hasTabs: id == "demo",
                             tabs: id == "demo" ? [.init(id: "a", title: "Pull request 214"), .init(id: "b", title: "Diff"), .init(id: "c", title: "session.rs")] : nil)
            }
            return ["demo": state("demo", busy: true, ago: 5), "asks": state("asks", asks: true, ago: 90),
                    "idle": state("idle", ago: 1_300), "old": state("old", ago: 200_000)]
        }
        func states(on mac: PairedMac) -> SessionReport { SessionReport(states: states) }
        /// Tells of the file being written to, half a second later at most.
        @MainActor func changes(on mac: PairedMac) -> RemoteFeed<RemoteChanges> {
            let file = file
            return RemoteFeed(values: AsyncThrowingStream { told in
                let watch = Task {
                    var seen: Date?
                    while !Task.isCancelled {
                        let now = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
                        if seen == nil || now != seen { told.yield(RemoteChanges(full: true)); seen = now ?? .distantPast }
                        try? await Task.sleep(for: .milliseconds(500))
                    }
                }
                told.onTermination = { _ in watch.cancel() }
            })
        }
        func command(on mac: PairedMac, _ command: SessionCommand) async throws -> CommandReply {
            guard command.op == .interrupt, let task = command.task else { throw absent }
            try await Task.sleep(for: .milliseconds(500))
            stopped.insert(task)
            return CommandReply()
        }
        @MainActor func line(on mac: PairedMac, task: String, show: RemoteLine.Show) throws -> RemoteLine { throw RemoteError(message: "No Mac here.") }
        func browserFrame(on mac: PairedMac, _ request: RemoteBrowserRequest) throws -> RemoteBrowserFrame { throw absent }
        func compose(on mac: PairedMac, request: ComposerRequest) throws -> ComposerReply {
            switch request.action {
            case .commands: return .init(items: [("clear", "Start a new conversation"), ("compact", "Summarise the conversation to make room"), ("context", "Show what the context is used for"),
                                                 ("review", "Review the changes on this branch"), ("security-review", "Look for security problems in the changes"), ("simplify", "Tidy the code that was changed")]
                .filter { $0.0.hasPrefix(request.text) }.map { .init(title: "/" + $0.0, detail: $0.1, insert: "/\($0.0) ", kind: .command) })
            case .files: return .init(items: ["LoginTests.swift", "LoginView.swift"].map { .init(title: $0, detail: "Sources/Login", insert: "@Sources/Login/\($0) ", kind: .file) })
            case .edit:
                let draft = request.text + (request.tool == .commands ? "/" : "@")
                return .init(draft: draft, caret: draft.count)
            }
        }
        func usage(on mac: PairedMac) -> MacUsage {
            MacUsage(agents: ["claude": .init(limits: .init(session: .init(usedPct: 38, resetsAt: nil, label: nil),
                                                             weekly: .init(usedPct: 12, resetsAt: nil, label: nil), scoped: nil)),
                              "codex": .init(limits: .init(session: nil, weekly: .init(usedPct: 54, resetsAt: nil, label: nil), scoped: nil))],
                     refreshing: false)
        }
        func agent(on mac: PairedMac, task: String, models: Bool) -> SessionAgentReadout {
            let levels = [("low", "Low"), ("medium", "Medium"), ("high", "High")].map { AgentCatalog.Effort(id: $0.0, name: $0.1) }
            return SessionAgentReadout(status: AgentStatus(model: "opus", effort: "high", tokens: 84_000, window: 200_000, percent: 42), busy: task == "demo",
                                       limits: .init(session: .init(usedPct: 38, resetsAt: nil, label: nil), weekly: .init(usedPct: 12, resetsAt: nil, label: nil), scoped: nil),
                                       models: models ? [("opus", "Opus 5.6"), ("sonnet", "Sonnet 5.6"), ("haiku", "Haiku 5.5")].map {
                                           .init(id: $0.0, alias: $0.0, name: $0.1, efforts: levels, defaultEffort: "medium") } : nil, stops: true)
        }
        func chats(on mac: PairedMac) -> [ChatSummary] { [] }
        func chat(on mac: PairedMac, thread: String, since: String?, part: ChatPart) throws -> Transcript { try read("demo", since: since, part: part) }
        func sendFile(on mac: PairedMac, _ piece: FilePiece) async throws { try await Task.sleep(for: .milliseconds(150)) }
        func sendChat(on mac: PairedMac, target: InputTarget, text: String, files: [UUID], id: UUID, was: [String]) async throws {
            try await Task.sleep(for: .milliseconds(700))
            draft = ""
            stopped.remove(target.task)
            Task { try await Task.sleep(for: .milliseconds(600)); began = .now; said[target.task, default: []].append((files.indices.map { "[Image #\($0 + 1)]" } + [text]).joined(separator: " ")) }
        }
        func step(on mac: PairedMac, task: String, step: String) async throws -> String { throw RemoteError(message: "No such step") }
        /// Held until there is something new, as a Mac holds it.
        func transcript(on mac: PairedMac, task: String, since: String?, wait: Int?, part: ChatPart) async throws -> Transcript {
            // As long as a Mac over mobile data takes.
            if part.last > 0, part.from != nil { try await Task.sleep(for: .milliseconds(700)) }
            let end = ContinuousClock.now + .seconds(wait ?? 0)
            while true {
                var page = try read(task, since: since, part: part)
                if task == "asks", page.snapshot != nil { page.asks = asks }
                if page.snapshot != nil || .now >= end { return page }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        private var asks = [
            AgentAsk(id: "tool", request: .init(tool: "Bash", kind: "run", detail: "git push --force-with-lease origin rename-settings", reason: "Push the renamed settings",
                                                truncated: false, prompt: AgentPrompt(kind: "approval", choices: [
                                                    .init(id: "allow", role: "allow"), .init(id: "allow-always", role: "allow", sessionOnly: true), .init(id: "deny", role: "deny")]))),
            AgentAsk(id: "question", request: .init(tool: "AskUserQuestion", detail: "", reason: "", truncated: false, prompt: AgentPrompt(
                kind: "question", choices: [], questions: [.init(id: "q-0", header: "Old name", question: "What should happen to the old name?", options: [
                    .init(label: "Keep reading it", description: "Settings saved before still load"), .init(label: "Drop it", description: "Nobody has it yet")], multiSelect: false)])))]
        func answer(on mac: PairedMac, _ answer: AgentAnswer) async throws {
            try await Task.sleep(for: .milliseconds(400))
            asks.removeAll { $0.id == answer.id }
        }
        private func read(_ task: String, since: String?, part: ChatPart? = nil) throws -> Transcript {
            var from: String?, earlier = false
            var raw = file == "mix" ? Data(ChatPages.mix.utf8) : try Data(contentsOf: URL(filePath: file))
            if var all = try JSONSerialization.jsonObject(with: raw) as? [String: Any], var thread = all["thread"] as? [String: Any],
               var messages = thread["messages"] as? [[String: Any]] {
                if let less = ["asks": 4, "idle": 9, "old": 14][task] { messages.removeLast(min(less, messages.count - 2)) }
                for (n, text) in said[task, default: []].enumerated() {
                    messages.append(["id": "said-\(n)", "role": "user", "text": text, "createdAt": "2030-01-01T00:00:0\(n).000Z"])
                    let runs = !stopped.contains(task)
                    thread["session"] = runs ? ["status": "running", "activeTurnId": "said"] : ["status": "ready"]
                    thread["latestTurn"] = ["turnId": "said", "state": runs ? "running" : "completed", "startedAt": began.ISO8601Format()]
                }
                let asks = messages.indices.filter { messages[$0]["role"] as? String == "user" }
                if let part, !asks.isEmpty {
                    let had = asks.firstIndex { messages[$0]["id"] as? String == part.from } ?? asks.count
                    let first = max(0, had - part.last)
                    from = messages[asks[min(first, asks.count - 1)]]["id"] as? String
                    earlier = first > 0
                    if earlier { messages.removeFirst(asks[first]) }
                }
                thread["id"] = task
                thread["messages"] = messages
                all["thread"] = thread
                raw = try JSONSerialization.data(withJSONObject: all, options: .sortedKeys)
            }
            let text = String(decoding: raw, as: UTF8.self), revision = "\(text.count)-\(text.hashValue)"
            let turn = said[task] == nil ? nil : ChatSummary.Turn(state: stopped.contains(task) ? "completed" : "running", turnId: "said")
            return Transcript(revision: revision, snapshot: revision == since ? nil : text, latestTurn: turn, from: from, earlier: earlier)
        }
    }
}
#endif
