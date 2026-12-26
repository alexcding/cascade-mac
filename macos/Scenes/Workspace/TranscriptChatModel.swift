import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// One bubble of a session's conversation, as `/api/agent/transcript` reads it from the CLI's own
/// transcript: a person's prompt, or everything the agent did until the next one.
struct TranscriptTurn: Codable, Equatable, Identifiable, Sendable {
    enum Role: String, Codable, Sendable { case user, assistant }
    let id: String
    let role: Role
    let timestamp: String?
    /// When the agent was last seen working in this turn.
    let ended: String?
    let model: String?
    let blocks: [TranscriptBlock]

    var text: String {
        blocks.filter { $0.type == .text }.compactMap(\.text).joined(separator: "\n\n")
    }
    var date: Date? { Self.parse(timestamp) }
    var endDate: Date? { Self.parse(ended) }

    static func parse(_ timestamp: String?) -> Date? { timestamp.flatMap(backendTimestamp) }
}

/// Text, thinking, or a tool call with its output and, for a file edit, both sides of it.
struct TranscriptBlock: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case text, thinking, tool }
    let type: Kind
    let text: String?
    let id: String?
    let name: String?
    let summary: String?
    let command: String?
    let path: String?
    let old: String?
    let new: String?
    let output: String?
    let isError: Bool?
    /// What a tool does, in kinds every CLI shares: `run`, `read`, `edit`, `create`, `search`,
    /// `fetch`, `web`, `delegate`, `plan` or `other`. Its adapter in the backend says, from the
    /// CLI's own tool name, so the page never reads one.
    var kind: String? = nil
}

/// What the agent is doing, as its transcript shows it: `thinking`, or a tool's kind with what it
/// runs or touches. The same for every CLI.
struct AgentActivity: Codable, Equatable, Sendable {
    let kind: String
    var detail: String? = nil
}

struct AgentTranscript: Decodable, Sendable {
    let revision: String
    /// Absent when the caller already holds `revision`.
    let turns: [TranscriptTurn]?
    /// The CLI's hook install: `installed`, `outdated` or `absent`.
    let hooks: String?
    /// When the transcript last showed the agent back at its prompt, with no turn since.
    var atPrompt: String? = nil
    /// The agent waits on a question in its terminal that its hooks do not report.
    var asking: Bool? = nil
    /// What its CLI can do, which the chat goes by instead of the CLI's name.
    var agent: AgentProfile? = nil
    /// What the agent is doing, as its last turn shows it.
    var activity: AgentActivity? = nil
}

/// A file a message carries: placed in a composer's message as a chip, or attached in the page, and pasted into the terminal ahead
/// of the message as a drop onto the terminal would paste it, so an agent that attaches a pasted
/// path (Claude Code) gets the file.
struct ChatAttachment: Equatable, Identifiable, Sendable {
    let id = UUID()
    /// The shell-escaped path, as `TerminalPastePayload` types it.
    let path: String
    let name: String

    init(path: String, name: String) {
        self.path = path
        self.name = name
    }
}

/// A chat view over a session's terminal (prototype). The terminal stays the source of truth: the
/// conversation is read back from the transcript the agent writes, and a sent message is typed
/// into the terminal exactly as a person would paste it.
///
/// The conversation and its message box are a chat's (`ChatPageModel`), handed the transcript as
/// a thread (`TranscriptPageBackend`) that it cannot edit; or, with Settings' new chat view on, the
/// app's own with no page at all (`TerminalChat`). What is written in the composer is the
/// page's; a message sent from it comes here (`composerRequest`), and the composer is told what
/// became of it (`TerminalComposerState`). Each poll reads the transcript's turns for the agent's state, and the thread when they or the approvals
/// waiting changed, pushing it to the page only when its `snapshotSequence` moved on.
///
/// The chat has no queue: a message is typed as it is sent, mid-turn too, and the CLI queues it its own way.
/// What becomes of it is read back from the transcript and the terminal. One thing stops it: a question up
/// in the terminal the chat covers, which its Enter would answer. The message then goes back into the box.
@MainActor @Observable final class TranscriptChatModel {
    /// The conversation as the page shows it.
    struct Thread {
        /// The thread id, project and folder the page shows it under; `readOnly` and `terminal` are set for it.
        var context: ChatPageContext
        /// `{revision, snapshot}` from the transcript endpoint with `format=thread`. Given the last
        /// revision, a backend that can tell may leave `snapshot` out when nothing changed.
        var read: (_ since: String?) async throws -> JSONValue
        /// The chat backend's RPC, for the page's reads of the worktree (`context.cwd`); nil
        /// refuses them.
        var files: (@Sendable (_ method: String, _ params: JSONValue) async throws -> JSONValue)? = nil
    }

    /// How the chat reaches its terminal's approval requests.
    struct Permissions {
        /// The terminal's run id, which names it to its hooks; nil until it has started.
        let runID: () -> String?
        let watch: (_ runID: String, _ watcher: PermissionWatcher) -> Void
        let unwatch: (_ runID: String) -> Void
        let answer: (_ id: String, _ decision: String) async throws -> Void
        /// Answers the agent's questions.
        var reply: (_ id: String, _ reply: AgentPromptReply) async throws -> Void = { _, _ in throw TranscriptPageBackend.unavailable }
    }

    /// What the page is told of the messages sent, pushed on its `terminal` channel as it changes.
    struct TerminalComposerState: Encodable, Equatable, Sendable {
        /// A message the terminal was not given, for the composer to take back, with its files.
        struct Returned: Encodable, Equatable, Sendable {
            struct File: Encodable, Equatable, Sendable { let id: String, name: String, path: String }
            let id: String
            let text: String
            let files: [File]
        }
        /// Messages on their way, or typed and not in the transcript yet, in the order they were sent.
        var pending: [String] = []
        var error: String?
        var returned: Returned?
    }

    private(set) var turns: [TranscriptTurn] = [] { didSet { composerChanged() } }
    private(set) var loaded = false
    /// What went wrong, for the page to say: the last message's failure until the next is sent or it
    /// is dismissed, else the last read's.
    var error: String? { sendError ?? readError }
    private var sendError: String? { didSet { composerChanged() } }
    private var readError: String? { didSet { composerChanged() } }
    /// Stops the message being typed at its next key: the chat leaving the screen, the agent
    /// restarting, or Stop.
    @ObservationIgnored private(set) var stopTyping = false
    private(set) var retired = false
    private struct Message: Identifiable { let id = UUID(); let text: String; let files: [ChatAttachment]; var sentAt = Date() }
    /// The message being typed now, or about to be, as the agent starts.
    private var outgoing: Message? { didSet { composerChanged() } }
    var sending: Bool { outgoing != nil }
    /// Messages typed that the transcript does not have yet, shown as sent until it has: the CLI has them.
    private var pending: [Message] = [] { didSet { composerChanged() } }
    var pendingPrompts: [String] { pending.map { Self.shown($0.text, with: $0.files) } }
    /// A message for the composer to take back: one that Stop or a question in the terminal stopped. Kept until the page says it has it, as the page may not be up.
    private(set) var returned: TerminalComposerState.Returned? { didSet { composerChanged() } }
    /// Writes an image to a file the terminal can be given, and answers its escaped path.
    @ObservationIgnored private let stage: (TerminalPastePayload.Stageable) async -> String?
    /// Images the page saved for a message, by the id it names them with.
    @ObservationIgnored private var saved: [String: ChatAttachment] = [:]
    @ObservationIgnored private var composerPushScheduled = false
    /// A tool approval the agent is waiting on; it is answered here, not in the terminal.
    private(set) var permission: AgentPermissionPrompt? { didSet { composerChanged() } }
    /// The CLI's hook install, as the last read reported it.
    private(set) var hooks: String?
    /// What the CLI can do, as the last read reported it.
    @ObservationIgnored private var profile: AgentProfile?
    /// Bumped to hand the keyboard to the message field.
    private(set) var focusRequest = 0
    /// The last request the view acted on; not drawn.
    @ObservationIgnored private(set) var focusTaken = 0
    let agentName: String
    /// The list or prompt a command opened in the terminal, over the message box while it is up; none
    /// for a CLI whose lists the app does not read.
    let menus: AgentMenuModel?
    /// When a command was last typed: its list is looked for closely for a few seconds after.
    @ObservationIgnored private var commandAt: Date?
    @ObservationIgnored private var menuUp = false
    /// How long a message waits for an agent that is starting to be seen at its prompt.
    private static let startsWithin: TimeInterval = 8
    /// The terminal's rows; nil when it has none to show.
    @ObservationIgnored private let screen: () async -> [String]?
    @ObservationIgnored private let remoteDriver: (any AgentDriver)?
    /// The CLI's own prompt, if those rows show it.
    @ObservationIgnored private let promptLine: ([String]) -> AgentPromptLine?
    @ObservationIgnored private var watchingMenus: Task<Void, Never>?

    @ObservationIgnored private var revision: String?
    @ObservationIgnored private let load: (_ since: String?) async throws -> AgentTranscript
    /// `load` for the poll: it may take its time to answer, until there is something newer.
    @ObservationIgnored private let loadNext: (_ since: String?) async throws -> AgentTranscript
    /// Types a message into the terminal, calling `clear` before each write it makes.
    @ObservationIgnored private let deliver: Deliver
    /// Stops the agent's turn, as Escape does in its terminal.
    @ObservationIgnored private let interruptAgent: () async throws -> Void
    /// The CLI's commands in this worktree, for the composer's `/`; nil offers none.
    @ObservationIgnored private let commands: (() async -> [AgentCommand])?
    @ObservationIgnored private let permissions: Permissions
    @ObservationIgnored private let showTerminal: () -> Void
    /// Opens a link from the conversation beside it; false when it cannot, and the system browser does.
    @ObservationIgnored private let openLink: (URL) -> Bool
    /// Opens a file the conversation names, at a line when it gives one.
    @ObservationIgnored private let openFile: (_ path: String, _ line: Int?) -> Void
    /// Fork Session: a new session carrying this conversation on; none for another Mac's session.
    @ObservationIgnored private let forkSession: (() -> Void)?
    /// Files on this Mac can go with a message: not to another Mac's agent, which cannot read them.
    let takesFiles: Bool
    @ObservationIgnored private let thread: Thread
    @ObservationIgnored private let makePage: (ChatPageContext, any ChatPageBackend) -> ChatPageModel
    /// The thread's revision as last read, which the next read passes as `since`.
    @ObservationIgnored private var threadRevision: String?
    /// The newest `snapshotSequence` the page has been given.
    @ObservationIgnored private var shownSequence: Double = -1
    /// The transcript or the approvals changed since the thread was last read.
    @ObservationIgnored private var threadStale = true
    /// The page has only the conversation's end, which a long one opens with; the rest is read next.
    @ObservationIgnored private var threadPartial = false
    @ObservationIgnored private var readingThread = false
    @ObservationIgnored private var watchedRun: String?
    @ObservationIgnored private var polling: Task<Void, Never>?
    /// How often the transcript is read while shown: each read is a request to another Mac for
    /// that Mac's session.
    @ObservationIgnored private let interval: Duration
    @ObservationIgnored private var failedReads = 0
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var idle = false
    /// An approval or a question may be up in the terminal, which typed keys would answer.
    @ObservationIgnored private var asking = false { didSet { askingChanged() } }
    /// The transcript shows a question up in the terminal that no hook reports.
    @ObservationIgnored private var transcriptAsking = false { didSet { askingChanged() } }
    /// When the agent was last seen starting work: a hook's turn start, or a message typed here.
    /// A transcript's word that it is at its prompt counts only if it is newer than this.
    @ObservationIgnored private var busySince: Date?
    @ObservationIgnored private var transcriptAtPrompt: Date?
    @ObservationIgnored private var agentStartedAt: Date?
    /// Seen at its prompt since it started, or typed at. Until then a message waits a few seconds: the agent
    /// would lose what is typed as it starts, or ask something first (trust this folder, review its hooks).
    @ObservationIgnored private var ready = false
    /// The first report decides `ready` even when it matches the defaults.
    @ObservationIgnored private var stateReported = false
    /// Built on first show and kept while the model lives, so switching back is immediate.
    private(set) var page: ChatPageModel?
    /// The same drawn with no page, where the new chat view is on; then there is no `page`.
    private(set) var native: TerminalChat?
    /// The files of `returned`, for a box with no page.
    @ObservationIgnored private var returnedFiles: [ChatAttachment] = []

    /// `submit` is the key that sends what was typed.
    typealias Deliver = (_ text: String, _ attachments: [ChatAttachment], _ submit: String,
                         _ clear: @escaping @MainActor () async throws -> Void) async throws -> Void

    init(agentName: String,
         load: @escaping (_ since: String?) async throws -> AgentTranscript,
         loadNext: ((_ since: String?) async throws -> AgentTranscript)? = nil,
         deliver: @escaping Deliver,
         interrupt: @escaping () async throws -> Void = {},
         commands: (() async -> [AgentCommand])? = nil,
         menus: AgentMenuModel? = nil,
         screen: @escaping () async -> [String]? = { nil },
         remoteDriver: (any AgentDriver)? = nil,
         promptLine: @escaping ([String]) -> AgentPromptLine? = { _ in nil },
         permissions: Permissions,
         thread: Thread,
         showTerminal: @escaping () -> Void = {},
         openLink: @escaping (URL) -> Bool = { _ in false },
         openFile: @escaping (_ path: String, _ line: Int?) -> Void = { _, _ in },
         fork: (() -> Void)? = {},
         takesFiles: Bool = true,
         placeholder: String? = nil,
         stage: @escaping (TerminalPastePayload.Stageable) async -> String? = { await TerminalPastePayload.stage($0) },
         interval: Duration = .seconds(1),
         makePage: @escaping (ChatPageContext, any ChatPageBackend) -> ChatPageModel = { ChatPageModel(context: $0, backend: $1) }) {
        self.agentName = agentName
        self.load = load
        self.loadNext = loadNext ?? load
        self.deliver = deliver
        interruptAgent = interrupt
        self.commands = commands
        self.menus = menus
        self.screen = screen
        self.remoteDriver = remoteDriver
        self.promptLine = promptLine
        self.permissions = permissions
        var thread = thread
        thread.context.readOnly = true
        thread.context.terminal = .init(takesFiles: takesFiles, placeholder: placeholder)
        self.thread = thread
        self.showTerminal = showTerminal
        self.openLink = openLink
        self.openFile = openFile
        self.forkSession = fork
        self.takesFiles = takesFiles
        self.stage = stage
        self.interval = interval
        self.makePage = makePage
        menus?.onChange = { [weak self] in self?.menuChanged() }
    }

    func requestFocus() { if !retired { focusRequest &+= 1 } }
    func focusWasTaken() { focusTaken = focusRequest }
    func zoom(_ delta: Double?) {
        if !retired { ChatPageZoom.step(delta) }
    }

    /// Fork Session is offered once the agent has answered: there is a conversation to carry on.
    var forks: Bool { forkSession != nil }
    var canFork: Bool { !retired && forks && turns.contains { $0.role == .assistant } }
    func fork() { if canFork { forkSession?() } }

    /// Polls only while shown. An unchanged transcript answers with its revision alone.
    func appear() {
        guard !retired, polling == nil else { return }
        if page == nil, native == nil {
            native = makeNative()
            if native == nil { makeWebPage() }
            composerChanged()
        }
        // Holds the model only while it polls, so a model nobody keeps ends its loop.
        polling = Task { [weak self] in
            while !Task.isCancelled, await self?.poll() == true {
                try? await Task.sleep(for: self?.pollDelay ?? .seconds(1))
            }
        }
        guard menus != nil else { return }
        watchingMenus = Task { [weak self] in
            while !Task.isCancelled, let delay = await self?.lookForMenu() { try? await Task.sleep(for: delay) }
        }
    }

    private func makeWebPage() {
        let backend = TranscriptPageBackend(
            read: { [weak self] in
                guard let self else { throw TranscriptPageBackend.unavailable }
                return try await self.readThread()
            },
            respond: { [weak self] id, decision in
                guard let self else { throw TranscriptPageBackend.unavailable }
                return try await self.respond(to: id, decision: decision)
            },
            answer: { [weak self] id, answers in
                guard let self else { throw TranscriptPageBackend.unavailable }
                return try await self.answer(id, answers: answers)
            },
            worktree: thread.context.cwd,
            files: thread.files,
            compose: { [weak self] method, params in
                guard let self else { throw TranscriptPageBackend.unavailable }
                return try await self.composerRequest(method, params)
            })
        let page = makePage(thread.context, backend)
        page.onEvent = { [weak self] event in self?.pageEvent(event) }
        self.page = page
    }

    // MARK: With no page

    /// None where the new chat view is off or not there.
    private func makeNative() -> TerminalChat? {
        guard let transcript = ChatTranscript.make() else { return nil }
        let context = thread.context, files = thread.files, draft = "workspace.chatDraft.\(context.threadId)"
        let composer = TerminalComposer(
            box: ChatPageComposer(), place: .init(agent: nil, folder: files == nil ? "" : context.cwd),
            source: .init(commands: { [weak self] _, _ in await self?.commandRows() ?? [] },
                          files: { folder, query in ComposerCompletion.Source.files(try? await files?("projects.searchEntries", ComposerCompletion.Source.search(query, in: folder))) }),
            placeholder: context.terminal?.placeholder ?? String(localized: "Ask \(agentName) anything, / for commands, @ for files"), takesFiles: takesFiles,
            session: .init(
                send: { [weak self] text, files in
                    guard let self else { throw TranscriptPageBackend.unavailable }
                    try await accept(text, files: files)
                },
                stop: { [weak self] in try await self?.interrupt() },
                save: { [weak self] image in
                    guard let type = UTType(mimeType: image.mimeType) else { return nil }
                    return await self?.stageImage(image.data, type, name: image.name)
                },
                history: { [weak self] in
                    guard let self else { return [] }
                    return turns.filter { $0.role == .user }.map(\.text).filter { !$0.isEmpty } + pending.map(\.text)
                },
                failed: { [weak self] message in self?.sendError = message },
                // A draft stays the session's, in whichever agent it is and across relaunches.
                draft: UserDefaults.standard.string(forKey: draft) ?? "",
                keep: { text in text.isEmpty ? UserDefaults.standard.removeObject(forKey: draft) : UserDefaults.standard.set(text, forKey: draft) }))
        let chat = TerminalChat(transcript: transcript, composer: composer, context: context,
                                openLink: { [weak self] url in self?.pageEvent(.openLink(url)) },
                                openFile: { [weak self] path, line in self?.pageEvent(.openFile(path: path, line: line)) })
        chat.onFail = { [weak self] in self?.leaveNative() }
        return chat
    }

    /// The conversation is one the chat view cannot read: the page shows it, with what was in the box.
    private func leaveNative() {
        guard !retired, let native else { return }
        let left = native.composer.take()
        native.close()
        self.native = nil
        makeWebPage()
        if !left.text.isEmpty || !left.files.isEmpty { giveBack(left.text, files: left.files) }
        composerChanged()
    }

    private func commandRows() async -> [ComposerCompletion.Menu.Row] {
        (await commands?() ?? []).map { ComposerCompletion.Source.command($0.name, detail: Self.detail(of: $0)) }
    }
    private static func detail(of command: AgentCommand) -> String? {
        let detail = [command.hint, command.description].filter { !$0.isEmpty }.joined(separator: "  ").trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? nil : detail
    }

    /// The person's answer to the approval on screen, in the page's words for it (`TranscriptPageBackend.decision`).
    func decide(_ prompt: AgentPermissionPrompt, _ decision: String) async throws {
        try VoiceGuard.check("terminal.answer", [:])
        do { _ = try await respond(to: prompt.id, decision: decision) } catch { answerFailed(error, to: prompt) }
    }
    /// And to its questions; none declines them.
    func reply(to prompt: AgentPermissionPrompt, answers: [String: [String]]) async throws {
        try VoiceGuard.check("terminal.answer", [:])
        do { _ = try await answer(prompt.id, answers: answers) } catch { answerFailed(error, to: prompt) }
    }
    /// It still waits, and is asked again; but one that is gone was answered in the terminal, or given up.
    private func answerFailed(_ error: Error, to prompt: AgentPermissionPrompt) {
        guard !retired else { return }
        if case BackendError.http(410) = error { return }
        sendError = error.localizedDescription
        if permission == nil, watchedRun != nil { permission = prompt }
    }

    func dismissError() { sendError = nil; readError = nil }

    /// Tells the chat with no page what a page is pushed (`TerminalComposerState`), and whether the agent works.
    private func tellNative() {
        guard let native else { return }
        native.setSending((pending + (outgoing.map { [$0] } ?? [])).map { SentMessage(id: $0.id, text: Self.shown($0.text, with: $0.files), had: nil) })
        native.composer.setRunning(!atPrompt && (busy || native.threadRuns))
        guard let back = returned else { return }
        let files = returnedFiles
        returned = nil
        returnedFiles = []
        native.composer.give(back: back.text, files: files)
    }

    /// Reads the terminal for a list while the agent does not work, and answers how long to wait before the
    /// next look. What is said to be asked is no reason not to: after a relaunch that is only a guess.
    private func lookForMenu() async -> Duration? {
        guard !retired, let menus else { return nil }
        if !sending {
            await menus.look(lists: !busy && permission == nil)
            updateReady()
            settlePending()
        }
        let close = menus.menu != nil || commandAt.map { Date().timeIntervalSince($0) < 5 } == true
        return close ? .milliseconds(200) : .seconds(1)
    }

    private func menuChanged() {
        guard !retired else { return }
        composerChanged()
        let up = menus?.menu != nil
        // The message box takes the keyboard back from the list.
        if menuUp, !up { requestFocus() }
        menuUp = up
        // A command is answered by its list, and the transcript may never have it.
        if up { pending.removeAll { $0.text.hasPrefix("/") } }
    }

    /// Leaves the chat for the terminal, for a screen only it can show.
    func openTerminal() { if !retired { showTerminal() } }

    /// The poll's pace: its interval, doubled with each read in a row that failed, to half a minute.
    private var pollDelay: Duration {
        failedReads == 0 ? interval : min(interval * (1 << min(failedReads, 5)), .seconds(30))
    }

    private func poll() async -> Bool {
        guard !retired else { return false }
        watchPermissions()
        await refresh(using: loadNext)
        return true
    }

    private func pageEvent(_ event: ChatPageEvent) {
        guard !retired else { return }
        switch event {
        case .openLink(let url):
            if !openLink(url) { NSWorkspace.shared.open(url) }
        case .openFile(let path, let line):
            openFile(path, line)
        case .revealFile(let path):
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        // A transcript has no turn diffs of the chat engine's, no providers to manage, and no
        // other chats to open.
        case .openTurnDiff, .openSettings, .openThread:
            break
        }
    }

    // MARK: The page's thread

    /// Reads the thread for the page, which asks when it comes up and when it wants it again.
    private func readThread() async throws -> JSONValue {
        guard !retired else { throw TranscriptPageBackend.unavailable }
        let reply = try await thread.read(nil)
        guard !retired else { throw TranscriptPageBackend.unavailable }
        if let revision = reply["revision"]?.string { threadRevision = revision }
        let snapshot = reply["snapshot"] ?? .null
        // What the page has now, though the page before it, reloaded since, had more.
        if let sequence = snapshot["snapshotSequence"]?.number { shownSequence = sequence }
        threadPartial = reply["partial"] == .bool(true)
        if threadPartial {
            threadStale = true
            Task { await self.refreshThread() }
        }
        return snapshot
    }

    /// Reads the thread again when the transcript or its approvals changed, and gives it to the
    /// page only when it moved on from what the page has.
    func refreshThread() async {
        guard !retired, page != nil || native != nil, threadStale, !readingThread else { return }
        threadStale = false
        readingThread = true
        defer { readingThread = false }
        do {
            let reply = try await thread.read(threadRevision)
            guard !retired else { return }
            let revision = reply["revision"]?.string
            // Left out: the backend says nothing changed since `threadRevision`.
            guard let snapshot = reply["snapshot"], let sequence = snapshot["snapshotSequence"]?.number,
                  snapshot["thread"].map({ !$0.isNull }) == true else {
                if let revision { threadRevision = revision }
                return
            }
            if sequence <= shownSequence || show(snapshot) {
                shownSequence = max(shownSequence, sequence)
                if let revision { threadRevision = revision }
                threadPartial = reply["partial"] == .bool(true)
            }
            // Not taken by a page still coming up, or only the end again: the next poll reads on.
            if threadPartial { threadStale = true }
        } catch {
            // Read again on the next poll.
            threadStale = true
        }
    }

    /// False from a page still coming up.
    private func show(_ snapshot: JSONValue) -> Bool {
        guard let native else { return page?.receiveSnapshot(snapshot) ?? false }
        native.receive(snapshot)
        return true
    }

    /// The page's answers to the questions it asks, from its own panel; none is its Cancel, which
    /// declines them as Esc does in the terminal.
    private func answer(_ id: String, answers: [String: [String]]) async throws -> JSONValue {
        guard !retired else { throw TranscriptPageBackend.unavailable }
        // Answers for what is not a question would go back to the terminal unseen.
        if permission?.id == id, permission?.prompt.kind != "question" {
            throw ChatRPCError(message: String(localized: "The answer was not understood."), code: "invalid")
        }
        // Some answered, some not, would reach the agent as no answer: the panel stays to finish.
        if !answers.isEmpty, permission?.id == id, let questions = permission?.prompt.questions,
           questions.contains(where: { answers[$0.id] == nil }) {
            throw ChatRPCError(message: String(localized: "Answer every question."), code: "invalid")
        }
        if permission?.id == id { permission = nil }
        let reply = answers.isEmpty ? AgentPromptReply(choice: "deny") : AgentPromptReply(choice: "answer", answers: answers)
        try await permissions.reply(id, reply)
        guard !retired else { throw TranscriptPageBackend.unavailable }
        threadStale = true
        await refreshThread()
        return ["sequence": .number(max(shownSequence, 0))]
    }

    /// The page's answer to the approval it shows: `allow` or `deny` for its accept or decline,
    /// and to the terminal for one the app knows is too long to have been shown whole.
    private func respond(to id: String, decision: String) async throws -> JSONValue {
        guard !retired, var answer = TranscriptPageBackend.decision(decision) else { throw TranscriptPageBackend.unavailable }
        // Allowed only what the page showed whole: a request cut short, or a plan (the page shows a
        // request on one line), is approved in the terminal, which shows it all.
        if answer.hasPrefix("allow"), permission?.id == id, permission?.truncated == true || permission?.prompt.kind == "plan" {
            answer = "pass"
        }
        if permission?.id == id { permission = nil }
        try await permissions.answer(id, answer)
        guard !retired else { throw TranscriptPageBackend.unavailable }
        if answer == "pass" { showTerminal() }
        threadStale = true
        await refreshThread()
        return ["sequence": .number(max(shownSequence, 0))]
    }

    /// The agent's state as the terminal's hooks report it: working, or known to be at its prompt;
    /// whether it may be asking something in the terminal; and when this app started it, if it did.
    func setAgentState(busy: Bool, idle: Bool, asking: Bool = false, startedAt: Date? = nil) {
        guard !retired, !stateReported || self.busy != busy || self.idle != idle || self.asking != asking
                || agentStartedAt != startedAt else { return }
        stateReported = true
        if busy, !self.busy { busySince = Date() }
        if agentStartedAt != startedAt {
            agentStartedAt = startedAt; ready = false
            // What a message being typed has typed went to the agent that ended.
            if sending, typedSome { stopTyping = true }
        }
        self.busy = busy
        self.idle = idle
        self.asking = asking
        updateReady()
        tellNative()
    }

    /// Past whatever the agent asks before its prompt: a shell that was already running, a turn
    /// the hooks heard, or the transcript showing it at its prompt since it started. Once past,
    /// it stays past for this start.
    private func updateReady() {
        guard !ready else { return }
        let seenAtPrompt = agentStartedAt.map { started in transcriptAtPrompt.map { $0 > started } ?? false } ?? true
        ready = seenAtPrompt || idle || busy || menus?.prompt != nil
    }

    /// Back at its prompt since it last started work: after its turn's end (the hooks), or after
    /// an interrupt or a turn Codex marked as done (the transcript), which no hook reports.
    private var returnedToPrompt: Bool {
        guard let transcriptAtPrompt else { return false }
        return busySince.map { transcriptAtPrompt > $0 } ?? true
    }
    /// Known to be at its prompt, where typing into the terminal cannot answer a dialog.
    /// The terminal's own screen says so too, for a CLI that has not said it yet: a new conversation
    /// before its first message, or a command that started no turn.
    var atPrompt: Bool { ready && (idle || returnedToPrompt || !busy && menus?.prompt == .idle) }

    func disappear() {
        // Never finished into a terminal the person may be typing in now.
        if sending { stopTyping = true }
        polling?.cancel()
        polling = nil
        watchingMenus?.cancel()
        watchingMenus = nil
        if let run = watchedRun { permissions.unwatch(run) }
        watchedRun = nil
        permission = nil
        threadStale = true
    }

    /// Follows the terminal's run id, which a restart changes; a terminal still starting has none.
    private func watchPermissions() {
        guard !retired else { return }
        let run = permissions.runID()
        guard run != watchedRun else { return }
        if let old = watchedRun { permissions.unwatch(old) }
        watchedRun = run
        permission = nil
        threadStale = true
        guard let run else { return }
        permissions.watch(run, PermissionWatcher(
            show: { [weak self] prompt in
                guard let self, !self.retired else { return }
                self.permission = prompt
                // The thread shows the approvals waiting: read it now rather than on the next poll.
                self.threadStale = true
                Task { await self.refreshThread() }
            },
            movedToTerminal: { [weak self] in
                guard let self, !self.retired else { return }
                self.showTerminal()
            }))
    }

    func refresh() async { await refresh(using: load) }

    private func refresh(using load: (String?) async throws -> AgentTranscript) async {
        guard !retired else { return }
        do {
            let transcript = try await load(revision)
            guard !retired else { return }
            if let fresh = transcript.turns {
                if fresh != turns { turns = fresh }
                threadStale = true
                // Read with the turns; an unchanged transcript leaves the last word standing.
                transcriptAtPrompt = TranscriptTurn.parse(transcript.atPrompt)
                transcriptAsking = transcript.asking == true
            }
            revision = transcript.revision
            failedReads = 0
            hooks = transcript.hooks
            profile = transcript.agent
            readError = nil
        } catch {
            guard !retired, !Task.isCancelled else { return }
            failedReads += 1
            readError = error.localizedDescription
        }
        loaded = true
        updateReady()
        await refreshThread()
        // After the page has the thread, so the message does not go from it for the moment between.
        settlePending()
        tellNative()
    }

    /// Lets go of the messages the CLI has taken: one its transcript has, in words of its own for a command
    /// or a picture, or any once it is back at its prompt: a command it answered itself, or one Stop put back there.
    private func settlePending() {
        guard !pending.isEmpty else { return }
        func words(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let left = pending.filter { message in
            // Only a prompt written after the send can be it; the window drops older ones as it moves.
            let since = turns.filter { $0.role == .user && ($0.date ?? .distantPast) >= message.sentAt.addingTimeInterval(-2) }
            if !since.isEmpty, pending.count == 1 || atPrompt || message.text.hasPrefix("/")
                || since.contains(where: { words($0.text).contains(words(message.text)) }) { return false }
            return !(atPrompt && !busy && Date().timeIntervalSince(message.sentAt) > 3)
        }
        if left.count != pending.count { pending = left }
    }

    /// Takes a message and types it into the terminal. One before still being typed, a second's work, is
    /// waited for. Answers with the typing under way.
    @discardableResult func accept(_ text: String, files: [ChatAttachment] = []) async throws -> Task<Void, Never> {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if sharedSend == text, files.isEmpty { throw PtyError.inputBusy }
        guard !text.isEmpty || !files.isEmpty else { throw ChatRPCError(message: String(localized: "The answer was not understood."), code: "invalid") }
        let before = givenBack
        while sending, !retired { try await Task.sleep(for: .milliseconds(50)) }
        guard !retired else { throw TranscriptPageBackend.unavailable }
        // What stopped the one before stops this too, and some of that one may be in the prompt still.
        guard givenBack == before else {
            giveBack(text, files: files)
            return Task {}
        }
        sendError = nil
        stopTyping = false
        typedSome = false
        promptSeen = false
        let message = Message(text: text, files: files)
        outgoing = message
        return Task { await typeOut(message) }
    }

    /// How many messages being sent were given back, which one waiting behind goes by.
    @ObservationIgnored private var givenBack = 0

    /// Gives the message being sent back to the composer.
    private func giveBack(_ message: Message) {
        guard outgoing?.id == message.id else { return }
        givenBack &+= 1
        giveBack(message.text, files: message.files)
        outgoing = nil
    }

    /// After one the page has yet to take, both, in the order they were written.
    private func giveBack(_ text: String, files: [ChatAttachment]) {
        returnedFiles += files
        let files = files.map { TerminalComposerState.Returned.File(id: $0.id.uuidString, name: $0.name, path: ChatAttachmentReader.unescape($0.path)) }
        returned = .init(id: UUID().uuidString, text: [returned?.text ?? "", text].filter { !$0.isEmpty }.joined(separator: "\n"),
                         files: (returned?.files ?? []) + files)
    }

    /// Whether a message sent here was never given to the agent. One still being written is the
    /// page's, kept under the session's thread whichever agent it is in; with no page only its text is.
    var hasUnsent: Bool { sending || returned != nil || native?.composer.hasFiles == true }

    /// Takes over the message `other` never sent, into the composer, to be read again before it is sent.
    func takeUnsent(from other: TranscriptChatModel) {
        guard !retired, other.hasUnsent else { return }
        other.stopTyping = true
        if let message = other.outgoing { other.giveBack(message) }
        if let box = other.native?.composer, box.hasFiles {
            let left = box.take()
            other.giveBack(left.text, files: left.files)
        }
        returned = other.returned
        returnedFiles = other.returnedFiles
    }

    private struct TypingStopped: Error {}
    /// The terminal shows a question, which the message's Enter would answer.
    private struct Asked: Error {}

    @ObservationIgnored private var sharedSend: String?

    /// The paired device keeps the draft until acknowledgement. Use the same delivery and
    /// pending-message handling as a local send, without returning another copy on failure.
    static func sendShared(_ draft: String, in chat: TranscriptChatModel?, deliver: Deliver,
                           check: @escaping @MainActor (String?) async throws -> Void) async throws {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = Message(text: text, files: [])
        if let chat {
            guard !chat.retired, !chat.sending, chat.permission == nil, chat.returned == nil else { throw PtyError.inputBusy }
            chat.sharedSend = text
            chat.stopTyping = false
            chat.sendError = nil
            chat.outgoing = message
        }
        defer {
            chat?.sharedSend = nil
            if chat?.outgoing?.id == message.id { chat?.outgoing = nil }
        }
        var pasted: String?
        try await deliver(text, [], "\r") {
            try await check(pasted)
            if let chat, chat.retired || chat.stopTyping || chat.permission != nil { throw PtyError.inputBusy }
            pasted = text
        }
        if let chat, !chat.retired { chat.sent(message) }
    }

    private func sent(_ message: Message) {
        var sent = message
        sent.sentAt = Date()
        if sent.text.hasPrefix("/") { commandAt = sent.sentAt }
        menus?.leftPrompt()
        busySince = sent.sentAt
        pending.append(sent)
        outgoing = nil
        ready = true
    }

    private func typeOut(_ message: Message) async {
        do {
            try await reachPrompt(message)
            // Mid-turn a CLI may refuse a command it would run at its prompt, so it goes to its queue.
            let submit = !atPrompt && busy && message.text.hasPrefix("/") ? profile?.queueKey ?? "\r" : "\r"
            // The agent can put up a prompt between one key and the next, so each looks for one.
            try await deliver(message.text, message.files, submit) { [weak self] in
                guard let self else { return }
                let asked = try await asksNow(message)
                guard !retired, !stopTyping else { throw TypingStopped() }
                if asked { throw Asked() }
                typedSome = true
            }
            guard !retired, outgoing?.id == message.id else { return }
            sent(message)
            await refresh()
        } catch {
            guard !retired else { return }
            giveBack(message)
            sendError = switch error {
            case is Asked: typedSome
                ? String(localized: "\(agentName) asked something in the terminal as this message was typed. It was not sent: what was typed is in \(agentName)'s prompt there.")
                : String(localized: "\(agentName) is asking something in the terminal. Answer that first, then send this again.")
            case is TypingStopped: typedSome
                ? String(localized: "Stopped before this message was sent. What was typed of it is in \(agentName)'s prompt in the terminal.") : nil
            default: error.localizedDescription
            }
        }
    }

    /// Something of the message being sent is in the terminal.
    @ObservationIgnored private var typedSome = false
    /// The CLI's own prompt was on the screen for this message, whatever else was still said to be asked.
    @ObservationIgnored private var promptSeen = false
    /// How long after a hook tells of a question its CLI may take to draw it.
    @ObservationIgnored var drawsWithin: TimeInterval = 2
    /// Since when the agent is said to ask something.
    @ObservationIgnored private var askedAt: Date?
    private func askingChanged() { askedAt = asking || transcriptAsking ? askedAt ?? Date() : nil }

    /// Waits for an agent that is only starting, which would lose what is typed; any other is typed at.
    private func reachPrompt(_ message: Message) async throws {
        let until = Date().addingTimeInterval(Self.startsWithin)
        while true {
            guard !retired, !stopTyping else { throw TypingStopped() }
            if try await asksNow(message) { throw Asked() }
            updateReady()
            guard !ready, Date() < until else { return }
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// Whether the terminal shows a question or a list now: by its own screen, and by what the hooks and the
    /// transcript tell of. Neither hears of an answer given in the terminal, so the CLI's own prompt on the
    /// screen outweighs them, once a question just asked has had its time to be drawn.
    private func asksNow(_ message: Message) async throws -> Bool {
        if permission != nil { return true }
        let rows = await screen()
        if let remoteDriver {
            guard let rows, rows.contains(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
                throw BackendError.operation(String(localized: "Can’t check the remote terminal. Reconnect before sending."))
            }
            if !typedSome && remoteDriver.hasPromptDraft(rows) {
                throw BackendError.operation(String(localized: "There’s a draft in the remote terminal. Check it before sending."))
            }
        }
        if let rows, promptLine(rows) != nil {
            ready = true
            if let askedAt, Date().timeIntervalSince(askedAt) < drawsWithin { return !atPrompt }
            promptSeen = true
            return false
        }
        if askedAt != nil, !atPrompt, !promptSeen { return true }
        guard let rows else { return false }
        if !typedSome, menus?.read(rows) != nil { return true }
        return TerminalText.hasMenu(in: rows, excludingPaste: typedSome ? message.text : nil)
    }

    // MARK: The page's composer

    /// Told once whatever is changing has changed, however many pieces of it.
    private func composerChanged() {
        guard !retired, page != nil || native != nil, !composerPushScheduled else { return }
        composerPushScheduled = true
        Task { [weak self] in
            guard let self else { return }
            composerPushScheduled = false
            guard !retired else { return }
            tellNative()
            if let page, let state = try? JSONValue.from(composerState) { page.setTerminalState(state) }
        }
    }

    var composerState: TerminalComposerState {
        TerminalComposerState(pending: pendingPrompts + (outgoing.map { [Self.shown($0.text, with: $0.files)] } ?? []),
                              error: error, returned: returned)
    }

    /// What the page's composer asks: a message to send, Stop, its lists, and that it has a message
    /// given back.
    func composerRequest(_ method: String, _ params: JSONValue) async throws -> JSONValue {
        guard !retired else { throw TranscriptPageBackend.unavailable }
        switch method {
        case "thread.turn.start":
            let message = params["message"]
            let files = try (message?["attachments"]?.array ?? []).compactMap { $0["id"]?.string }.map { id in
                guard let file = saved[id] else { throw ChatRPCError(message: String(localized: "The answer was not understood."), code: "invalid") }
                return file
            }
            try await accept(message?["text"]?.string ?? "", files: files)
            for file in files { saved[file.id.uuidString] = nil }
            return ["sequence": .number(max(shownSequence, 0))]
        case "thread.turn.interrupt":
            try await interrupt()
            return ["sequence": .number(max(shownSequence, 0))]
        case "attachments.save": return try await save(params)
        case "provider.getComposerCapabilities":
            return ["provider": params["provider"] ?? .null, "supportsSkillMentions": false, "supportsSkillDiscovery": false,
                    "supportsNativeSlashCommandDiscovery": .bool(commands != nil), "supportsPluginMentions": false,
                    "supportsPluginDiscovery": false, "supportsRuntimeModelList": false]
        case "provider.listCommands":
            let listed = await commands?() ?? []
            return ["commands": .array(listed.map { command in
                guard let detail = Self.detail(of: command) else { return ["name": .string(command.name)] }
                return ["name": .string(command.name), "description": .string(detail)]
            })]
        case "terminal.returnedTaken": if returned?.id == params["id"]?.string { returned = nil; returnedFiles = [] }
        case "terminal.dismissError": dismissError()
        default: throw TranscriptPageBackend.unavailable
        }
        return .null
    }

    /// Escape into the terminal while the agent works. It declines whatever the agent is asking
    /// there, which only the person may do.
    private func interrupt() async throws {
        if asking || transcriptAsking || permission != nil { try VoiceGuard.check("terminal.answer", [:]) }
        // A message half typed stops first, and comes back to the composer.
        if sending {
            stopTyping = true
            while sending, !retired { try await Task.sleep(for: .milliseconds(50)) }
        }
        guard !retired else { return }
        guard !atPrompt else { return }
        try await interruptAgent()
    }

    /// An image of the page's, staged as a file the terminal can be given, as a paste there is.
    private func save(_ params: JSONValue) async throws -> JSONValue {
        guard takesFiles, let mime = params["mimeType"]?.string, let type = UTType(mimeType: mime), type.conforms(to: .image),
              let data = params["dataBase64"]?.string.flatMap({ Data(base64Encoded: $0) }), data.count <= ChatPagePick.maxImageBytes
        else { throw TranscriptPageBackend.unavailable }
        guard let file = await stageImage(data, type, name: params["name"]?.string) else {
            throw ChatRPCError(message: String(localized: "The image could not be saved."))
        }
        guard !retired else { throw TranscriptPageBackend.unavailable }
        saved[file.id.uuidString] = file
        return ["type": "image", "id": .string(file.id.uuidString), "name": .string(file.name), "mimeType": .string(mime),
                "sizeBytes": .number(Double(data.count))]
    }

    private func stageImage(_ data: Data, _ type: UTType, name: String?) async -> ChatAttachment? {
        guard let path = await stage(TerminalPastePayload.stageable(data: data, type: type)) else { return nil }
        return ChatAttachment(path: path, name: name ?? (ChatAttachmentReader.unescape(path) as NSString).lastPathComponent)
    }

    /// A sent message as its bubble shows it until the transcript has it: the files by name.
    static func shown(_ text: String, with files: [ChatAttachment]) -> String {
        let names = files.map(\.name).joined(separator: ", ")
        return [names, text].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    func retire() {
        retired = true
        disappear()
        menus?.retire()
        saved = [:]
        page?.retire()
        page = nil
        native?.close()
        native = nil
    }
}

extension TranscriptChatModel {
    /// Escape, which both CLIs stop their turn on.
    static func interrupting(_ terminal: @escaping @MainActor () -> TerminalSession?) -> () async throws -> Void {
        {
            guard let terminal = terminal() else { throw BackendError.operation(String(localized: "The terminal is not open.")) }
            try await terminal.writeAgentInput("\u{1b}")
        }
    }

    /// Types a message into the agent's terminal, the one `terminal` answers at the time: its files
    /// first, pasted as a drop onto the terminal pastes them, then the text, then the key that sends it.
    static func typing(into terminal: @escaping @MainActor () -> TerminalSession?, agentPgid: Int32? = nil) -> Deliver {
        { text, files, submit, clear in
            guard let terminal = terminal() else { throw BackendError.operation(String(localized: "The terminal is not open.")) }
            // A message ending in an @ mention gets a space, which closes the file list the
            // CLI opened for it: Enter on that list picks a file instead of sending.
            let text = ChatCompletion.endsInMention(text) ? text + " " : text
            // With the agent gone, or never come, its shell would run the message as a command.
            let ready = { @MainActor in
                try await clear()
                // The daemon checks the reserved agent group atomically with each paired write.
                if agentPgid != nil { return }
                guard try await !terminal.atShell() else { throw PtyError.connection(String(localized: "No agent is running in this terminal.")) }
            }
            // A command must open the line, so its files follow it, as its arguments. Any
            // other message has them go first, pasted as a drop onto the terminal pastes
            // them, so the agent attaches them before the message is typed after them.
            let command = text.hasPrefix("/")
            let joined = files.map(\.path).joined(separator: " ")
            // Everything is checked before anything is typed, so a message the terminal
            // refuses leaves nothing half-written in the agent's prompt.
            let paths = try files.isEmpty ? nil : TerminalSession.paste(command ? " " + joined : joined + " ")
            let pasted = try text.isEmpty ? nil : TerminalSession.paste(text)
            let multiline = text.contains("\n")
            if let paths, !command {
                try await ready()
                try await terminal.writeAgentInput(paths)
                try await Task.sleep(for: .milliseconds(600))
            }
            // Pasted, one line too: typed at this speed, Codex takes the Enter as a line break
            // (`TerminalSession.paste`). Claude Code takes an Enter that follows a paste of
            // several lines closely as part of it, so that Enter waits longer.
            var reservedRun: String?
            do {
                if let pasted {
                    try await ready()
                    let run = terminal.termID
                    try await terminal.writeAgentInput(pasted, agentPgid: agentPgid)
                    if agentPgid != nil { reservedRun = run }
                    try await Task.sleep(for: multiline ? .milliseconds(600) : TerminalSession.linePasteSettles)
                }
                if let paths, command {
                    try await ready()
                    try await terminal.writeAgentInput(paths)
                    try await Task.sleep(for: .milliseconds(600))
                }
                try await ready()
                try await terminal.writeAgentInput(submit, agentPgid: agentPgid)
            } catch {
                if let reservedRun { await terminal.releaseAgentReservation(run: reservedRun) }
                throw error
            }
        }
    }
}
