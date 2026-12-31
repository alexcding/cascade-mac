import AppKit
import Observation

/// A chat of our own with no page: the conversation and the message box a terminal session's chat has (`TerminalChat`), over the
/// chat backend. Each time the thread moves on it is read again, from the first message shown on, and everything shown is made of what was read; nothing of
/// it is worked out here twice. A message goes to the engine at once, mid-turn too, which sends it on when the turn ends.
/// It is the ACP bridge's `ChatAgent`: its `/` commands are the bridge's, which runs them (`cascade_chat` `provider::acp::commands`).
@MainActor @Observable final class LiveChat: ChatAgent {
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
    /// Queued messages asked back, with their images as files again, to go into the box once the thread no longer has them;
    /// one whose turn started meanwhile stays sent.
    private struct TakingBack { let said: ChatThread.Said; let files: [ChatAttachment]; let thumbnails: [String: NSImage] }
    @ObservationIgnored private var takingBack: [TakingBack] = []
    @ObservationIgnored private let backend: any ChatPageBackend
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var stale = false
    /// The message the part read starts at, whether there is more before it, and whether the reader wants that.
    @ObservationIgnored private var from: String?
    @ObservationIgnored private var earlier = false
    @ObservationIgnored private var wantsOlder = false
    /// Kept for when it is gone back to: it reads nothing until then.
    @ObservationIgnored private var resting = false
    /// The thread's last error, not to be shown again once dismissed.
    @ObservationIgnored private var dismissed: String?

    /// Whose box it is, for what the box is given before the chat is there.
    @MainActor private final class Owner { weak var chat: LiveChat? }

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
            source: .init(commands: { @MainActor _, _ in
                              guard let chat = owner.chat else { return [] }
                              return await ChatCommands.menu(for: chat)
                          },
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
                           other: { owner.chat?.hear($0) },
                           nextMode: { try await owner.chat?.nextMode() }))
        chat = TerminalChat(transcript: ChatTranscript(), composer: composer, context: context,
                            openLink: { owner.chat?.onEvent(.openLink($0)) }, openFile: { owner.chat?.onEvent(.openFile(path: $0, line: $1)) })
        owner.chat = self
        chat.onFail = { [weak self] in self?.error = String(localized: "The conversation could not be read.") }
        chat.onNearTop = { [weak self] in
            guard let self, earlier, !wantsOlder else { return }
            wantsOlder = true
            chat.askedOlder()
            read()
        }
        chat.onThread = { [weak self] in self?.onEvent(.openThread($0)) }
        chat.onReview = { [weak self] turn in self?.perform { try await self?.review(turn) } }
        chat.onSteer = { [weak self] message in self?.perform { try await self?.steer(message: message) } }
        chat.onUnqueue = { [weak self] message in self?.perform { try await self?.unqueue(message) } }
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
                if older { wantsOlder = false }
                from = snapshot["from"]?.string
                earlier = snapshot["earlier"]?.bool ?? false
                await take(snapshot, older: older)
            } catch {
                self?.failedToRead(error)
                // Not asked for again by itself: the reader is told, and may.
                if older, let self { wantsOlder = false; chat.failedOlder() }
            }
            let took = ContinuousClock.now - begun
            try? await Task.sleep(for: max(.milliseconds(50), min(took * 3, .seconds(1))))
            guard let self else { return }
            reading = nil
            if stale, !resting { read() }
        }
    }

    private func failedToRead(_ error: any Error) { if !retired, thread == nil { self.error = error.localizedDescription } }

    private func take(_ snapshot: JSONValue, older: Bool) async {
        guard let read = await Task.detached(priority: .userInitiated, operation: { ChatThread(snapshot: snapshot) }).value, !retired else {
            if older { chat.failedOlder() }
            return
        }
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
        chat.receive(snapshot, earlier: earlier, older: older)
        chat.setSending(sent)
        takeBack(read)
        if read.error == nil { dismissed = nil } else if read.error != dismissed, !read.running { error = read.error }
        refresh()
        guard first else { return }
        await readTraits()
        if let provider = selection?.provider ?? usable.first, !usable.isEmpty { Task { [weak self] in await self?.readModels(provider) } }
    }

    // MARK: What is asked

    private static func key(_ request: ChatThread.Request) -> String { "\(request.id):\(request.generation ?? ""):\(request.refusals.count)" }
    private var asked: ChatThread.Request? { thread?.requests.first { !answered.contains(Self.key($0)) } }
    var permission: AgentPermissionPrompt? { asked?.prompt }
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

    /// Mid-turn it goes into the turn at work (steers), as Return does in both CLIs; the engine keeps a command waiting for that
    /// turn to end, as it runs as a turn of its own.
    private func send(_ text: String, files: [ChatAttachment]) async throws {
        guard !retired, let selection else { throw ChatRPCError(message: String(localized: "Not connected to the backend.")) }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if files.isEmpty, try await ChatCommands.run(text, on: self, in: chat) { return }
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
                "modelSelection": Self.json(selection), "dispatchMode": "steer",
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

    // MARK: As a `ChatAgent`

    var abilities: ChatAbilities {
        [.modelPanel, .modelByName, .effort, .fast, .permissions, .plan, .status, .compact, .fork, .newChat, .rename, .changes]
    }

    func prompt(_ text: String, files: [ChatAttachment]) async throws { try await send(text, files: files) }

    /// The ACP bridge's commands for this chat's agent.
    func availableCommands() async -> [ChatCommand] {
        var provider = selection.map { JSONValue.string($0.provider) } ?? .null
        if provider == .null { provider = (try? await backend.snapshot(threadID: context.threadId))?["thread"]?["modelSelection"]?["provider"] ?? .null }
        let answer = try? await backend.call("provider.listCommands", params: ["provider": provider, "cwd": .string(context.cwd), "threadId": .string(context.threadId)])
        return (answer?["commands"]?.array ?? []).compactMap(ChatCommand.init)
    }

    func setEffort(_ level: String) async throws {
        let levels = traits?.effortLevels ?? []
        guard let found = levels.first(where: { $0.value.caseInsensitiveCompare(level) == .orderedSame || $0.label.caseInsensitiveCompare(level) == .orderedSame }) else {
            throw ChatRPCError(message: levels.isEmpty ? String(localized: "This model has no effort to set.")
                : String(localized: "Effort is one of: \(levels.map(\.value).joined(separator: ", ")).")) }
        hear(["type": "effort", "value": .string(found.value)])
    }

    func setFast(_ on: Bool?) async throws {
        guard traits?.supportsFastMode == true else { throw ChatRPCError(message: String(localized: "This model has no fast mode.")) }
        hear(["type": "fastMode", "on": .bool(on ?? !(traits?.fastModeEnabled ?? false))])
    }

    func setPlan(_ on: Bool) async throws { try await setInteraction(on ? "plan" : "default") }

    /// Shift-Tab: Plan mode on or off, as Codex's CLI has it. Claude's also has accept-edits between, a mode a chat has not.
    func nextMode() async throws { try await setInteraction(interactionMode == "plan" ? "default" : "plan") }

    func compact() async throws { _ = try await backend.call("provider.compactThread", params: ["threadId": .string(context.threadId)]) }

    func rename(_ title: String) async throws { try await dispatch("thread.meta.update", ["title": .string(title)]) }

    func fork() async throws { try await forkChat(as: nil) }

    /// `/model sonnet`: the model of the chat's agent whose name or slug that is, or begins so.
    func chooseModel(named words: String) async throws {
        guard let provider = selection?.provider else { return }
        if models[provider]?.isEmpty ?? true { modelsRead.remove(provider); await readModels(provider) }
        let list = models[provider] ?? [], wanted = words.lowercased()
        let found = list.first { $0.slug.lowercased() == wanted || $0.title.lowercased() == wanted }
            ?? list.first { $0.slug.lowercased().hasPrefix(wanted) || $0.title.lowercased().hasPrefix(wanted) }
            ?? list.first { $0.title.lowercased().contains(wanted) }
        guard let found else {
            throw ChatRPCError(message: String(localized: "\(agentName) has no model called “\(words)”."))
        }
        try await choose(provider, found.slug, effort: nil)
    }

    /// What `/status` tells: the model and its effort, the access, the mode and how full the conversation is.
    var statusLines: [String] {
        var lines: [String] = []
        if let selection {
            let name = models[selection.provider]?.first { $0.slug == selection.model }?.title ?? selection.model
            lines.append(String(localized: "Model: \(agentName) \(name)") + (traits?.effort.map { " · \($0)" } ?? ""))
        }
        lines.append(runtimeMode == "full-access" ? String(localized: "Access: full access") : String(localized: "Access: asks first"))
        if interactionMode == "plan" { lines.append(String(localized: "Mode: plan")) }
        if let usage = thread?.usage { lines += Self.meter(usage).lines }
        lines.append(String(localized: "Folder: \(context.cwd)"))
        return lines
    }

    /// Another chat with the same agent and model, in the same folder, empty: `/new`, and `/clear`, which would otherwise start
    /// a conversation the chat does not know of.
    func startNew(saying first: String?) async throws {
        let snapshot = try await backend.snapshot(threadID: context.threadId)
        guard let source = snapshot["thread"], let selection else { return }
        // A session pane's chat starts knowing what the session's agent knows, which only the pane's own new chat asks for.
        if let worktree = source["worktreePath"]?.string, !worktree.isEmpty {
            throw ChatRPCError(message: String(localized: "Start a new chat with + in the pane’s tab row, so it knows what the session’s agent knows."))
        }
        let id = UUID().uuidString.lowercased()
        var command: [String: JSONValue] = [
            "projectId": .string(thread?.projectID ?? context.projectId), "title": .string(ChatProject.untitled),
            "modelSelection": Self.json(selection), "runtimeMode": .string(runtimeMode), "interactionMode": "default"]
        for name in ["envMode", "branch", "worktreePath", "workingDirectory"] { command[name] = source[name] ?? .null }
        if command["envMode"] == .null { command["envMode"] = "local" }
        try await dispatch("thread.create", command, thread: id)
        if let first, !first.isEmpty {
            try await dispatch("thread.turn.start", [
                "message": ["messageId": .string(UUID().uuidString.lowercased()), "role": "user", "text": .string(first), "attachments": []],
                "modelSelection": Self.json(selection), "dispatchMode": "queue",
                "runtimeMode": .string(runtimeMode), "interactionMode": "default"], thread: id)
        }
        onEvent(.openThread(id))
    }

    /// The folder's changes, untracked files with them, over the chat as a turn's are.
    func showChanges() async throws {
        guard review == nil else { return }
        let answer = try await backend.call("projects.workingDiff", params: ["threadId": .string(context.threadId), "cwd": .string(context.cwd)])
        guard !retired, review == nil, let patch = answer["diff"]?.string else { return }
        guard !patch.isEmpty else { throw ChatRPCError(message: String(localized: "There are no changes in this folder.")) }
        let model = NativeDocumentFeatureFactory().patch(worktree: context.cwd, baseURL: URL(fileURLWithPath: context.cwd), diff: patch)
        model.show()
        review = model
    }

    /// Synara's own words for it, as the engine has no turn to take up again.
    private func resume() {
        Task {
            do {
                try await send("Continue the interrupted task from the existing conversation and working state. First verify which operations have already completed; avoid repeating them and resume the remaining work.", files: [])
            } catch { self.error = error.localizedDescription }
        }
    }

    /// As its CLI stops: Codex's puts what was queued back into the box, Claude's runs the first of it next. Each message shown
    /// queued is asked back by name, so one this chat has not read yet is not taken without coming back: it runs next.
    private func stop() async throws {
        if AgentDrivers.of(chatProvider: selection?.provider)?.stopGivesBackQueued == true {
            // One whose images could not be read stays queued, and runs next, rather than coming back without them.
            for said in thread?.queued ?? [] { try? await takeBack(said) }
        }
        try await dispatch("thread.turn.interrupt", ["requestedBy": "user"])
    }

    /// A queued message's ×: back into the box, as Up gives one back in the CLIs.
    func unqueue(_ message: String) async throws {
        guard let said = ((thread?.queued ?? []) + (thread?.stranded ?? [])).first(where: { $0.id == message }) else { return }
        try await takeBack(said)
    }

    /// Asks the engine for a queued message back, its images read first: the message goes with them.
    private func takeBack(_ said: ChatThread.Said) async throws {
        guard !takingBack.contains(where: { $0.said.id == said.id }) else { return }
        var files: [ChatAttachment] = [], thumbnails: [String: NSImage] = [:]
        for image in said.images {
            let read = try await backend.call("attachments.read", params: ["attachmentId": .string(image.id)])
            guard let data = read["dataBase64"]?.string.flatMap({ Data(base64Encoded: $0) }),
                  let file = await Self.keep(.init(name: image.name, mimeType: read["mimeType"]?.string ?? image.mimeType, data: data)) else {
                throw ChatRPCError(message: String(localized: "\(image.name) could not be read, so the message stays queued."))
            }
            files.append(file)
            thumbnails[file.id.uuidString] = NSImage(data: data)
        }
        // Asked twice meanwhile (a second Escape, × then Stop), it comes back once.
        guard !takingBack.contains(where: { $0.said.id == said.id }) else { return }
        takingBack.append(.init(said: said, files: files, thumbnails: thumbnails))
        do { try await dispatch("thread.turn.unqueue", ["messageId": .string(said.id)]) } catch {
            takingBack.removeAll { $0.said.id == said.id }
            throw error
        }
    }

    /// The messages asked back that the thread has let go of, into the box in their order; those it no longer has queued but
    /// still has went to the agent first.
    private func takeBack(_ read: ChatThread) {
        guard !takingBack.isEmpty else { return }
        let there = Set(read.said.map(\.id)), waiting = Set((read.queued + read.stranded).map(\.id))
        // Those that started meanwhile stay sent; the rest come back together once the thread has let all of them go, in
        // the order they were sent.
        takingBack.removeAll { there.contains($0.said.id) && !waiting.contains($0.said.id) }
        guard !takingBack.contains(where: { there.contains($0.said.id) }) else { return }
        let back = takingBack
        takingBack = []
        guard !back.isEmpty else { return }
        chat.composer.give(back: back.map(\.said.text).filter { !$0.isEmpty }.joined(separator: "\n"), files: back.flatMap(\.files),
                           thumbnails: back.reduce(into: [:]) { $0.merge($1.thumbnails) { $1 } })
    }
    /// A queued message goes into the turn at work now.
    func steer(message: String) async throws { try await dispatch("thread.turn.steer", ["messageId": .string(message)]) }

    /// The conversation has an agent of its own for good, as the engine decides it (`bound_provider`).
    private var started: Bool { thread?.bound == true }

    /// Another chat that knows all of this one, in the same folder; with `selection`, with that agent and model.
    private func forkChat(as other: ChatThreadShell.ModelSelection?) async throws {
        let snapshot = try await backend.snapshot(threadID: context.threadId)
        guard let source = snapshot["thread"], let selection = other ?? selection else { return }
        let id = UUID().uuidString.lowercased(), kept = ["role", "text", "attachments", "turnId", "createdAt", "updatedAt"]
        // What waits in the queue, or was left there, no agent has had: it is not said in the new chat.
        let unsaid = Set(["queuedMessageIds", "strandedMessageIds"].flatMap { (source[$0]?.array ?? []).compactMap(\.string) })
        let messages: [JSONValue] = (source["messages"]?.array ?? []).compactMap { message in
            guard let from = message["id"], message["streaming"]?.bool != true, ["user", "assistant"].contains(message["role"]?.string ?? ""),
                  !unsaid.contains(from.string ?? "") else { return nil }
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
        // What was being written goes on there.
        Self.moveDraft(of: context.threadId, to: id, box: chat.composer)
        onEvent(.openThread(id))
    }

    /// The draft kept for `from` (`chat.draft.<thread>`) becomes `to`'s.
    private static func moveDraft(of from: String, to: String, box: TerminalComposer) {
        let text = box.takeText()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        UserDefaults.standard.set(text, forKey: "chat.draft." + to)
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
        // A conversation stays with its agent: another one goes on with it in a new chat, told what was said here.
        if let current = selection?.provider, provider != current, started {
            var options: JSONValue?
            if let effort { options = await ChatModelCatalog.shared.setEffort(provider: provider, model: model, runtime: reported[provider] ?? [], options: [:], value: effort) }
            return try await forkChat(as: .init(provider: provider, model: model, options: options))
        }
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
