import AppKit
import Observation

/// A chat of our own with no page: the conversation and the message box a terminal session's chat has (`TerminalChat`), over the
/// chat backend. Each time the thread moves on it is read again, from the first message shown on, and everything shown is made of what was read; nothing of
/// it is worked out here twice. A message goes to the engine at once, mid-turn too, which sends it on when the turn ends.
@MainActor @Observable final class LiveChat: ChatAsking {
    let context: ChatPageContext
    let chat: TerminalChat
    let promptDraft = AgentPromptDraft()
    /// The thread as last read; nil until it was.
    private(set) var thread: ChatThread?
    /// What did not go through, until it is dismissed or something does.
    private(set) var error: String?
    private(set) var retired = false
    /// A turn's changes, over the chat until they are closed.
    private(set) var review: DiffViewModel?
    @ObservationIgnored var onEvent: (ChatPageEvent) -> Void = { _ in }

    /// What the next message goes with, as picked here; the thread's own until something is.
    private var picked: ChatThreadShell.ModelSelection?
    private var pickedRuntimeMode: String?
    private var pickedInteraction: String?
    private var traits: ChatModelTraits?
    private var models: [String: [ChatModelOption]] = [:]
    private var ladders: [String: [String: ChatModelLadder]] = [:]
    @ObservationIgnored private var reported: [String: [ChatModelOption]] = [:]
    @ObservationIgnored private var loadingModels: Set<String> = []
    /// Read for this chat; until then it has what the last chat to read them was told, so its box does not change its model's name.
    @ObservationIgnored private var modelsRead: Set<String> = []
    private struct Known { var reported: [ChatModelOption], models: [ChatModelOption], ladders: [String: ChatModelLadder] }
    private static var known: [String: Known] = [:]
    @ObservationIgnored private var usable: [String] = []

    /// What was answered here and the thread still shows as asked.
    private var answered: Set<String> = []
    @ObservationIgnored private var sent: [SentMessage] = []
    @ObservationIgnored private let backend: any ChatPageBackend
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var stale = false
    /// The message the part read starts at, whether there is more before it, and whether the reader wants that.
    @ObservationIgnored private var from: String?
    @ObservationIgnored private var earlier = false
    @ObservationIgnored private var wantsOlder = false
    /// How often in a row it could not be read.
    @ObservationIgnored private var failures = 0
    /// Kept for when it is gone back to: it reads nothing until then.
    @ObservationIgnored private var resting = false
    /// The thread's last error, not to be shown again once dismissed.
    @ObservationIgnored private var dismissed: String?

    /// Whose box it is, for what the box is given before the chat is there.
    private final class Owner { weak var chat: LiveChat? }

    init(context: ChatPageContext, backend: any ChatPageBackend) {
        self.context = context
        self.backend = backend
        // A paired Mac's agents are its own.
        if !context.remote {
            reported = Self.known.mapValues(\.reported); models = Self.known.mapValues(\.models); ladders = Self.known.mapValues(\.ladders)
        }
        let defaults = UserDefaults.standard, key = "chat.draft." + context.threadId, owner = Owner()
        let composer = TerminalComposer(
            box: ChatPageComposer(), place: .init(agent: nil, folder: context.cwd),
            source: .init(commands: { _, _ in await Self.commands(backend, threadID: context.threadId, folder: context.cwd) },
                          files: { folder, query in
                              // Named, so the chat's own folder is the one read.
                              ComposerCompletion.Source.files(try? await backend.call("projects.searchEntries", params: [
                                  "threadId": .string(context.threadId), "cwd": .string(folder), "query": .string(query), "limit": 60]))
                          }),
            placeholder: String(localized: "Ask anything"), takesFiles: true,
            session: .init(send: { text, files in
                               // Left before it was sent: the message is its draft again, not lost.
                               guard let chat = owner.chat else { throw ChatRPCError(message: String(localized: "Not connected to the backend.")) }
                               try await chat.send(text, files: files)
                           }, stop: { try await owner.chat?.stop() }, save: { await Self.keep($0) },
                           history: { owner.chat?.thread?.said.map(\.text) ?? [] }, failed: { owner.chat?.error = $0 },
                           draft: defaults.string(forKey: key) ?? "", keep: { defaults.set($0.isEmpty ? nil : $0, forKey: key) },
                           other: { owner.chat?.hear($0) }))
        chat = TerminalChat(transcript: ChatTranscript(), composer: composer, context: context,
                            openLink: { owner.chat?.onEvent(.openLink($0)) }, openFile: { owner.chat?.onEvent(.openFile(path: $0, line: $1)) })
        owner.chat = self
        chat.onFail = { [weak self] in self?.error = String(localized: "The conversation could not be read.") }
        chat.onNearTop = { [weak self] in
            guard let self, earlier, !wantsOlder else { return }
            wantsOlder = true
            read()
        }
        chat.onThread = { [weak self] in self?.onEvent(.openThread($0)) }
        chat.onReview = { [weak self] turn in self?.perform { try await self?.review(turn) } }
        read()
        Task { [weak self] in await self?.readAgents() }
    }

    // MARK: The thread

    /// It moved on. Reads are paced by what the last one took, so a long conversation being written never keeps the app at work.
    func changed() { if resting { stale = true } else { read() } }

    /// Another chat is shown in its place, or this one is again, which reads what came meanwhile.
    func rest(_ resting: Bool) {
        guard !retired, resting != self.resting else { return }
        self.resting = resting
        if !resting, stale || wantsOlder || thread == nil { read() }
    }

    private func read() {
        guard !retired else { return }
        guard reading == nil else { stale = true; return }
        stale = false
        let older = wantsOlder, part = ChatPart.next(from: from, older: older)
        reading = Task { [weak self, backend, id = context.threadId] in
            let begun = ContinuousClock.now
            do {
                let snapshot = try await backend.snapshot(threadID: id, part: part)
                guard let self, !retired else { return }
                failures = 0
                if older { wantsOlder = false }
                from = snapshot["from"]?.string
                earlier = snapshot["earlier"]?.bool ?? false
                await take(snapshot)
            } catch {
                self?.failures += 1
                self?.failedToRead(error)
            }
            let took = ContinuousClock.now - begun
            try? await Task.sleep(for: max(.milliseconds(50), min(took * 3, .seconds(1))))
            guard let self else { return }
            reading = nil
            if stale, !resting { return read() }
            // What the reader waits for at the top is asked for again, less and less often.
            guard wantsOlder, failures > 0, !resting else { return }
            try? await Task.sleep(for: .seconds(min(30, 1 << min(failures, 5))))
            if wantsOlder, !resting, reading == nil { read() }
        }
    }

    private func failedToRead(_ error: any Error) { if !retired, thread == nil { self.error = error.localizedDescription } }

    private func take(_ snapshot: JSONValue) async {
        guard let read = await Task.detached(priority: .userInitiated, operation: { ChatThread(snapshot: snapshot) }).value, !retired else { return }
        let first = thread == nil
        // What stopped it from being read before is over.
        if first { error = nil }
        for request in read.requests where request.refusals.count > (thread?.requests.first { $0.id == request.id }?.refusals.count ?? .max) { error = request.refusals.last }
        thread = read
        // What was picked here holds until the thread says the same.
        if picked == read.selection { picked = nil }
        if pickedRuntimeMode == read.runtimeMode { pickedRuntimeMode = nil }
        if pickedInteraction == read.interactionMode { pickedInteraction = nil }
        answered.formIntersection(read.requests.map(Self.key))
        let there = Set(read.said.map(\.id))
        sent.removeAll { there.contains($0.id.uuidString.lowercased()) }
        chat.receive(snapshot)
        chat.setSending(sent)
        if read.error == nil { dismissed = nil } else if read.error != dismissed, !read.running { error = read.error }
        refresh()
        guard first else { return }
        await readTraits()
        if let provider = selection?.provider ?? usable.first, !usable.isEmpty { Task { [weak self] in await self?.readModels(provider) } }
    }

    // MARK: What is asked

    private static func key(_ request: ChatThread.Request) -> String { "\(request.id):\(request.generation ?? ""):\(request.refusals.count)" }
    private var asked: ChatThread.Request? { thread?.requests.first { !answered.contains(Self.key($0)) } }
    /// What a paired Mac's chat asks is answered there.
    var permission: AgentPermissionPrompt? { context.remote ? nil : asked?.prompt }
    var agentName: String { AgentDrivers.of(chatProvider: selection?.provider)?.shortName ?? String(localized: "The agent") }

    var hasTerminal: Bool { false }

    func decide(_ prompt: AgentPermissionPrompt, _ decision: String) async throws {
        // Nobody has seen all of it.
        guard !prompt.truncated || decision == "decline" else { return }
        try await answer(prompt, "thread.approval.respond", ["decision": .string(decision)])
    }
    func reply(to prompt: AgentPermissionPrompt, answers: [String: [String]]) async throws {
        try await answer(prompt, "thread.user-input.respond", ["answers": .object(asked?.answers(answers) ?? [:])])
    }
    private func answer(_ prompt: AgentPermissionPrompt, _ type: String, _ what: [String: JSONValue]) async throws {
        guard let request = asked, request.id == prompt.id else { return }
        var command = what
        command["requestId"] = .string(request.id)
        if let generation = request.generation { command["lifecycleGeneration"] = .string(generation) }
        try await dispatch(type, command)
        answered.insert(Self.key(request))
        refresh()
    }

    // MARK: Sending

    private func send(_ text: String, files: [ChatAttachment]) async throws {
        guard !retired, let selection else { throw ChatRPCError(message: String(localized: "Not connected to the backend.")) }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if files.isEmpty, try await runs(text) { return }
        error = nil
        let message = SentMessage(text: text)
        // Shown as sent while its images are saved.
        sent.append(message)
        chat.setSending(sent)
        refresh()
        do {
            var images: [JSONValue] = [], words = text
            for part in try await ChatFirstMessage.read(files) {
                switch part {
                case .mention(_, let path): words += (words.isEmpty ? "" : " ") + ChatFirstMessage.mention(path)
                case .saved: break
                case .image(_, let name, let type, let data):
                    images.append(try await backend.call("attachments.save", params: [
                        "threadId": .string(context.threadId), "name": .string(name), "mimeType": .string(type), "dataBase64": .string(data.base64EncodedString())]))
                }
            }
            try await dispatch("thread.turn.start", [
                "message": ["messageId": .string(message.id.uuidString.lowercased()), "role": "user", "text": .string(words), "attachments": .array(images)],
                "modelSelection": Self.json(selection), "dispatchMode": "queue",
                "runtimeMode": .string(runtimeMode), "interactionMode": .string(interactionMode)])
        } catch {
            sent.removeAll { $0.id == message.id }
            chat.setSending(sent)
            refresh()
            throw error
        }
        read()
    }

    /// An image waits in a file of its own until its message goes.
    private static func keep(_ image: ChatPageFiles.Image) async -> ChatAttachment? {
        await Task.detached(priority: .userInitiated) {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-chat/" + UUID().uuidString)
            let file = folder.appendingPathComponent((image.name as NSString).lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try image.data.write(to: file)
            } catch { return nil }
            return ChatAttachment(path: TerminalPastePayload.escape(file.path), name: image.name)
        }.value
    }

    /// A command of the app's own, which is no message.
    private func runs(_ text: String) async throws -> Bool {
        switch text {
        case "/plan": try await setInteraction("plan")
        case "/default": try await setInteraction("default")
        case "/fork": try await fork()
        case "/compact": _ = try await backend.call("provider.compactThread", params: ["threadId": .string(context.threadId)])
        default: return false
        }
        return true
    }

    /// Synara's own words for it, as the engine has no turn to take up again.
    private func resume() {
        Task {
            do {
                try await send("Continue the interrupted task from the existing conversation and working state. First verify which operations have already completed; avoid repeating them and resume the remaining work.", files: [])
            } catch { self.error = error.localizedDescription }
        }
    }

    private func stop() async throws { try await dispatch("thread.turn.interrupt", ["requestedBy": "user"]) }

    /// Another chat that knows all of this one, in the same folder.
    private func fork() async throws {
        let snapshot = try await backend.snapshot(threadID: context.threadId)
        guard let source = snapshot["thread"], let selection else { return }
        let id = UUID().uuidString.lowercased(), kept = ["role", "text", "attachments", "turnId", "createdAt", "updatedAt"]
        let messages: [JSONValue] = (source["messages"]?.array ?? []).compactMap { message in
            guard let from = message["id"], message["streaming"]?.bool != true, ["user", "assistant"].contains(message["role"]?.string ?? "") else { return nil }
            var copy: [String: JSONValue] = ["messageId": from, "streaming": false, "source": "native"]
            for name in kept { if let value = message[name], value != .null { copy[name] = value } }
            return .object(copy)
        }
        var command: [String: JSONValue] = [
            "sourceThreadId": .string(context.threadId), "projectId": .string(thread?.projectID ?? context.projectId), "title": .string(thread?.title ?? ""),
            "modelSelection": Self.json(selection), "runtimeMode": .string(runtimeMode), "interactionMode": .string(interactionMode),
            "importedMessages": .array(messages)]
        for name in ["envMode", "branch", "worktreePath", "workingDirectory"] { command[name] = source[name] ?? .null }
        if command["envMode"] == .null { command["envMode"] = "local" }
        try await dispatch("thread.fork.create", command, thread: id)
        onEvent(.openThread(id))
    }

    private func dispatch(_ type: String, _ what: [String: JSONValue], thread: String? = nil) async throws {
        var command = what
        command["type"] = .string(type)
        command["commandId"] = .string(UUID().uuidString.lowercased())
        command["threadId"] = .string(thread ?? context.threadId)
        command["createdAt"] = .string(ChatTimestamp.string())
        let params: JSONValue = ["command": .object(command)]
        try VoiceGuard.check("orchestration.dispatchCommand", params)
        _ = try await backend.call("orchestration.dispatchCommand", params: params)
        read()
    }

    // MARK: A turn's changes

    private func review(_ turn: String) async throws {
        guard review == nil, let count = thread?.checkpoints[turn] else { return }
        let answer = try await backend.call("orchestration.getTurnDiff", params: [
            "threadId": .string(context.threadId), "fromTurnCount": .number(Double(max(0, count - 1))), "toTurnCount": .number(Double(count))])
        guard !retired, review == nil, let patch = answer["diff"]?.string else { return }
        let model = NativeDocumentFeatureFactory().patch(worktree: context.cwd, baseURL: URL(fileURLWithPath: context.cwd), diff: patch)
        model.show()
        review = model
    }
    func closeReview() {
        review?.disconnect()
        review = nil
    }

    // MARK: What it goes with

    private var selection: ChatThreadShell.ModelSelection? { picked ?? thread?.selection }
    private var runtimeMode: String { pickedRuntimeMode ?? thread?.runtimeMode ?? "approval-required" }
    private var interactionMode: String { pickedInteraction ?? thread?.interactionMode ?? "default" }
    private static func json(_ selection: ChatThreadShell.ModelSelection) -> JSONValue {
        var all: [String: JSONValue] = ["provider": .string(selection.provider), "model": .string(selection.model)]
        if let options = selection.options, options != .null { all["options"] = options }
        return .object(all)
    }

    private func hear(_ note: [String: JSONValue]) {
        let value = note["value"]?.string ?? ""
        switch note["type"]?.string {
        case "resume": resume()
        case "permission": if let mode = note["mode"]?.string { perform { try await self.setRuntimeMode(mode) } }
        case "interaction": if let mode = note["mode"]?.string { perform { try await self.setInteraction(mode) } }
        case "models": for provider in usable { Task { await readModels(provider) } }
        case "model":
            guard let provider = note["provider"]?.string, let model = note["model"]?.string else { return }
            perform { try await self.choose(provider, model, effort: note["effort"]?.string) }
        case "effort": setTraits { await ChatModelCatalog.shared.setEffort(provider: $0.provider, model: $0.model, runtime: $1, options: $2, value: value) }
        case "context":
            let id = traits?.contextId ?? "contextWindow"
            setTraits { selection, _, options in await ChatModelCatalog.shared.setTrait(provider: selection.provider, options: options, patch: [id: .string(value)]) }
        case "thinking", "fastMode", "fast":
            let name = note["type"]?.string == "thinking" ? "thinking" : "fastMode", on = note["on"]?.bool ?? !(traits?.fastModeEnabled ?? false)
            setTraits { selection, _, options in await ChatModelCatalog.shared.setTrait(provider: selection.provider, options: options, patch: [name: .bool(on)]) }
        case "reset": setTraits { await ChatModelCatalog.shared.resetTraits(provider: $0.provider, model: $0.model, runtime: $1, options: $2) }
        default: break
        }
    }
    private func perform(_ body: @escaping () async throws -> Void) {
        Task { do { try await body() } catch { if !retired { self.error = error.localizedDescription } } }
    }

    private func setRuntimeMode(_ mode: String) async throws {
        guard mode != runtimeMode else { return }
        let before = pickedRuntimeMode
        pickedRuntimeMode = mode; refresh()
        do { try await dispatch("thread.runtime-mode.set", ["runtimeMode": .string(mode)]) } catch { pickedRuntimeMode = before; refresh(); throw error }
    }
    private func setInteraction(_ mode: String) async throws {
        guard mode != interactionMode else { return }
        let before = pickedInteraction
        pickedInteraction = mode; refresh()
        do { try await dispatch("thread.interaction-mode.set", ["interactionMode": .string(mode)]) } catch { pickedInteraction = before; refresh(); throw error }
    }
    private func setSelection(_ next: ChatThreadShell.ModelSelection) async throws {
        guard next != selection else { return }
        let before = picked
        picked = next
        await readTraits()
        do { try await dispatch("thread.meta.update", ["modelSelection": Self.json(next)]) } catch { picked = before; await readTraits(); throw error }
    }
    private func choose(_ provider: String, _ model: String, effort: String?) async throws {
        var options = provider == selection?.provider ? selection?.options : nil
        if let effort, let next = await ChatModelCatalog.shared.setEffort(provider: provider, model: model, runtime: reported[provider] ?? [], options: options ?? [:], value: effort) { options = next }
        try await setSelection(.init(provider: provider, model: model, options: options))
    }
    private func setTraits(_ change: @escaping (ChatThreadShell.ModelSelection, [ChatModelOption], JSONValue) async -> JSONValue?) {
        guard let selection else { return }
        perform {
            guard let options = await change(selection, self.reported[selection.provider] ?? [], selection.options ?? [:]) else { return }
            try await self.setSelection(.init(provider: selection.provider, model: selection.model, options: options))
        }
    }

    // MARK: Agents and models

    private func readAgents() async {
        let all = (try? await backend.providers())?.array ?? []
        usable = all.compactMap { try? $0.decode(ChatProviderStatus.self) }.filter(\.usable).compactMap(\.kind)
        // Which agent's is not known before the thread is; `take` asks then.
        if thread != nil, let provider = selection?.provider ?? usable.first { await readModels(provider) }
    }

    func refreshProviders() { Task { await readAgents() } }

    private func readModels(_ provider: String) async {
        guard !retired, !modelsRead.contains(provider), loadingModels.insert(provider).inserted else { return }
        refresh()
        let listed = try? await backend.call("provider.listModels", params: ["provider": .string(provider), "cwd": .string(context.cwd)])
        let runtime: [ChatModelOption] = (listed?["models"]?.array ?? []).compactMap { raw in
            guard var option = try? raw.decode(ChatModelOption.self) else { return nil }
            option.descriptor = raw
            return option
        }
        let list = await ChatModelCatalog.shared.list(provider: provider, runtime: runtime) ?? runtime
        let ladder = await ChatModelCatalog.shared.ladders(provider: provider, runtime: runtime) ?? [:]
        guard !retired else { return }
        loadingModels.remove(provider)
        // An agent that told none is asked again when the panel next opens.
        if !list.isEmpty { modelsRead.insert(provider) }
        // One that could not say now keeps what it said before.
        if !list.isEmpty, !runtime.isEmpty || models[provider] == nil {
            reported[provider] = runtime; models[provider] = list; ladders[provider] = ladder
            if !context.remote, !runtime.isEmpty { Self.known[provider] = Known(reported: runtime, models: list, ladders: ladder) }
        }
        await readTraits()
    }

    private func readTraits() async {
        guard let selection else { return refresh() }
        let traits = await ChatModelCatalog.shared.traits(provider: selection.provider, model: selection.model,
                                                          runtime: reported[selection.provider] ?? [], options: selection.options ?? [:])
        guard !retired, selection == self.selection else { return }
        self.traits = traits
        refresh()
    }

    // MARK: What the box shows

    private func refresh() {
        guard !retired, let thread, !context.readOnly else { return }
        let box = chat.box
        chat.composer.set(running: thread.running, resumes: thread.resumable != nil && asked == nil && sent.isEmpty)
        let full = runtimeMode == "full-access", later = thread.activeRuntimeMode.map { $0 != runtimeMode } ?? false
        let modes = [("approval-required", String(localized: "Ask first"), String(localized: "Asks before it runs commands or changes files.")),
                     ("full-access", String(localized: "Full access"), String(localized: "Runs commands and changes files without asking."))]
        let mode = full ? modes[1] : modes[0]
        box.show(permission: .init(label: mode.1 + (later ? " · " + String(localized: "next turn") : ""), help: mode.2, fullAccess: full,
                                   rows: modes.map { .init(id: $0.0, label: $0.1, detail: $0.2, selected: $0.0 == mode.0) }))
        let plans = interactionMode == "plan"
        box.show(mode: plans ? .init(id: "plan", label: String(localized: "Plan"), help: String(localized: "Plans before it changes anything. Click to go back.")) : nil,
                 extras: [.init(id: "plan", label: String(localized: "Plan mode"), on: plans)]
                    + (traits?.supportsFastMode == true ? [.init(id: "fast", label: String(localized: "Fast mode"), on: traits?.fastModeEnabled == true)] : []))
        if let selection {
            let name = models[selection.provider]?.first { $0.slug == selection.model }?.title ?? selection.model
            box.show(model: .init(provider: selection.provider, model: selection.model, label: name, status: traits?.statusLabel, contextLabel: traits?.contextLabel,
                                  traits: traits ?? .init(), agents: agents))
        }
        box.show(meter: thread.usage.map(Self.meter))
    }
    private var agents: [ChatPageComposer.Model.Agent] {
        usable.map { provider in
            .init(provider: provider, loading: loadingModels.contains(provider), models: (models[provider] ?? []).map { option in
                let ladder = ladders[provider]?[option.slug]
                return .init(slug: option.slug, name: option.title, levels: ladder?.levels ?? [], defaultEffort: ladder?.defaultEffort)
            })
        }
    }
    private static func meter(_ usage: ChatThread.Usage) -> ChatPageComposer.Meter {
        let tokens = { (count: Double) in Int(count).formatted(.number.notation(.compactName)) }
        let percent = usage.percent.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) }
        return .init(percent: usage.percent, label: percent ?? tokens(usage.used), title: String(localized: "Context window"),
                     lines: [usage.window.map { String(localized: "\(tokens(usage.used)) of \(tokens($0)) tokens used") } ?? String(localized: "\(tokens(usage.used)) tokens used")])
    }

    private static func commands(_ backend: any ChatPageBackend, threadID: String, folder: String) async -> [ChatPageComposer.Menu.Row] {
        let own = [ComposerCompletion.Source.command("plan", detail: String(localized: "Plan before changing anything")),
                   ComposerCompletion.Source.command("default", detail: String(localized: "Leave plan mode")),
                   ComposerCompletion.Source.command("compact", detail: String(localized: "Make room in the context window")),
                   ComposerCompletion.Source.command("fork", detail: String(localized: "Go on in a new chat that knows this one"))]
        let provider = (try? await backend.snapshot(threadID: threadID))?["thread"]?["modelSelection"]?["provider"] ?? .null
        let listed = try? await backend.call("provider.listCommands", params: ["provider": provider, "cwd": .string(folder), "threadId": .string(threadID)])
        let names = Set(own.compactMap(\.name))
        return own + (listed?["commands"]?.array ?? []).compactMap { command in
            guard let name = command["name"]?.string, !names.contains(name) else { return nil }
            return ComposerCompletion.Source.command(name, detail: command["description"]?.string)
        }
    }

    func dismissError() { dismissed = thread?.error; error = nil }

    func retire() {
        guard !retired else { return }
        retired = true
        onEvent = { _ in }
        reading?.cancel()
        closeReview()
        chat.close()
    }
}
