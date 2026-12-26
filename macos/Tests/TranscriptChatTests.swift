import Foundation
import Testing

/// What the chat hands the terminal and its hooks, recorded.
@MainActor private final class ChatFixture {
    var typed: [String] = []
    /// The files pasted ahead of each typed message.
    var pasted: [[String]] = []
    var transcript = AgentTranscript(revision: "r0", turns: [], hooks: "installed")
    var runID: String? = "run-a"
    var watched: [String] = []
    var unwatched: [String] = []
    var answers: [(String, String)] = []
    var replies: [(String, AgentPromptReply)] = []
    var terminalShown = 0
    var watcher: PermissionWatcher?
    /// What the CLI offers the composer's `/`.
    var commands: [AgentCommand] = []
    /// The images written to files for it.
    var staged = 0
    /// The times its turn was stopped.
    var interrupts = 0
    /// What the CLI's profile says: a message typed while it works goes into its own queue.
    var queuesMidTurn = false
    /// The messages whose Enter was pressed.
    var entered: [String] = []
    /// The key each was sent with.
    var submitted: [String] = []
    var queueKey: String?
    /// Runs once the text is typed, before its Enter.
    var afterText: () async -> Void = {}
    /// What the transcript endpoint answers with `format=thread`, and the `since` of each read.
    var threadReply: JSONValue = ["revision": "t1", "snapshot": ["snapshotSequence": 5, "thread": ["id": "transcript-s1"]]]
    var threadSinces: [String?] = []
    /// What a first read answers instead: the end of a long conversation.
    var threadEnd: JSONValue?
    /// What the chat sent its page.
    var outputs: [ChatPageOutput] = []
    var threadPushes: [JSONValue] {
        outputs.compactMap { if case .push("thread", let value) = $0 { value } else { nil } }
    }
    var forks = 0
    /// The session's worktree, as the page's context names it.
    var cwd = "/work"
    /// The page's reads of the worktree, as they reached the chat backend.
    var folderReads: [(String, JSONValue)] = []
    /// The files the page asked to open.
    var opened: [String] = []

    /// The terminal's rows. There as the model is made, the app also reads the CLI's lists.
    var screen: [String]?

    /// Held strongly by what it builds: a send can finish after the test that started it.
    func model(remoteDriver: (any AgentDriver)? = nil) -> TranscriptChatModel {
        TranscriptChatModel(
            agentName: "Claude",
            load: { _ in
                var transcript = self.transcript
                transcript.agent = AgentProfile(id: "cli", queuesMidTurn: self.queuesMidTurn, queueKey: self.queueKey)
                return transcript
            },
            deliver: { text, files, submit, clear in
                try await clear()
                self.pasted.append(files.map(\.path))
                self.typed.append(text)
                await self.afterText()
                try await clear()
                self.entered.append(text)
                self.submitted.append(submit)
            },
            interrupt: { self.interrupts += 1 },
            commands: { self.commands },
            menus: screen == nil ? nil : AgentMenuModel(read: CodexMenu.read, promptLine: CodexMenu.promptLine, rows: { self.screen }, write: { _ in }),
            screen: { self.screen },
            remoteDriver: remoteDriver,
            promptLine: { CodexMenu.promptLine($0) ?? ClaudePrompt.line($0) },
            permissions: .init(
                runID: { self.runID },
                watch: { run, watcher in self.watched.append(run); self.watcher = watcher },
                unwatch: { run in self.unwatched.append(run) },
                answer: { id, decision in self.answers.append((id, decision)) },
                reply: { id, reply in self.replies.append((id, reply)) }),
            thread: .init(context: ChatPageContext(threadId: "transcript-s1", projectId: "p1", cwd: cwd, projectName: "Work"),
                          read: { since in
                              self.threadSinces.append(since)
                              return since == nil ? self.threadEnd ?? self.threadReply : self.threadReply
                          },
                          files: { @MainActor method, params in
                              self.folderReads.append((method, params))
                              return ["read": .string(method)]
                          }),
            showTerminal: { self.terminalShown += 1 },
            openFile: { path, _ in self.opened.append(path) },
            fork: { self.forks += 1 },
            stage: { _ in self.staged += 1; return "/tmp/My\\ Shot.png" },
            makePage: { context, backend in
                ChatPageModel(context: context, backend: backend, copy: { _ in }, output: { self.outputs.append($0) })
            })
    }
}

@MainActor struct SharedChatSendTests {
    @Test func macResolvesComposerOptions() {
        let commands = ["explain", "plan", "help"].map {
            AgentCommand(name: $0, description: "", hint: "", source: "builtin", plugin: nil)
        }
        #expect(ComposerCompletion.commandItems("pl", commands: commands).map(\.insert) == ["/plan ", "/explain "])
        let files: JSONValue = ["entries": [["path": "My File.swift"], ["path": "unusable\nname"]]]
        #expect(ComposerCompletion.fileItems(files, mode: .chat).map(\.insert) == ["@\"My File.swift\" "])
        #expect(ComposerCompletion.fileItems(files, mode: .terminal).map(\.insert) == ["@My\\ File.swift "])
        let block = ComposerTool.code.edit("你好")
        #expect(block?.draft == "你好\n```\n\n```")
        #expect(block?.caret == 7)
        #expect(ComposerTool.commands.edit("started") == nil)
    }

    @Test func compactCodexFooterIsNotDraftText() {
        let footer = "  GPT-6.3 Astra low"
        #expect(!CodexMenu.hasDraft(["› Ask Codex to do anything", "", footer]))
        #expect(CodexMenu.composerText(["› hello", "", footer]) == "hello")
        #expect(CodexMenu.hasDraft(["› ", footer]))
        #expect(CodexMenu.hasDraft(["› ", "  my draft", "", footer]))
    }

    @Test func onlyTheSyncedDraftCanBeSentOnce() async throws {
        let input = SessionInput()
        input.text = "from phone"
        await #expect(throws: DictationFailure.self) {
            try await input.sendChat("stale") { _ in Issue.record("Stale draft was submitted") }
        }
        let chat = ChatFixture().model()
        var checked: [String?] = []
        try await input.sendChat("from phone") { _ in
            try await TranscriptChatModel.sendShared(input.text, in: chat) { text, files, key, check in
                try await check()
                #expect(text == "from phone" && files.isEmpty && key == "\r")
                #expect(chat.sending)
                await #expect(throws: DictationFailure.self) {
                    try await input.sendChat("from phone") { _ in Issue.record("Duplicate submission") }
                }
                try await check()
            } check: { checked.append($0) }
        }
        #expect(checked == [nil, "from phone"])
        #expect(input.text.isEmpty && !chat.sending && chat.pendingPrompts == ["from phone"])
    }

    @Test func rejectedSendKeepsOneDraftAndSuccessKeepsNewEdits() async throws {
        let input = SessionInput()
        input.text = "review"
        let chat = ChatFixture().model()
        await #expect(throws: PtyError.self) {
            try await input.sendChat("review") { _ in
                try await TranscriptChatModel.sendShared(input.text, in: chat) { _, _, _, check in
                    try await check()
                    try await check()
                } check: { pasted in if pasted != nil { throw PtyError.inputBusy } }
            }
        }
        #expect(input.text == "review" && !chat.hasUnsent && chat.pendingPrompts.isEmpty)
        try await input.sendChat("review") { _ in input.text = "next" }
        #expect(input.text == "next")
    }
}

private extension TranscriptChatModel {
    /// A message sent from the composer, until it is typed or given back.
    func send(_ text: String, files: [ChatAttachment] = []) async {
        await (try? accept(text, files: files))?.value
    }
}

/// What a CLI asks as Claude draws it: Enter takes the marked answer.
private let question = ["  Do you want to proceed?", "❯ 1. Yes", "  2. No", "", "  Esc to cancel"]

private func prompt(_ id: String, at date: Date) -> TranscriptTurn {
    TranscriptTurn(id: id, role: .user, timestamp: ISO8601DateFormatter().string(from: date), ended: nil, model: nil,
                   blocks: [TranscriptBlock(type: .text, text: id, id: nil, name: nil, summary: nil, command: nil,
                                            path: nil, old: nil, new: nil, output: nil, isError: nil)])
}

@MainActor private func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<50 where !condition() { try await Task.sleep(for: .milliseconds(100)) }
    #expect(condition())
}

/// The chat has no queue: each message is typed as it is sent, whatever the CLI says of queueing and
/// whether or not its hooks are there, and is shown as sent until the transcript has it.
@MainActor @Test func messagesAreTypedAsTheyAreSentWhileTheAgentWorks() async {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.transcript = AgentTranscript(revision: "r0", turns: [], hooks: "absent")
    await chat.refresh()
    chat.setAgentState(busy: true, idle: false)
    await chat.send("and the tests")
    await chat.send("then the docs")
    #expect(fixture.entered == ["and the tests", "then the docs"] && chat.returned == nil && chat.error == nil)
    #expect(chat.pendingPrompts == ["and the tests", "then the docs"] && chat.composerState.pending == chat.pendingPrompts)
    fixture.transcript = AgentTranscript(revision: "r1", turns: [prompt("and the tests", at: Date())], hooks: "absent")
    await chat.refresh()
    #expect(chat.pendingPrompts == ["then the docs"], "The CLI still has the other in its queue")
}

/// A command the CLI answers by itself is in no transcript: its bubble goes with the CLI at its prompt.
@MainActor @Test func aCommandTheTranscriptNeverHasDoesNotStayAsSent() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.setAgentState(busy: false, idle: true)
    chat.appear()
    defer { chat.retire() }
    await chat.send("/status")
    #expect(chat.pendingPrompts == ["/status"])
    try await Task.sleep(for: .seconds(3))
    try await eventually { chat.pendingPrompts.isEmpty }
}

/// A session that goes on in another agent has a chat of that agent's: a message the one before was not
/// given is back in its composer, with its files, and is not sent by itself.
@MainActor @Test func aMessageNeverSentGoesToTheChatOfTheAgentThatComes() async {
    let shot = ChatAttachment(path: "/tmp/My\\ Shot.png", name: "My Shot.png"), other = ChatAttachment(path: "/tmp/other.png", name: "other.png")
    let asked = ChatFixture(), before = asked.model(), fixture = ChatFixture(), after = fixture.model()
    asked.screen = question
    #expect(!before.hasUnsent)
    await before.send("first", files: [shot])
    await before.send("second", files: [other])
    #expect(before.hasUnsent && asked.typed.isEmpty)
    after.takeUnsent(from: before)
    // Both, in the order they were written.
    #expect(after.returned?.text == "first\nsecond" && fixture.typed.isEmpty)
    #expect(after.returned?.files == [.init(id: shot.id.uuidString, name: "My Shot.png", path: "/tmp/My Shot.png"),
                                      .init(id: other.id.uuidString, name: "other.png", path: "/tmp/other.png")])
}

@MainActor @Test func theSentBubbleClearsOnAPromptWrittenAfterItNotOnTheCount() async {
    let fixture = ChatFixture(), chat = fixture.model()
    let old = Date().addingTimeInterval(-600)
    fixture.transcript = AgentTranscript(revision: "r1", turns: [prompt("a", at: old), prompt("b", at: old)], hooks: "installed")
    await chat.refresh()
    chat.setAgentState(busy: false, idle: true)
    await chat.send("c")
    #expect(chat.pendingPrompts == ["c"])
    // The window moved: an old prompt fell off the front and a new one came in, so the count held.
    fixture.transcript = AgentTranscript(revision: "r2", turns: [prompt("b", at: old), prompt("c", at: Date())], hooks: "installed")
    await chat.refresh()
    #expect(chat.pendingPrompts.isEmpty)
}

@MainActor @Test func aSentBubbleStaysWhileOnlyOlderPromptsAreRead() async {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.setAgentState(busy: false, idle: true)
    await chat.send("c")
    fixture.transcript = AgentTranscript(revision: "r1", turns: [prompt("a", at: Date().addingTimeInterval(-600))], hooks: "installed")
    await chat.refresh()
    #expect(chat.pendingPrompts == ["c"])
}

private func stamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

@MainActor @Test func anInterruptTheHooksMissedIsReadFromTheTranscript() async {
    let fixture = ChatFixture(), chat = fixture.model()
    // The turn started, and Claude sends no Stop for an interrupt: the hooks still say busy.
    chat.setAgentState(busy: true, idle: false)
    try? await Task.sleep(for: .milliseconds(20))
    fixture.transcript = AgentTranscript(revision: "r1", turns: [], hooks: "installed", atPrompt: stamp(Date()))
    await chat.refresh()
    #expect(chat.atPrompt)
    await chat.send("try it another way")
    #expect(fixture.typed == ["try it another way"] && !chat.atPrompt, "Typing it starts work again")
}

@MainActor @Test func aFreshCodexSessionTakesAMessageAtOnce() async {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.transcript = AgentTranscript(revision: "r1", turns: [], hooks: "installed", atPrompt: stamp(Date().addingTimeInterval(-30)))
    await chat.refresh()
    await chat.send("hello")
    #expect(fixture.typed == ["hello"])
}

@MainActor @Test func aPromptMarkerOlderThanTheTurnIsNotItsEnd() async {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.transcript = AgentTranscript(revision: "r1", turns: [], hooks: "installed", atPrompt: stamp(Date().addingTimeInterval(-30)))
    await chat.refresh()
    // A turn began after the marker was written; the transcript has not caught up.
    chat.setAgentState(busy: true, idle: false)
    fixture.transcript = AgentTranscript(revision: "r2", turns: [], hooks: "installed", atPrompt: stamp(Date().addingTimeInterval(-30)))
    await chat.refresh()
    #expect(!chat.atPrompt)
}

@Test func theTranscriptCarriesTheProfileTheBackendSends() throws {
    // `Profile` in crates/cascade-backend/src/agents/mod.rs, as it serializes.
    let json = #"{"revision":"r","turns":[],"hooks":"installed","asking":true,"agent":{"id":"codex","queuesMidTurn":true,"queueKey":"\t"}}"#
    let transcript = try JSONDecoder().decode(AgentTranscript.self, from: Data(json.utf8))
    #expect(transcript.agent == AgentProfile(id: "codex", queuesMidTurn: true, queueKey: "\t") && transcript.asking == true)
}

@Test func theTranscriptCarriesWhatTheAgentIsDoing() throws {
    // As `transcript::read` writes it: each tool call's kind, and the call still out.
    let json = #"{"revision":"r","hooks":"installed","activity":{"kind":"run","detail":"Run the tests"},"turns":[{"id":"a","role":"assistant","blocks":[{"type":"tool","name":"Bash","kind":"run","summary":"Run the tests"}]}]}"#
    let transcript = try JSONDecoder().decode(AgentTranscript.self, from: Data(json.utf8))
    #expect(transcript.activity == AgentActivity(kind: "run", detail: "Run the tests"))
    #expect(transcript.turns?.first?.blocks.first?.kind == "run")
}

// Codex refuses a command entered mid-turn, and queues one sent with Tab; a message it takes at once.
@MainActor @Test func aCommandSentMidTurnGoesToTheCLIsOwnQueue() async {
    let fixture = ChatFixture()
    fixture.queuesMidTurn = true
    fixture.queueKey = "\t"
    let chat = fixture.model()
    await chat.refresh()
    chat.setAgentState(busy: true, idle: false)
    for text in ["/compact", "and the tests"] { await chat.send(text) }
    chat.setAgentState(busy: false, idle: true)
    await chat.send("/compact")
    #expect(fixture.entered == ["/compact", "and the tests", "/compact"] && fixture.submitted == ["\t", "\r", "\r"])
}

/// Its Enter would pick the question's first answer, or allow the tool: the message goes back into the box,
/// with why, however the question is known of.
@MainActor @Test func aMessageIsNotTypedIntoAQuestion() async {
    for known in ["hook", "transcript", "screen", "card"] {
        let fixture = ChatFixture(), chat = fixture.model()
        if known == "transcript" { fixture.transcript = AgentTranscript(revision: "r1", turns: [], hooks: "installed", asking: true) }
        if known == "screen" { fixture.screen = question }
        await chat.refresh()
        chat.setAgentState(busy: true, idle: false, asking: known == "hook")
        if known == "card" {
            chat.appear()
            try? await eventually { fixture.watcher != nil }
            fixture.watcher?.show(AgentPermissionPrompt(id: "p1", details: .init(tool: "Bash", detail: "rm -rf build", reason: "")))
        }
        await chat.send("and the tests")
        #expect(fixture.typed.isEmpty && chat.returned?.text == "and the tests" && chat.pendingPrompts.isEmpty, "\(known)")
        #expect(chat.error?.contains("is asking something in the terminal") == true, "\(known)")
        // Answered, the next goes.
        fixture.screen = nil
        fixture.watcher?.show(nil)
        fixture.transcript = AgentTranscript(revision: "r2", turns: [], hooks: "installed", asking: false)
        await chat.refresh()
        chat.setAgentState(busy: true, idle: false)
        await chat.send("again")
        #expect(fixture.entered == ["again"] && chat.error == nil, "\(known)")
        chat.retire()
    }
}

/// Claude at its own prompt, at work or not, as it draws it with `draft` written there.
private func claudePrompt(_ draft: String = "") -> [String] {
    let rule = String(repeating: "─", count: 60)
    return ["❯ 1. an older message", "", "✻ Working… (3s · esc to interrupt)", rule] + ("❯ " + draft).components(separatedBy: "\n") + [rule, "  Opus 5.6 · high"]
}

@Test func claudesOwnPromptIsTold() {
    #expect(ClaudePrompt.line(claudePrompt()) == .working && ClaudePrompt.line(claudePrompt("1. one\n  2. two")) == .working)
    #expect(ClaudePrompt.line(question) == nil && ClaudePrompt.line([String(repeating: "─", count: 60)] + question) == nil)
}

/// A question answered in the terminal is told of by nothing: the CLI's own prompt back on the screen
/// says so, once a question just asked has had its time to be drawn.
@MainActor @Test func anAnswerGivenInTheTerminalIsSeenOnItsScreen() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.screen = claudePrompt()
    chat.drawsWithin = 1000
    await chat.refresh()
    chat.setAgentState(busy: true, idle: false, asking: true)
    await chat.send("too soon")
    #expect(fixture.typed.isEmpty && chat.returned?.text == "too soon")
    chat.drawsWithin = 0
    await chat.send("go on")
    #expect(fixture.entered == ["go on"] && chat.error == nil)
}

/// With no hook to tell of it, a question that goes up between a message's text and its Enter is seen on
/// the screen; a message that is itself a numbered list is not taken for one.
@MainActor @Test func theScreenIsReadAgainBeforeEnter() async {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.transcript = AgentTranscript(revision: "r0", turns: [], hooks: "absent")
    fixture.screen = claudePrompt()
    await chat.refresh()
    chat.setAgentState(busy: true, idle: false)
    fixture.afterText = { fixture.screen = question }
    await chat.send("and the tests")
    #expect(fixture.entered.isEmpty && chat.returned?.text == "and the tests" && chat.error?.contains("what was typed") == true)
    fixture.screen = ["› Ask Codex to do anything"]
    fixture.afterText = { fixture.screen = ["› 1. fix it", "  2. test it", "", "  GPT-6.3 Astra low"] }
    await chat.send("1. fix it\n2. test it")
    #expect(fixture.entered == ["1. fix it\n2. test it"])
}

/// Something comes between a message's text and its Enter: nothing more is typed, it comes back to the box,
/// and the text left in the terminal's prompt is said to be there.
@MainActor @Test func aMessageStoppedMidwayComesBackToTheField() async {
    for stop in ["question", "leave", "restart"] {
        let fixture = ChatFixture(), chat = fixture.model()
        await chat.refresh()
        chat.setAgentState(busy: true, idle: false)
        fixture.afterText = {
            switch stop {
            case "question": chat.setAgentState(busy: true, idle: false, asking: true)
            case "leave": chat.disappear()
            default: chat.setAgentState(busy: false, idle: false, startedAt: Date())
            }
        }
        await chat.send("and the tests")
        #expect(fixture.typed == ["and the tests"] && fixture.entered.isEmpty, "\(stop)")
        #expect(chat.returned?.text == "and the tests" && !chat.sending && chat.pendingPrompts.isEmpty, "\(stop)")
        #expect(chat.error?.contains("What was typed") == true || chat.error?.contains("what was typed") == true, "\(stop)")
    }
}

@MainActor @Test func approvalsFollowARestartedTerminalAndATerminalFallbackShowsIt() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    try await eventually { fixture.watched == ["run-a"] }
    let details = AgentPermissionPrompt.Details(tool: "Bash", detail: "rm -rf build", reason: "")
    fixture.watcher?.show(AgentPermissionPrompt(id: "p1", details: details))
    #expect(chat.permission?.id == "p1")
    // A restart gives the terminal a new run id; its approvals must still reach the chat.
    fixture.runID = "run-b"
    try await eventually { fixture.watched == ["run-a", "run-b"] }
    #expect(fixture.unwatched == ["run-a"] && chat.permission == nil)
    fixture.watcher?.movedToTerminal()
    #expect(fixture.terminalShown == 1)
}

@MainActor @Test func aRetiredChatRefusesEverything() async {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.retire()
    await chat.send("late")
    chat.appear()
    chat.setAgentState(busy: false, idle: true)
    await chat.refresh()
    #expect(fixture.typed.isEmpty && fixture.watched.isEmpty && chat.page == nil && !chat.loaded)
}

@MainActor @Test func aJustStartedAgentIsTypedAtOnceItIsAtItsPrompt() async throws {
    for seen in ["transcript", "hook"] {
        let fixture = ChatFixture(), chat = fixture.model()
        let started = Date()
        // Resumed into its old conversation: the transcript's last turn end is from before this start.
        fixture.transcript = AgentTranscript(revision: "r1", turns: [], hooks: "installed", atPrompt: stamp(started.addingTimeInterval(-60)))
        chat.setAgentState(busy: false, idle: false, startedAt: started)
        await chat.refresh()
        #expect(!chat.atPrompt)
        let sending = Task { await chat.send("hello") }
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.typed.isEmpty && chat.composerState.pending == ["hello"], "Shown as sent as it starts")
        if seen == "hook" { chat.setAgentState(busy: false, idle: true, startedAt: started) } else {
            fixture.transcript = AgentTranscript(revision: "r2", turns: [], hooks: "installed", atPrompt: stamp(started.addingTimeInterval(1)))
            await chat.refresh()
        }
        await sending.value
        #expect(fixture.entered == ["hello"], "\(seen)")
    }
}

@MainActor @Test func aShellThatWasAlreadyRunningTakesAMessageAtOnce() async {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.transcript = AgentTranscript(revision: "r1", turns: [], hooks: "installed", atPrompt: stamp(Date().addingTimeInterval(-60)))
    chat.setAgentState(busy: false, idle: false, startedAt: nil)
    await chat.refresh()
    #expect(chat.atPrompt)
}

@MainActor @Test func filesGoWithTheMessageAndComeBackWithIt() async {
    let fixture = ChatFixture(), chat = fixture.model()
    let shot = ChatAttachment(path: "/tmp/image.png", name: "image.png")
    fixture.screen = question
    await chat.send("", files: [shot])
    #expect(chat.returned?.files.map(\.path) == ["/tmp/image.png"] && fixture.typed.isEmpty, "Files alone are a message")
    fixture.screen = nil
    await chat.send("what is this", files: [shot])
    #expect(fixture.pasted == [["/tmp/image.png"]] && fixture.typed == ["what is this"])
    #expect(chat.pendingPrompts == ["image.png\n\nwhat is this"])
}

private func command(_ name: String, _ description: String = "", hint: String = "", source: String = "builtin") -> AgentCommand {
    AgentCommand(name: name, description: description, hint: hint, source: source, plugin: nil)
}

private func ask(_ id: String, _ method: String, _ params: JSONValue = [:]) -> JSONValue {
    ["kind": "request", "id": .string(id), "method": .string(method), "params": params]
}

private func start(_ id: String, _ text: String, attachments: [JSONValue] = []) -> JSONValue {
    ask(id, "orchestration.dispatchCommand", ["command": ["type": "thread.turn.start", "threadId": "transcript-s1",
                                                          "message": ["text": .string(text), "attachments": .array(attachments)]]])
}

@MainActor private extension ChatFixture {
    func reply(_ id: String) -> JSONValue? {
        outputs.lazy.compactMap { if case .reply(id, let value) = $0 { value } else { nil } }.first
    }
    /// What the page's composer was last told.
    var composer: JSONValue? {
        outputs.last { if case .push("terminal", _) = $0 { true } else { false } }
            .flatMap { if case .push(_, let value) = $0 { value } else { nil } }
    }
}

/// A message sent from the page is typed into the terminal, its image staged as a file and pasted first.
@MainActor @Test func theTranscriptPagesComposerTypesIntoTheTerminal() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.setAgentState(busy: false, idle: true)
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    let context = try #require(fixture.outputs.first.flatMap { if case .push("context", let value) = $0 { value } else { nil } })
    #expect(context["readOnly"] == true && context["terminal"]?["takesFiles"] == true)

    let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
    page.receive(message: ask("save", "attachments.save", ["type": "image", "name": "shot.png", "mimeType": "image/png", "dataBase64": .string(png)]))
    try await eventually { fixture.reply("save") != nil }
    let saved = try #require(fixture.reply("save")?["result"])
    #expect(saved["type"] == "image" && saved["name"] == "shot.png")
    page.receive(message: start("send", "what is this", attachments: [saved]))
    try await eventually { fixture.entered == ["what is this"] }
    #expect(fixture.staged == 1 && fixture.pasted == [["/tmp/My\\ Shot.png"]])
    try await eventually { fixture.reply("send")?["ok"] == true && fixture.composer?["pending"]?.array?.last?.string?.hasSuffix("what is this") == true }

    // An attachment the page was never given is no file to paste.
    page.receive(message: start("forged", "x", attachments: [["type": "image", "id": "/etc/passwd"]]))
    try await eventually { fixture.reply("forged") != nil }
    #expect(fixture.reply("forged")?["ok"] == false && fixture.entered.count == 1)
}

/// A message the terminal was not given goes back to the page, until the page has it.
@MainActor @Test func aMessageNotGivenToTheTerminalGoesBackIntoThePagesComposer() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.screen = question
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    page.receive(message: start("one", "first"))
    try await eventually { fixture.composer?["returned"]?["text"] == "first" }
    #expect(fixture.reply("one")?["ok"] == true && fixture.typed.isEmpty && fixture.composer?["error"]?.string != nil)
    let id = try #require(fixture.composer?["returned"]?["id"])
    page.receive(message: ask("taken", "terminal.returnedTaken", ["id": id]))
    try await eventually { fixture.composer?["returned"] == nil && !chat.hasUnsent }
    fixture.screen = nil
    page.receive(message: start("two", "second"))
    page.receive(message: start("three", "third"))
    try await eventually { fixture.entered == ["second", "third"] }
}

/// Stop is the terminal's Escape, and only while the agent works: at its prompt Escape does other things.
@MainActor @Test func thePagesStopInterruptsTheTerminalsTurn() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    let stop: (String) -> JSONValue = { ask($0, "orchestration.dispatchCommand", ["command": ["type": "thread.turn.interrupt", "threadId": "transcript-s1"]]) }
    chat.setAgentState(busy: false, idle: true)
    page.receive(message: stop("idle"))
    try await eventually { fixture.reply("idle") != nil }
    #expect(fixture.interrupts == 0)
    chat.setAgentState(busy: true, idle: false)
    page.receive(message: stop("busy"))
    try await eventually { fixture.interrupts == 1 }
}

/// A new Codex conversation says nothing of being ready before its first message, but its screen does. What
/// Codex asks as it starts is the person's to answer first.
@MainActor @Test func aNewConversationsFirstMessageGoesOnceItsPromptIsSeen() async throws {
    let fixture = ChatFixture()
    fixture.screen = ["  Trust this folder?", "", "› 1. Trust and continue", "  2. Back to Agent Command Center", "", "  enter continue · esc back · ⌃c quit"]
    let chat = fixture.model()
    chat.setAgentState(busy: false, idle: false, startedAt: Date())
    await chat.send("/review")
    #expect(fixture.typed.isEmpty && chat.returned?.text == "/review")
    fixture.screen = ["  Starting"]
    let sending = Task { await chat.send("/review") }
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.typed.isEmpty && chat.composerState.pending == ["/review"])
    fixture.screen = ["›⠁Ask Codex to do anything   ⠈", "", "  GPT-6.3 Astra low · Context 0% used · work", "  ← for agents       ⚠ 1 warning · f2 to view"]
    await sending.value
    #expect(fixture.entered == ["/review"])
}

/// A list a command opened takes every key: a message sent then comes back, and the command's own bubble
/// goes, as the list is its answer.
@MainActor @Test func aMessageIsNotTypedIntoTheAgentsList() async throws {
    let fixture = ChatFixture()
    fixture.screen = ["› Ask Codex to do anything", "  ? for shortcuts"]
    let chat = fixture.model()
    chat.setAgentState(busy: false, idle: true)
    chat.appear()
    defer { chat.retire() }
    await chat.send("/review")
    #expect(fixture.typed == ["/review"] && chat.pendingPrompts == ["/review"])
    fixture.screen = ["  Select a review preset", "", "› 1. Review a commit", "  2. Custom review instructions", "", "  enter select · esc back"]
    // Before the chat has looked again: it looks as it is about to type.
    await chat.send("next")
    #expect(fixture.typed == ["/review"] && chat.returned?.text == "next")
    try await eventually { chat.pendingPrompts.isEmpty && chat.menus?.menu?.choices.count == 2 }
}

/// Stop with a message waiting for the agent to start: it comes back to the box, never typed.
@MainActor @Test func stopGivesAMessageNotYetTypedBack() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    chat.setAgentState(busy: false, idle: false, startedAt: Date())
    let sending = Task { await chat.send("next") }
    try await eventually { chat.sending }
    page.receive(message: ask("stop", "orchestration.dispatchCommand", ["command": ["type": "thread.turn.interrupt", "threadId": "transcript-s1"]]))
    await sending.value
    #expect(fixture.typed.isEmpty && chat.composerState.returned?.text == "next" && chat.error == nil)
}

/// Stop as a message is being typed: it comes back, and nothing says the agent asked something.
@MainActor @Test func stopAsAMessageIsTypedGivesItBackAndSaysSo() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    chat.setAgentState(busy: true, idle: false)
    fixture.queuesMidTurn = true
    await chat.refresh()
    fixture.afterText = {
        page.receive(message: ask("stop", "orchestration.dispatchCommand", ["command": ["type": "thread.turn.interrupt", "threadId": "transcript-s1"]]))
        // The Stop is heard between the text and the key that sends it.
        for _ in 0..<500 where !chat.stopTyping { try? await Task.sleep(for: .milliseconds(10)) }
        chat.setAgentState(busy: true, idle: false, asking: true)
    }
    await chat.send("half typed")
    try await eventually { fixture.interrupts == 1 }
    #expect(fixture.entered.isEmpty && chat.composerState.returned?.text == "half typed")
    #expect(chat.error?.contains("Stopped before this message was sent") == true)
}

/// A message sent right behind one that is stopped is stopped with it, however far the first had come.
@MainActor @Test func whatStopsAMessageStopsTheOneBehindIt() async throws {
    for typed in [false, true] {
        let fixture = ChatFixture(), chat = fixture.model()
        chat.appear()
        defer { chat.retire() }
        let page = try #require(chat.page)
        page.receive(message: pageReady)
        if typed {
            chat.setAgentState(busy: true, idle: false)
            fixture.afterText = { for _ in 0..<500 where !chat.stopTyping { try? await Task.sleep(for: .milliseconds(10)) } }
        } else { chat.setAgentState(busy: false, idle: false, startedAt: Date()) }
        let first = Task { await chat.send("first") }
        try await eventually { chat.sending && (!typed || fixture.typed == ["first"]) }
        let second = Task { await chat.send("second") }
        try await Task.sleep(for: .milliseconds(100))
        page.receive(message: ask("stop", "orchestration.dispatchCommand", ["command": ["type": "thread.turn.interrupt", "threadId": "transcript-s1"]]))
        await first.value; await second.value
        #expect(fixture.entered.isEmpty && fixture.typed == (typed ? ["first"] : []))
        #expect(chat.returned?.text == "first\nsecond" && (chat.error != nil) == typed)
    }
}

/// After a relaunch the app only guesses that a question may be up: a list on the screen is shown all the same.
@MainActor @Test func aListIsShownWhileAQuestionIsOnlyGuessed() async throws {
    let fixture = ChatFixture()
    fixture.screen = ["  Select a review preset", "", "› 1. Review a commit", "  2. Custom review instructions", "", "  enter select · esc back"]
    let chat = fixture.model()
    chat.setAgentState(busy: false, idle: false, asking: true)
    chat.appear()
    defer { chat.retire() }
    try await eventually { chat.menus?.menu?.choices.count == 2 }
}

@MainActor @Test func thePagesComposerListsTheCLIsCommands() async throws {
    let fixture = ChatFixture()
    fixture.commands = [command("compact"), command("add-dir", "Add a folder", hint: "<path>")]
    let chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    page.receive(message: ask("can", "provider.getComposerCapabilities", ["provider": "claudeAgent"]))
    page.receive(message: ask("list", "provider.listCommands"))
    try await eventually { fixture.reply("can") != nil && fixture.reply("list") != nil }
    #expect(fixture.reply("can")?["result"]?["supportsNativeSlashCommandDiscovery"] == true)
    #expect(fixture.reply("list")?["result"]?["commands"] == [["name": "compact"], ["name": "add-dir", "description": "<path>  Add a folder"]])
}

@Test func aMessageEndsInAMentionEvenWhenItsPathHasSpaces() {
    #expect(ChatCompletion.endsInMention("read @docs/Release\\ Notes.md"))
    #expect(ChatCompletion.endsInMention("@src/main.rs"))
    #expect(ChatCompletion.endsInMention(#"read @"docs/Release Notes.md""#))
    #expect(ChatCompletion.endsInMention(#"@"a \"b\" c.md""#))
    #expect(!ChatCompletion.endsInMention(#"read @"docs/Release Notes.md" please"#))
    #expect(!ChatCompletion.endsInMention("read @src/main.rs please"))
    #expect(!ChatCompletion.endsInMention("mail me@host"))
}

@MainActor @Test func aCommandWithAFileDoesNotShowTheTerminal() async {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.setAgentState(busy: false, idle: true)
    await chat.send("/model", files: [ChatAttachment(path: "/tmp/a.png", name: "a.png")])
    #expect(fixture.typed == ["/model"] && fixture.pasted == [["/tmp/a.png"]] && fixture.terminalShown == 0)
}

@Test func aPasteOfEscapedPathsSplitsIntoItsFiles() {
    let files = ChatAttachmentReader.files(pasted: "/tmp/My\\ Shot.png /tmp/b\\(1\\).txt")
    #expect(files.map(\.path) == ["/tmp/My\\ Shot.png", "/tmp/b\\(1\\).txt"])
    #expect(files.map(\.name) == ["My Shot.png", "b(1).txt"])
    #expect(ChatAttachmentReader.files([URL(fileURLWithPath: "/tmp/My Shot.png")]).map(\.path) == ["/tmp/My\\ Shot.png"])
}

private func answer(_ id: String, _ decision: String) -> JSONValue {
    ["kind": "request", "id": .string("req-\(id)-\(decision)"), "method": "orchestration.dispatchCommand",
     "params": ["command": ["type": "thread.approval.respond", "threadId": "transcript-s1", "requestId": .string(id),
                            "decision": .string(decision)]]]
}

private let pageReady: JSONValue = ["kind": "event", "name": "ready", "payload": [:]]

/// The page gets the transcript as a read-only thread, and a new snapshot only once it moved on:
/// a read that comes back with the same sequence, or with none (unchanged since), sends nothing.
@MainActor @Test func theTranscriptPageGetsASnapshotOnlyWhenItMovesOn() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    chat.disappear()
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    try await eventually { fixture.threadPushes.count == 1 }
    let context = try #require(fixture.outputs.first.flatMap { if case .push("context", let value) = $0 { value } else { nil } })
    #expect(context["readOnly"] == true && context["threadId"] == "transcript-s1")
    #expect(fixture.threadSinces == [nil], "The page's own read is a whole one")
    #expect(fixture.threadPushes[0]["snapshot"]?["snapshotSequence"] == 5)

    await chat.refresh()
    #expect(fixture.threadSinces.last == "t1" && fixture.threadPushes.count == 1, "The same sequence again is not pushed")

    fixture.threadReply = ["revision": "t2", "snapshot": ["snapshotSequence": 9, "thread": ["id": "transcript-s1"]]]
    await chat.refresh()
    #expect(fixture.threadPushes.count == 2 && fixture.threadPushes[1]["snapshot"]?["snapshotSequence"] == 9)

    // A backend that can tell answers an unchanged thread with its revision alone.
    fixture.threadReply = ["revision": "t2"]
    await chat.refresh()
    fixture.threadReply = ["revision": "t1", "snapshot": ["snapshotSequence": 7, "thread": ["id": "transcript-s1"]]]
    await chat.refresh()
    #expect(fixture.threadPushes.count == 2, "Nothing unchanged or older goes to the page")
    #expect(fixture.threadSinces.last == "t2")
    chat.retire()
}

/// A long conversation opens at its end, and what came before follows at once, with no poll to wait for.
@MainActor @Test func aLongConversationOpensAtItsEndAndTheRestFollows() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.threadEnd = ["revision": "end-t1", "partial": true, "snapshot": ["snapshotSequence": 4, "thread": ["id": "transcript-s1"]]]
    chat.appear()
    chat.disappear()
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    try await eventually { fixture.threadPushes.count == 2 }
    #expect(fixture.threadSinces == [nil, "end-t1"])
    #expect(fixture.threadPushes.contains { $0["snapshot"]?["snapshotSequence"] == 5 })
    await chat.refresh()
    #expect(fixture.threadPushes.count == 2, "The whole of it is given once")
    // A page that comes up again has nothing of it.
    page.receive(message: pageReady)
    try await eventually { fixture.threadPushes.count == 4 }
    #expect(fixture.threadPushes.suffix(2).contains { $0["snapshot"]?["snapshotSequence"] == 5 })
    chat.retire()
}

/// The agent's questions, asked in the page's own panel, are answered by each question's id, and
/// the panel's Cancel declines them as Esc does in the terminal.
@MainActor @Test func theTranscriptPageAnswersQuestionsAndItsCancelDeclines() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    try await eventually { fixture.watcher != nil && !fixture.threadPushes.isEmpty }
    func respond(_ id: String, _ answers: JSONValue) -> JSONValue {
        ["kind": "request", "id": .string("req-\(id)"), "method": "orchestration.dispatchCommand",
         "params": ["command": ["type": "thread.user-input.respond", "threadId": "transcript-s1", "requestId": .string(id),
                                "answers": answers]]]
    }
    page.receive(message: respond("q1", ["q-0": "Trigger word"]))
    try await eventually { fixture.replies.count == 1 }
    page.receive(message: respond("q2", [:]))
    try await eventually { fixture.replies.count == 2 }
    #expect(fixture.replies[0].0 == "q1" && fixture.replies[0].1 == AgentPromptReply(choice: "answer", answers: ["q-0": ["Trigger word"]]))
    #expect(fixture.replies[1].0 == "q2" && fixture.replies[1].1 == AgentPromptReply(choice: "deny"))
    #expect(fixture.answers.isEmpty, "a question is not an approval")

    // Some questions answered and some not: refused, so the panel stays to finish.
    let two = AgentPrompt(kind: "question", choices: [.init(id: "answer", role: "allow"), .init(id: "deny", role: "deny")],
                          questions: [.init(id: "q-0", header: "A", question: "A?", options: [], multiSelect: false),
                                      .init(id: "q-1", header: "B", question: "B?", options: [], multiSelect: false)])
    fixture.watcher?.show(AgentPermissionPrompt(id: "q3", details: .init(tool: "AskUserQuestion", detail: "", reason: "", prompt: two)))
    page.receive(message: respond("q3", ["q-0": "Yes"]))
    try await eventually {
        fixture.outputs.contains { if case .reply(let id, let value) = $0 { id == "req-q3" && value["ok"] == false } else { false } }
    }
    #expect(fixture.replies.count == 2)

    // Answers for an approval would go back to the terminal unseen: refused.
    fixture.watcher?.show(AgentPermissionPrompt(id: "p9", details: .init(tool: "Bash", detail: "ls", reason: "")))
    page.receive(message: respond("p9", ["q-0": "Yes"]))
    func refused() -> Bool {
        fixture.outputs.contains { if case .reply(let id, let value) = $0 { id == "req-p9" && value["ok"] == false } else { false } }
    }
    try await eventually { refused() }
    #expect(fixture.replies.count == 2)
}

/// The approval the page shows is answered through the permission route: accept allows, decline
/// and cancel deny, and one too long to have been shown whole, or a plan, goes to the terminal instead.
@MainActor @Test func theTranscriptPageAnswersApprovalsThroughThePermissionRoute() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    try await eventually { fixture.watcher != nil && !fixture.threadPushes.isEmpty }
    let reads = fixture.threadSinces.count
    page.receive(message: answer("p1", "accept"))
    page.receive(message: answer("p2", "decline"))
    page.receive(message: answer("p3", "cancel"))
    page.receive(message: answer("p4", "acceptForSession"))
    try await eventually { fixture.answers.count == 4 }
    #expect(Set(fixture.answers.map { "\($0.0)=\($0.1)" }) == ["p1=allow", "p2=deny", "p3=deny", "p4=allow-lasting"])
    func replies() -> [JSONValue] { fixture.outputs.compactMap { if case .reply(_, let value) = $0 { value } else { nil } } }
    try await eventually { replies().count == 4 }
    #expect(replies().allSatisfy { $0["ok"] == true && $0["result"]?["sequence"] != nil })
    #expect(fixture.threadSinces.count > reads, "An answer reads the thread again")

    fixture.watcher?.show(AgentPermissionPrompt(id: "p5", details: .init(tool: "Bash", detail: "x", reason: "", truncated: true)))
    page.receive(message: answer("p5", "accept"))
    try await eventually { fixture.answers.count == 5 }
    #expect(fixture.answers.last! == ("p5", "pass") && fixture.terminalShown == 1 && chat.permission == nil)

    let plan = AgentPrompt(kind: "plan", choices: [.init(id: "allow-edits", role: "allow"), .init(id: "allow", role: "allow"),
                                                   .init(id: "deny", role: "deny")], plan: "1. Do it")
    fixture.watcher?.show(AgentPermissionPrompt(id: "p6", details: .init(tool: "ExitPlanMode", detail: "", reason: "", prompt: plan)))
    page.receive(message: answer("p6", "acceptForSession"))
    try await eventually { fixture.answers.count == 6 }
    #expect(fixture.answers.last! == ("p6", "pass") && fixture.terminalShown == 2)
}

/// The page cannot continue a terminal's conversation: anything but an approval is refused.
@Test func theTranscriptPageRefusesWhatOnlyTheTerminalCanDo() async throws {
    let backend = TranscriptPageBackend(read: { ["snapshotSequence": 1, "thread": ["id": "t"]] },
                                        respond: { _, _ in ["sequence": 1] })
    for (method, params) in [("orchestration.dispatchCommand", ["command": ["type": "thread.turn.start"]] as JSONValue),
                             ("provider.listModels", ["provider": "claudeAgent"]), ("attachments.save", [:]),
                             // No chat backend to read the worktree through.
                             ("projects.readFile", ["cwd": "/work", "relativePath": "a"])] {
        do { _ = try await backend.call(method, params: params); Issue.record("\(method) was answered") }
        catch let error as ChatRPCError { #expect(error.code == "unavailable") }
    }
    let unknown: JSONValue = ["command": ["type": "thread.approval.respond", "requestId": "p", "decision": "maybe"]]
    do { _ = try await backend.call("orchestration.dispatchCommand", params: unknown); Issue.record("An unknown decision was sent") }
    catch let error as ChatRPCError { #expect(error.code == "invalid") }
    #expect(try await backend.call("orchestration.getThreadDetailSnapshot", params: ["threadId": "t"])["snapshotSequence"] == 1)
    #expect(try await backend.providers() == [])
}

/// The page's file-reference previews read the worktree through the chat backend: as the
/// worktree, whatever folder or thread the page named, since the transcript is not a chat.
@MainActor @Test func theTranscriptPageReadsTheWorktreeThroughTheChatBackend() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    for method in ["projects.searchEntries", "projects.readFile", "projects.resolveWorkspaceFileReferences"] {
        page.receive(message: ["kind": "request", "id": .string(method), "method": .string(method),
                               "params": ["cwd": "/elsewhere", "threadId": "transcript-s1", "query": "a"]])
    }
    try await eventually { fixture.folderReads.count == 3 }
    #expect(Set(fixture.folderReads.map(\.0)) == ChatFileAccess.folderMethods)
    #expect(fixture.folderReads.allSatisfy { $0.1["cwd"] == "/work" && $0.1["threadId"] == nil && $0.1["query"] == "a" })
    func replies() -> [JSONValue] { fixture.outputs.compactMap { if case .reply(_, let value) = $0 { value } else { nil } } }
    try await eventually { replies().count == 3 }
    #expect(replies().allSatisfy { $0["ok"] == true && $0["result"]?["read"] != nil })
}

/// A file the transcript names opens in the session's pane only when it is inside the worktree.
@MainActor @Test func theTranscriptPageOpensOnlyWorktreeFiles() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("transcript-files-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let worktree = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
    try Data("a".utf8).write(to: worktree.appendingPathComponent("a.swift"))
    try Data("b".utf8).write(to: root.appendingPathComponent("b.txt"))
    let fixture = ChatFixture()
    fixture.cwd = worktree.path
    let chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    for path in ["../b.txt", root.appendingPathComponent("b.txt").path, "/etc/hosts", "a.swift"] {
        page.receive(message: ["kind": "event", "name": "openFile", "payload": ["path": .string(path)]])
    }
    #expect(fixture.opened == [ChatFileAccess.real(worktree.appendingPathComponent("a.swift").path)!])
}

/// Fork Session carries the whole conversation on, so the chat offers it (under its
/// composer) once the agent has answered, and not before.
@MainActor @Test func theChatOffersForkOnceTheAgentHasAnswered() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.fork()
    #expect(!chat.canFork && fixture.forks == 0, "Nothing to carry on yet")
    let question = try JSONDecoder().decode([TranscriptTurn].self, from: Data("""
        [{"id":"u1","role":"user","blocks":[{"type":"text","text":"one"}]}]
        """.utf8))
    fixture.transcript = AgentTranscript(revision: "r1", turns: question, hooks: "installed")
    await chat.refresh()
    chat.fork()
    #expect(!chat.canFork && fixture.forks == 0, "A question alone is not a conversation to fork")
    let answered = try JSONDecoder().decode([TranscriptTurn].self, from: Data("""
        [{"id":"u1","role":"user","blocks":[{"type":"text","text":"one"}]},
         {"id":"a1","role":"assistant","blocks":[{"type":"text","text":"first"}]}]
        """.utf8))
    fixture.transcript = AgentTranscript(revision: "r2", turns: answered, hooks: "installed")
    await chat.refresh()
    #expect(chat.canFork)
    chat.fork()
    #expect(fixture.forks == 1)
    chat.retire()
    chat.fork()
    #expect(fixture.forks == 1, "A retired chat forks nothing")
}

@MainActor @Test func pairedChatRequiresTheLiveGridAndAnEmptyComposer() async {
    let fixture = ChatFixture()
    let chat = fixture.model(remoteDriver: CodexDriver())
    chat.setAgentState(busy: true, idle: false)
    await chat.send("first")
    #expect(fixture.typed.isEmpty)
    fixture.screen = ["› ", "  existing draft"]
    await chat.send("second")
    #expect(fixture.typed.isEmpty)
    fixture.screen = ["› Ask Codex to do anything"]
    fixture.afterText = { fixture.screen = nil }
    await chat.send("third")
    #expect(fixture.typed == ["third"] && fixture.entered.isEmpty)
    chat.retire()
}

@MainActor @Test func rapidTerminalComposerSendsKeepPageOrder() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.appear()
    defer { chat.retire() }
    let page = try #require(chat.page)
    page.receive(message: pageReady)
    let messages = (1...8).map { "message-\($0)" }
    for message in messages { page.receive(message: start(message, message)) }
    try await eventually { fixture.entered.count == messages.count }
    #expect(fixture.entered == messages)
}
