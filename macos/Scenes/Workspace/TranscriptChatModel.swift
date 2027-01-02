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
    /// CLI's own tool name, so the view never reads one.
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

/// A file a message carries: placed in a composer's message as a chip, or attached, and pasted into the terminal ahead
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
/// The conversation is drawn by the shared chat view and its message box is the app's (`TerminalChat`); a message sent from it
/// comes here. Each poll reads the thread, which tells of the agent too (`Thread.next`), and hands it on only when its `snapshotSequence`
/// moved on. An older Mac's agent is told by its transcript's turns, read beside it (`load`).
///
/// The chat has no queue: a message is typed as it is sent, mid-turn too, and the CLI queues it its own way.
/// What becomes of it is read back from the transcript and the terminal. One thing stops it: a question up
/// in the terminal the chat covers, which its Enter would answer. The message then goes back into the box.
@MainActor @Observable final class TranscriptChatModel: ChatAgent {
    /// The conversation as it is read.
    struct Thread {
        /// The thread id, project and folder it is shown under.
        var context: ChatPageContext
        /// `{revision, snapshot}` from the transcript endpoint with `format=thread`. Given the last
        /// revision, a backend that can tell may leave `snapshot` out when nothing changed.
        var read: (_ since: String?, _ part: ChatPart) async throws -> JSONValue
        /// `read` for the poll, given what is shown: it may take its time to answer, until there is something newer. Its answer tells of the
        /// agent too, so nothing else is read, but from an older Mac. None: `load` tells when there is something to read.
        var next: ((_ since: String?, _ part: ChatPart) async throws -> JSONValue)? = nil
        /// The Mac it is on is not reached now, and is tried again by itself.
        var away: @MainActor () -> Bool = { false }
        /// What is in one of its steps, `{status, data}`, for which `read` gives a short row.
        var step: ((_ call: String) async throws -> JSONValue)? = nil
        /// The chat backend's RPC, for the worktree's files (`context.cwd`) in the box's `@` menu; none without it.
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
        var reply: (_ id: String, _ reply: AgentPromptReply) async throws -> Void = { _, _ in throw TranscriptChatModel.unavailable }
    }

    /// A message the terminal was not given, for the box to take back, with its files.
    struct Returned: Equatable {
        var text: String
        var files: [ChatAttachment]
    }

    let promptDraft = AgentPromptDraft()
    /// What the person said, and when, and the model that answered last: as the last read has them.
    @ObservationIgnored private var said: [(text: String, date: Date)] = []
    /// And further back than that, for Up in the message box: read once, as the chat is shown.
    @ObservationIgnored private var saidBefore: [(text: String, date: Date)]?
    private(set) var model: String?
    private(set) var loaded = false
    /// What went wrong: the last message's failure until the next is sent or it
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
    /// Those, the one on its way, and those behind it.
    var sendingPrompts: [String] { onTheirWay.map { Self.shown($0.text, with: $0.files) } }
    private var onTheirWay: [Message] { pending + (outgoing.map { [$0] } ?? []) + waiting }
    /// One that Stop or a question in the terminal stopped, until the box has it.
    private(set) var returned: Returned? { didSet { composerChanged() } }
    /// Writes an image to a file the terminal can be given, and answers its escaped path.
    @ObservationIgnored private let stage: (TerminalPastePayload.Stageable) async -> String?
    @ObservationIgnored private var composerPushScheduled = false
    /// A tool approval the agent is waiting on; it is answered here, not in the terminal.
    private(set) var permission: AgentPermissionPrompt? { didSet { composerChanged() } }
    /// What the CLI can do, as the last read reported it.
    @ObservationIgnored private var profile: AgentProfile?
    /// Bumped to hand the keyboard to the message field.
    private(set) var focusRequest = 0
    /// The last request the view acted on; not drawn.
    @ObservationIgnored private(set) var focusTaken = 0
    /// Chat was just turned on, and takes the keyboard from the terminal under it. A session gone back to with
    /// Chat already on does not, unless asked (`focusRequest`).
    @ObservationIgnored var appearing = true
    let agentName: String
    /// The list or prompt a command opened in the terminal, over the message box while it is up; none
    /// for a CLI whose lists the app does not read.
    let menus: AgentMenuModel?
    /// When a command was last typed: its list is looked for closely for a few seconds after.
    @ObservationIgnored private var commandAt: Date?
    @ObservationIgnored private var menuUp = false
    /// How long a message waits for an agent that is starting to be seen at its prompt.
    static let startsWithin: TimeInterval = 8
    /// The terminal's rows; nil when it has none to show.
    @ObservationIgnored private let screen: () async -> [String]?
    @ObservationIgnored private let remoteDriver: (any AgentDriver)?
    /// The CLI's own prompt, if those rows show it.
    @ObservationIgnored private let promptLine: ([String]) -> AgentPromptLine?
    @ObservationIgnored private var watchingMenus: Task<Void, Never>?

    @ObservationIgnored private var revision: String?
    @ObservationIgnored private let load: ((_ since: String?) async throws -> AgentTranscript)?
    /// `load` for the poll: it may take its time to answer, until there is something newer.
    @ObservationIgnored private let loadNext: ((_ since: String?) async throws -> AgentTranscript)?
    /// Types a message into the terminal, calling `clear` before each write it makes.
    @ObservationIgnored private let deliver: Deliver
    /// Gives a message to the Mac the terminal is on, which types it: it alone knows what is at the CLI's prompt. False where that Mac
    /// has an older Cascade: it is typed from here then. None for a terminal on this Mac.
    @ObservationIgnored private let hand: ((_ text: String) async throws -> Bool)?
    /// Stops the agent's turn, as Escape does in its terminal.
    @ObservationIgnored private let interruptAgent: () async throws -> Void
    /// Presses a key in the agent's terminal: Shift-Tab, which the CLI takes as its next mode. Nil where there is none to press.
    @ObservationIgnored private let pressKey: ((String) async throws -> Void)?
    /// The box has the session's model panel (`TranscriptChatOverlay`), which switches the CLI's model in its terminal.
    @ObservationIgnored var hasModelPanel = false

    /// The CLI's commands in this worktree, for the composer's `/`; nil offers none.
    @ObservationIgnored private let commands: (() async -> [AgentCommand])?
    @ObservationIgnored private let permissions: Permissions
    @ObservationIgnored private let showTerminal: () -> Void
    /// Opens a link from the conversation beside it; false when it cannot, and the system browser does.
    @ObservationIgnored private let openLink: (URL) -> Bool
    /// Opens a file the conversation names, at a line when it gives one.
    @ObservationIgnored private let openFile: (_ path: String, _ line: Int?) -> Void
    /// Files on this Mac can go with a message: not to another Mac's agent, which cannot read them.
    let takesFiles: Bool
    @ObservationIgnored private let thread: Thread
    @ObservationIgnored private let placeholder: String?
    /// The draft shared with a paired Mac's own box, for its session, and what keeps the two the same while the chat is shown.
    @ObservationIgnored let shared: SessionInput?
    @ObservationIgnored private let share: ((_ page: @escaping @MainActor @Sendable () -> String) async -> Void)?
    @ObservationIgnored private var sharing: Task<Void, Never>?
    /// The thread's revision as last read, which the next read passes as `since`.
    @ObservationIgnored private var threadRevision: String?
    /// The newest `snapshotSequence` shown.
    @ObservationIgnored private var shownSequence: Double = -1
    /// The transcript or the approvals changed since the thread was last read.
    @ObservationIgnored private var threadStale = true
    /// Only the conversation's end is shown, which a long one opens with; the rest is read next.
    @ObservationIgnored private var threadPartial = false
    /// The message the part read starts at, whether there is more before it, and whether the reader wants that.
    @ObservationIgnored private var threadFrom: String?
    @ObservationIgnored private var threadEarlier = false
    @ObservationIgnored private var wantsOlder = false
    @ObservationIgnored private var readingThread = false
    @ObservationIgnored private var readAgain = false
    /// The thread's owner tells how the agent is with it.
    @ObservationIgnored private var tellsAgent = false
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
    private(set) var native: TerminalChat?

    /// `submit` is the key that sends what was typed.
    typealias Deliver = (_ text: String, _ attachments: [ChatAttachment], _ submit: String,
                         _ clear: @escaping @MainActor () async throws -> Void) async throws -> Void

    init(agentName: String,
         load: ((_ since: String?) async throws -> AgentTranscript)? = nil,
         loadNext: ((_ since: String?) async throws -> AgentTranscript)? = nil,
         deliver: @escaping Deliver,
         hand: ((_ text: String) async throws -> Bool)? = nil,
         interrupt: @escaping () async throws -> Void = {},
         key: ((String) async throws -> Void)? = nil,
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
         takesFiles: Bool = true,
         placeholder: String? = nil,
         shared: SessionInput? = nil,
         share: ((_ page: @escaping @MainActor @Sendable () -> String) async -> Void)? = nil,
         stage: @escaping (TerminalPastePayload.Stageable) async -> String? = { await TerminalPastePayload.stage($0) },
         interval: Duration = .seconds(1)) {
        self.agentName = agentName
        self.load = load
        self.loadNext = loadNext ?? load
        self.deliver = deliver
        self.hand = hand
        interruptAgent = interrupt
        pressKey = key
        self.commands = commands
        self.menus = menus
        self.screen = screen
        self.remoteDriver = remoteDriver
        self.promptLine = promptLine
        self.permissions = permissions
        self.thread = thread
        self.placeholder = placeholder
        self.shared = shared
        self.share = share
        self.showTerminal = showTerminal
        self.openLink = openLink
        self.openFile = openFile
        self.takesFiles = takesFiles
        self.stage = stage
        self.interval = interval
        menus?.onChange = { [weak self] in self?.menuChanged() }
    }

    func requestFocus() { if !retired { focusRequest &+= 1 } }
    func focusWasTaken() { focusTaken = focusRequest }
    func zoom(_ delta: Double?) {
        if !retired { ChatPageZoom.step(delta) }
    }

    /// Polls only while shown. An unchanged transcript answers with its revision alone.
    func appear() {
        guard !retired, polling == nil else { return }
        drawn.forget(self)
        if native == nil {
            native = makeNative()
            composerChanged()
        }
        // Holds the model only while it polls, so a model nobody keeps ends its loop.
        polling = Task { [weak self] in
            while !Task.isCancelled, await self?.poll() == true {
                try? await Task.sleep(for: self?.pollDelay ?? .seconds(1))
            }
        }
        if let share, sharing == nil { sharing = Task { [weak native] in await share { native?.composer.box.text ?? "" } } }
        guard menus != nil, watchingMenus == nil else { return }
        watchingMenus = Task { [weak self] in
            while !Task.isCancelled, let delay = await self?.lookForMenu() { try? await Task.sleep(for: delay) }
        }
    }

    // MARK: What is on screen

    private func makeNative() -> TerminalChat {
        let context = thread.context, files = thread.files, draft = "workspace.chatDraft.\(context.threadId)"
        let composer = TerminalComposer(
            box: ChatPageComposer(), place: .init(agent: nil, folder: files == nil ? "" : context.cwd),
            source: .init(commands: { [weak self] _, _ in
                              guard let self else { return [] }
                              return await ChatCommands.menu(for: self)
                          },
                          files: { folder, query in ComposerCompletion.Source.files(try? await files?("projects.searchEntries", ComposerCompletion.Source.search(query, in: folder))) }),
            placeholder: placeholder ?? String(localized: "Ask \(agentName) anything, / for commands, @ for files"), takesFiles: takesFiles,
            session: .init(
                send: { [weak self] text, files in
                    guard let self else { throw Self.unavailable }
                    // The chat's own, where it can do them here (a bare `/model` opens the box's panel, which picks in the terminal);
                    // the rest is typed into the CLI, which runs its own.
                    if files.isEmpty, try await ChatCommands.run(text, on: self, in: native) { return }
                    try await accept(text, files: files)
                },
                stop: { [weak self] in try await self?.interrupt() },
                save: { [weak self] image in
                    guard let type = UTType(mimeType: image.mimeType) else { return nil }
                    return await self?.stageImage(image.data, type, name: image.name)
                },
                history: { [weak self] in
                    guard let self else { return [] }
                    return saidSoFar.filter { !$0.isEmpty } + pending.map(\.text)
                },
                failed: { [weak self] message in self?.sendError = message },
                // A draft stays the session's, in whichever agent it is and across relaunches.
                draft: UserDefaults.standard.string(forKey: draft) ?? "",
                keep: { text in text.isEmpty ? UserDefaults.standard.removeObject(forKey: draft) : UserDefaults.standard.set(text, forKey: draft) },
                nextMode: pressKey == nil ? nil : { [weak self] in
                    guard let self else { throw Self.unavailable }
                    try await nextMode()
                }))
        let chat = TerminalChat(transcript: ChatTranscript(), composer: composer, context: context,
                                openLink: { [weak self] url in self?.open(url) },
                                openFile: { [weak self] path, line in self?.openFile(path, line) })
        chat.onNearTop = { [weak self] in
            guard let self, threadEarlier, !wantsOlder else { return }
            wantsOlder = true; threadStale = true
            native?.askedOlder()
            Task { await self.refreshThread() }
        }
        chat.steps = thread.step.map { step in ChatSteps { try await step($0).jsonText } }
        chat.onFail = { [weak self] in self?.sendError = String(localized: "The conversation could not be read.") }
        return chat
    }

    // MARK: As a `ChatAgent`: the terminal bridge

    /// The CLI picks its own model, plan mode and the rest in its terminal; of the chat's own, only the box's model panel, which
    /// switches it there.
    var abilities: ChatAbilities { hasModelPanel ? .modelPanel : [] }

    /// The CLI's commands in this worktree, which its terminal runs.
    func availableCommands() async -> [ChatCommand] {
        (await commands?() ?? []).map { ChatCommand(name: $0.name, description: $0.description, hint: $0.hint, personal: $0.source != "builtin") }
    }

    func prompt(_ text: String, files: [ChatAttachment]) async throws { try await accept(text, files: files) }

    /// The person's answer to the approval on screen: `accept`, `acceptForSession` or `decline`.
    func decide(_ prompt: AgentPermissionPrompt, _ decision: String) async throws {
        try VoiceGuard.check("terminal.answer", [:])
        do { try await respond(to: prompt.id, decision: decision) } catch { answerFailed(error, to: prompt) }
    }
    /// And to its questions; none declines them.
    func reply(to prompt: AgentPermissionPrompt, answers: [String: [String]]) async throws {
        try VoiceGuard.check("terminal.answer", [:])
        do { try await answer(prompt.id, answers: answers) } catch { answerFailed(error, to: prompt) }
    }
    /// It still waits, and is asked again; but one that is gone was answered in the terminal, or given up.
    private func answerFailed(_ error: Error, to prompt: AgentPermissionPrompt) {
        guard !retired else { return }
        if case BackendError.http(410) = error { return }
        sendError = error.localizedDescription
        if permission == nil, watchedRun != nil { permission = prompt }
    }

    func dismissError() { sendError = nil; readError = nil }
    var hasTerminal: Bool { true }

    /// Tells the chat of the messages sent, and whether the agent works.
    private func tellNative() {
        guard let native else { return }
        native.setSending(onTheirWay.map { SentMessage(id: $0.id, text: Self.shown($0.text, with: $0.files), had: nil) })
        // Stop also takes back a message that waits for the agent to start.
        native.composer.setRunning(!atPrompt && (busy || sending || native.threadRuns))
        guard let back = returned else { return }
        returned = nil
        native.composer.give(back: back.text, files: back.files)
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
        await refresh(next: true)
        return true
    }

    private func open(_ url: URL) {
        if !retired, !openLink(url) { NSWorkspace.shared.open(url) }
    }

    // MARK: The thread

    /// Reads the thread again when the transcript or its approvals changed, and shows it only when it moved on.
    func refreshThread() async {
        guard !retired, native != nil, threadStale else { return }
        // It changed while it is being read: read once more after, as the next poll may be held for a while.
        guard !readingThread else { readAgain = true; return }
        threadStale = false
        readAgain = false
        readingThread = true
        let older = wantsOlder
        // Read again on the next poll.
        if await readThread(older: older, using: { try await self.thread.read($0, $1) }) != nil { threadStale = true }
        readingThread = false
        // Wanted while this was read.
        if wantsOlder && !older || readAgain { threadStale = true; Task { await self.refreshThread() } }
    }

    /// Reads it once, and answers what went wrong. The poll's read may be held, and one for what is wanted now goes beside it.
    private func readThread(older: Bool = false, using read: (_ since: String?, _ part: ChatPart) async throws -> JSONValue) async -> Error? {
        guard let native else { return nil }
        do {
            // For more of it than there is here, that nothing changed is no answer.
            let reply = try await read(older ? nil : threadRevision, .next(from: threadFrom, older: older))
            guard !retired else { return nil }
            // Older messages were asked for beside this: their answer has what this one has.
            if !older, wantsOlder, threadRevision != nil { return nil }
            if older { wantsOlder = false }
            let revision = reply["revision"]?.string
            let snapshot = reply["snapshot"], sequence = snapshot?["snapshotSequence"]?.number
            // Asked before the one shown.
            if let sequence, sequence < shownSequence { return nil }
            if let agent = reply["agent"], !agent.isNull { take(agent, thread: snapshot?["thread"]) }
            // Left out: the backend says nothing changed since `threadRevision`.
            guard let snapshot, let sequence, snapshot["thread"].map({ !$0.isNull }) == true else {
                if older { native.failedOlder() } else if let revision { (threadRevision, threadPartial) = (revision, false) }
                return nil
            }
            let earlier = reply["earlier"]?.bool ?? false
            if sequence > shownSequence || older { native.receive(snapshot, earlier: earlier, older: older) }
            shownSequence = sequence
            if let revision { threadRevision = revision }
            threadFrom = reply["from"]?.string
            threadEarlier = earlier
            threadPartial = reply["partial"] == .bool(true)
            // Only the end, or what was saved of it: read on.
            if threadPartial { threadStale = true }
            return nil
        } catch {
            // Not asked for again by itself: the reader is told, and may. A chat left meanwhile reads them when it is gone back to.
            if older, !retired, !Task.isCancelled { wantsOlder = false; native.failedOlder() }
            return error
        }
    }

    /// How the agent is, as the thread's owner tells it with the thread.
    private func take(_ agent: JSONValue, thread: JSONValue?) {
        tellsAgent = true
        transcriptAtPrompt = TranscriptTurn.parse(agent["atPrompt"]?.string)
        transcriptAsking = agent["asking"]?.bool == true
        if let told = agent["profile"], !told.isNull { profile = try? told.decode(AgentProfile.self) }
        said = (thread?["messages"]?.array ?? []).compactMap { message in
            guard message["role"]?.string == "user", let text = message["text"]?.string else { return nil }
            return (text, TranscriptTurn.parse(message["createdAt"]?.string) ?? .distantPast)
        }
        // Empty before it answered.
        let named = thread?["modelSelection"]?["model"]?.string.flatMap { $0.isEmpty ? nil : $0 }
        if model != named { model = named; composerChanged() }
    }

    /// The answers to the agent's questions; none declines them, as Esc does in the terminal.
    private func answer(_ id: String, answers: [String: [String]]) async throws {
        guard !retired else { throw Self.unavailable }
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
        guard !retired else { throw Self.unavailable }
        threadStale = true
        await refreshThread()
    }

    /// The answer to an approval: allowed or denied, or sent to the terminal for one too long to have been shown whole.
    private func respond(to id: String, decision: String) async throws {
        guard !retired, var answer = Self.answer(for: decision) else { throw Self.unavailable }
        // Allowed only what was shown whole: a request cut short is approved in the terminal, which shows it all.
        if answer.hasPrefix("allow"), permission?.id == id, permission?.truncated == true {
            answer = "pass"
        }
        if permission?.id == id { permission = nil }
        try await permissions.answer(id, answer)
        guard !retired else { throw Self.unavailable }
        if answer == "pass" { showTerminal() }
        threadStale = true
        await refreshThread()
    }
    /// What `POST /api/agent/permission` takes for a decision; "Always allow" is the prompt's own lasting allow, which the backend knows.
    private static func answer(for decision: String) -> String? {
        switch decision {
        case "accept": "allow"
        case "acceptForSession": "allow-lasting"
        case "decline": "deny"
        default: nil
        }
    }
    nonisolated static var unavailable: ChatRPCError {
        ChatRPCError(message: String(localized: "This conversation is continued from its terminal."), code: "unavailable")
    }

    func take(_ now: TranscriptChatOverlay.State) { setAgentState(busy: now.busy, idle: now.idle, asking: now.asking, startedAt: now.startedAt) }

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

    /// Off the screen while its session goes on: another session shown, or another screen. It reads nothing until it is
    /// shown again, when it reads what changed meanwhile. What it does still goes on, a message being typed and an approval
    /// waiting on it included. Its conversation stays drawn, so coming back is at once, for the last `DrawnChats.most` only.
    func rest() {
        guard !retired, polling != nil else { return }
        polling?.cancel()
        polling = nil
        watchingMenus?.cancel()
        watchingMenus = nil
        threadStale = true
        for old in drawn.keep(self) { old.letGoOfDrawing() }
    }

    /// The chats resting with their conversation drawn, the app's one list unless a test gives one of its own.
    @ObservationIgnored var drawn = DrawnChats.shared

    /// Lets go of the drawn conversation of a chat resting long, unless something of it is not in its thread yet: a message
    /// on its way, a file in the box, an approval up. Shown again, it is drawn again from the thread, at its end.
    fileprivate func letGoOfDrawing() {
        guard !retired, polling == nil, native != nil, !hasUnsent, permission == nil, pending.isEmpty else { return }
        native?.close()
        native = nil
        (threadRevision, threadFrom, threadEarlier, threadPartial, wantsOlder) = (nil, nil, false, false, false)
        shownSequence = -1
        threadStale = true
        appearing = true
    }

    func disappear() {
        drawn.forget(self)
        // Never finished into a terminal the person may be typing in now.
        if sending { stopTyping = true }
        appearing = true
        polling?.cancel()
        polling = nil
        sharing?.cancel()
        sharing = nil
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

    func refresh() async { await refresh(next: false) }

    /// `next`: for the poll, whose read may be held until there is something newer.
    private func refresh(next: Bool) async {
        guard !retired else { return }
        var failure: Error?
        if let follow = thread.next {
            let read = next ? follow : thread.read
            failure = await readThread(using: read)
            // What was saved is on screen: how it is now is had at once.
            if failure == nil, threadPartial, !tellsAgent { failure = await readThread(using: read) }
        }
        if failure == nil, !tellsAgent, let load = next ? loadNext : load {
            do {
                let transcript = try await load(revision)
                guard !retired else { return }
                if let fresh = transcript.turns {
                    said = Self.said(in: fresh)
                    model = fresh.last { $0.model != nil }?.model
                    composerChanged()
                    threadStale = true
                    // Read with the turns; an unchanged transcript leaves the last word standing.
                    transcriptAtPrompt = TranscriptTurn.parse(transcript.atPrompt)
                    transcriptAsking = transcript.asking == true
                }
                revision = transcript.revision
                profile = transcript.agent
            } catch { failure = error }
        }
        guard !retired else { return }
        if let failure {
            guard !Task.isCancelled else { return }
            failedReads += 1
            // What was read of it stays on screen meanwhile.
            readError = thread.away() && shownSequence > 0 ? String(localized: "Reconnecting") + "…" : failure.localizedDescription
        } else {
            failedReads = 0
            readError = nil
        }
        loaded = true
        updateReady()
        if !tellsAgent { await refreshThread() }
        // After the thread is shown, so the message does not go from it for the moment between.
        settlePending()
        tellNative()
        if tellsAgent, saidBefore == nil, let load {
            saidBefore = []
            Task { [weak self] in
                let turns = try? await load(nil).turns
                self?.saidBefore = turns.map(Self.said)
            }
        }
    }

    private static func said(in turns: [TranscriptTurn]) -> [(text: String, date: Date)] {
        turns.filter { $0.role == .user }.map { ($0.text, $0.date ?? .distantPast) }
    }

    /// All the person said, oldest first, that was read.
    private var saidSoFar: [String] {
        guard let before = saidBefore, let last = before.last else { return said.map(\.text) }
        // The same words may have been said again since.
        let since = said.lastIndex { $0.text == last.text && abs($0.date.timeIntervalSince(last.date)) < 1 }.map { said[($0 + 1)...] } ?? said.filter { $0.date > last.date }[...]
        return before.map(\.text) + since.map(\.text)
    }

    /// Lets go of the messages the CLI has taken: one its transcript has, in words of its own for a command
    /// or a picture, or any once it is back at its prompt: a command it answered itself, or one Stop put back there.
    private func settlePending() {
        guard !pending.isEmpty else { return }
        func words(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let left = pending.filter { message in
            // Only a prompt written after the send can be it; the window drops older ones as it moves.
            let since = said.filter { $0.date >= message.sentAt.addingTimeInterval(-2) }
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
        let message = Message(text: text, files: files)
        waiting.append(message)
        do {
            while sending || waiting.first?.id != message.id, waiting.contains(where: { $0.id == message.id }), !retired { try await Task.sleep(for: .milliseconds(50)) }
        } catch {
            waiting.removeAll { $0.id == message.id }
            throw error
        }
        guard !retired else { throw Self.unavailable }
        // What stopped the one before stopped this too, as some of that one may be in the prompt still: it is back with it.
        guard waiting.contains(where: { $0.id == message.id }) else { return Task {} }
        waiting.removeFirst()
        sendError = nil
        stopTyping = false
        typedSome = false
        promptSeen = false
        outgoing = message
        return Task { await typeOut(message) }
    }

    /// Those sent while one before was still being typed, in their order.
    private var waiting: [Message] = [] { didSet { composerChanged() } }

    /// Gives the message being sent back to the composer, and those waiting behind it.
    private func giveBack(_ message: Message) {
        guard outgoing?.id == message.id else { return }
        for message in [message] + waiting { giveBack(message.text, files: message.files) }
        waiting = []
        outgoing = nil
    }

    /// After one the box has yet to take, both, in the order they were written.
    private func giveBack(_ text: String, files: [ChatAttachment]) {
        returned = .init(text: [returned?.text ?? "", text].filter { !$0.isEmpty }.joined(separator: "\n"), files: (returned?.files ?? []) + files)
    }

    /// Whether a message sent here was never given to the agent. Of one still being
    /// written the text is kept under the session's thread, whichever agent it is in; its files are not.
    var hasUnsent: Bool { sending || !waiting.isEmpty || returned != nil || native?.composer.hasFiles == true }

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
    }

    private struct TypingStopped: Error {}
    /// The terminal shows a question, which the message's Enter would answer.
    private struct Asked: Error {}

    @ObservationIgnored private var sharedSend: String?

    /// The paired device keeps the draft until acknowledgement. Use the same delivery and
    /// pending-message handling as a local send, without returning another copy on failure.
    /// `check` looks at the terminal before each key, told whether any of the message is typed yet.
    static func sendShared(_ draft: String, files: [ChatAttachment] = [], in chat: TranscriptChatModel?, submit: String = "\r",
                           deliver: Deliver, check: @escaping @MainActor (_ typed: Bool) async throws -> Void) async throws {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = Message(text: text, files: files)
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
        var typed = false
        try await deliver(text, files, submit) {
            try await check(typed)
            if let chat, chat.retired || chat.stopTyping || chat.permission != nil { throw PtyError.inputBusy }
            typed = true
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
            if let hand {
                if permission != nil { throw Asked() }
                if try await hand(message.text) {
                    guard !retired, outgoing?.id == message.id else { return }
                    sent(message)
                    return await refresh()
                }
            }
            try await reachPrompt(message)
            // Mid-turn a message goes into the turn at work with Return (Codex takes it at once, Claude at its next step). A
            // command goes to the CLI's queue (Codex's Tab), since a CLI may refuse mid-turn what it would run at its prompt.
            let queued = ChatCommand.parse(message.text) != nil
            let submit = !atPrompt && busy && queued ? profile?.queueKey ?? "\r" : "\r"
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
        var rows = await screen()
        if let remoteDriver, !typedSome {
            // What was in this box is in the prompt there too, and goes from it as the box is emptied.
            for _ in 0..<30 {
                guard let now = rows, remoteDriver.hasPromptDraft(now), !stopTyping, !retired else { break }
                try await Task.sleep(for: .milliseconds(100))
                rows = await screen()
            }
        }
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

    // MARK: The message box

    /// Told once whatever is changing has changed, however many pieces of it.
    private func composerChanged() {
        guard !retired, native != nil, !composerPushScheduled else { return }
        composerPushScheduled = true
        Task { [weak self] in
            guard let self else { return }
            composerPushScheduled = false
            if !retired { tellNative() }
        }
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

    /// Shift-Tab into the terminal, where the CLI takes it as its next mode (Claude: asking, accepting edits, planning). Never
    /// into a question, a list or a message being typed, where it would move a choice or the text.
    private func nextMode() async throws {
        guard let pressKey, !retired else { return }
        if asking || transcriptAsking || permission != nil || menus?.menu != nil {
            throw BackendError.operation(String(localized: "\(agentName) is asking something in the terminal. Answer that first."))
        }
        guard !sending else { return }
        // Only with the CLI's own prompt on its screen: a prompt no hook told of takes Shift-Tab as a choice (Claude's
        // "allow all edits during this session").
        guard let rows = await screen(), promptLine(rows) != nil else {
            throw BackendError.operation(String(localized: "\(agentName) is asking something in the terminal. Answer that first."))
        }
        try await pressKey("\u{1b}[Z")
    }

    /// An image as a file the terminal can be given, as a paste there is.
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
        native?.close()
        native = nil
    }
}

/// The session chats resting with their conversation drawn, the last left first: past `most`, the oldest let theirs go.
@MainActor final class DrawnChats {
    static let shared = DrawnChats()
    static let most = 12
    private struct Kept { weak var chat: TranscriptChatModel? }
    private var kept: [Kept] = []

    func forget(_ chat: TranscriptChatModel) { kept.removeAll { $0.chat == nil || $0.chat === chat } }

    /// Puts `chat` first, and answers those now past the limit.
    func keep(_ chat: TranscriptChatModel) -> [TranscriptChatModel] {
        forget(chat)
        kept.insert(Kept(chat: chat), at: 0)
        let over = kept.dropFirst(Self.most).compactMap(\.chat)
        kept = Array(kept.prefix(Self.most))
        return over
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

    /// A key pressed in the agent's terminal, as typed there.
    static func keying(_ terminal: @escaping @MainActor () -> TerminalSession?) -> (String) async throws -> Void {
        { key in
            guard let terminal = terminal() else { throw BackendError.operation(String(localized: "The terminal is not open.")) }
            try await terminal.writeAgentInput(key)
        }
    }

    /// Types a message into the agent's terminal, the one `terminal` answers at the time: its files
    /// first, pasted as a drop onto the terminal pastes them, then the text, then the key that sends it.
    static func typing(into terminal: @escaping @MainActor () -> TerminalSession?, agentPgid: Int32? = nil) -> Deliver {
        { text, files, submit, clear in
            guard let terminal = terminal(), let run = terminal.termID else { throw BackendError.operation(String(localized: "The terminal is not open.")) }
            // The draft may be in the prompt already, as it was written: the message is typed into an empty one.
            await terminal.promptMirror.hold(for: text)
            defer { terminal.promptMirror.release() }
            // Pin the destination for the entire message, including every file.
            // A reattached terminal may have no recorded launch on this Mac.
            let surface = terminal.surfaceGeneration
            let expected = agentPgid ?? terminal.launchedAgentForeground?.pgid
            let foreground = try await terminal.foregroundProcess()
            guard !foreground.atShell, let group = foreground.pgid, group > 1,
                  expected == nil || expected == group else {
                throw PtyError.connection(String(localized: "The agent is no longer in the foreground. Check the terminal before sending."))
            }
            // A message ending in an @ mention gets a space, which closes the file list the
            // CLI opened for it: Enter on that list picks a file instead of sending.
            let text = ChatCompletion.endsInMention(text) ? text + " " : text
            // With the agent gone, or never come, its shell would run the message as a command.
            let ready = { @MainActor in
                try await clear()
                guard terminal.termID == run, terminal.surfaceGeneration == surface else { throw PtyError.closed }
            }
            // A command must open the line, so its files follow it, as its arguments. Any
            // other message has them go first, pasted as a drop onto the terminal pastes
            // them, so the agent attaches them before the message is typed after them.
            let command = text.hasPrefix("/")
            // Everything is checked before anything is typed, so a message the terminal
            // refuses leaves nothing half-written in the agent's prompt.
            // Each in a paste of its own: Codex takes a picture only from a paste that is its path alone.
            let paths = try files.map { try TerminalSession.paste(command ? " " + $0.path : $0.path + " ") }
            let pasted = try text.isEmpty ? nil : TerminalSession.paste(text)
            let multiline = text.contains("\n")
            // Pasted, one line too: typed at this speed, Codex takes the Enter as a line break
            // (`TerminalSession.paste`). Claude Code takes an Enter that follows a paste of
            // several lines closely as part of it, so that Enter waits longer.
            var reserved = false
            // A paste holds the terminal for its Return: the next one of the message takes its place.
            let paste = { @MainActor (data: String) in
                if reserved {
                    await terminal.releaseAgentReservation(run: run)
                    reserved = false
                }
                guard terminal.termID == run, terminal.surfaceGeneration == surface else { throw PtyError.closed }
                try await terminal.writeAgentInput(data, agentPgid: group)
                reserved = true
            }
            let attach = { @MainActor in
                guard !paths.isEmpty else { return }
                try await ready()
                for (index, path) in paths.enumerated() {
                    if index > 0 { try await Task.sleep(for: .milliseconds(250)) }
                    try await paste(path)
                }
                try await Task.sleep(for: .milliseconds(600))
            }
            do {
                if !command { try await attach() }
                if let pasted {
                    try await ready()
                    try await paste(pasted)
                    try await Task.sleep(for: multiline ? .milliseconds(600) : TerminalSession.linePasteSettles)
                }
                if command { try await attach() }
                try await ready()
                try await terminal.writeAgentInput(submit, agentPgid: group)
            } catch {
                if reserved { await terminal.releaseAgentReservation(run: run) }
                throw error
            }
        }
    }
}
