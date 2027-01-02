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
    /// Keys pressed in the terminal other than a message's.
    var keys: [String] = []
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
    /// The session's worktree.
    var cwd = "/work"
    /// Its own: what is left in the box is kept under it for the next time.
    let threadID = "transcript-\(UUID().uuidString)"
    deinit { UserDefaults.standard.removeObject(forKey: "workspace.chatDraft.\(threadID)") }

    /// The terminal's rows. There as the model is made, the app also reads the CLI's lists.
    var screen: [String]?

    static func write(_ text: String, in box: ChatPageComposer) { box.edit(text, cursor: (text as NSString).length, collapsed: true) }

    /// On screen, where there is no chat view to draw it: what it would show is looked at instead.
    func show(_ chat: TranscriptChatModel) {
        chat.appear()
        chat.native?.onFail = {}
    }

    /// Held strongly by what it builds: a send can finish after the test that started it.
    func model(remoteDriver: (any AgentDriver)? = nil, hand: ((String) async throws -> Bool)? = nil) -> TranscriptChatModel {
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
            hand: hand,
            interrupt: { self.interrupts += 1 },
            key: { self.keys.append($0) },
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
            thread: .init(context: ChatPageContext(threadId: threadID, projectId: "p1", cwd: cwd, projectName: "Work"),
                          read: { since, _ in
                              self.threadSinces.append(since)
                              return since == nil ? self.threadEnd ?? self.threadReply : self.threadReply
                          },
                          files: { _, _ in ["entries": [["path": "src/a.swift", "kind": "file"]]] }),
            showTerminal: { self.terminalShown += 1 },
            stage: { _ in self.staged += 1; return "/tmp/My\\ Shot.png" })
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
        // Codex 0.180 has rules about its box, and says two things under it when it is empty.
        let rule = String(repeating: "─", count: 100), foot = ["  gpt-6.3 default · /private/tmp/work", "  ← for agents · ? for shortcuts"]
        #expect(CodexMenu.promptLine([rule, "› Ask Codex to do anything", rule] + foot) == .idle)
        #expect(!CodexMenu.hasDraft([rule, "› Ask Codex to do anything", rule] + foot))
        #expect(CodexMenu.composerText([rule, "› hello", "  there", rule, foot[0]]) == "hello\nthere")
    }

    @Test func onlyTheSyncedDraftCanBeSentOnce() async throws {
        let input = SessionInput()
        input.text = "from phone"
        await #expect(throws: DictationFailure.self) {
            try await input.sendChat("stale") { _ in Issue.record("Stale draft was submitted") }
        }
        let chat = ChatFixture().model()
        var checked: [Bool] = []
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
        #expect(checked == [false, true])
        #expect(input.text.isEmpty && !chat.sending && chat.pendingPrompts == ["from phone"])
    }

    /// A phone that says what the draft was of its own need not bring its last words first, and the Mac's own draft stays.
    @Test func aPhonesMessageGoesWhateverTheDraftHere() async throws {
        let input = SessionInput()
        input.text = "fix the te"
        var sent = 0
        try await input.sendChat("fix the test", was: ["fix the", "fix the te"]) { _ in
            sent += 1
            // Its last edit, which was still on its way.
            input.text = "fix the test"
        }
        #expect(sent == 1 && input.text.isEmpty)
        input.text = "written on the Mac"
        try await input.sendChat("another", was: [""]) { _ in sent += 1 }
        #expect(sent == 2 && input.text == "written on the Mac")
        await #expect(throws: DictationFailure.self) { try await input.sendChat(" ", was: [""]) { _ in Issue.record("Nothing was sent") } }
        // It was here, and has been sent from the Mac since.
        input.text = ""
        await #expect(throws: DictationFailure.self) { try await input.sendChat("run it", was: ["run it"]) { _ in Issue.record("It was sent again") } }
    }

    @Test func aMessageAskedForTwiceIsTypedOnce() async throws {
        let service = DictationService()
        var typed = [String]()
        service.sendChat = { _, text, _, _ in typed.append(text); try await Task.sleep(for: .milliseconds(20)); if text == "bad" { throw PtyError.closed } }
        let target = InputTarget(task: "task", run: "run", mode: .chat)
        let first = DictationService.ChatSend(target: target, text: "one", files: nil, id: UUID(), was: [])
        async let once: Void = service.send(first, client: "phone")
        async let again: Void = service.send(first, client: "phone")
        _ = try await (once, again)
        try await service.send(first, client: "phone")
        #expect(typed == ["one"])
        let bad = DictationService.ChatSend(target: target, text: "bad", files: nil, id: UUID(), was: [])
        for _ in 0..<2 { await #expect(throws: PtyError.self) { try await service.send(bad, client: "phone") } }
        #expect(typed == ["one", "bad"])
    }

    /// The app starts again under a session that goes on: what a phone still has is the draft, not one that was sent.
    @Test func aPhonesDraftOutlivesTheAppHere() async throws {
        let target = InputTarget(task: "task", run: "run", mode: .chat)
        let service = DictationService(), idle = SessionInput()
        service.resolve = { _ in idle }
        #expect(try await service.read(.init(target: target, seen: "long message", wait: 0), client: "phone") == "long message")
        let written = SessionInput(), store = TestDefaults.store("kept-draft")
        store.set("long message", forKey: "draft")
        written.keep(under: "draft", in: store)
        #expect(try written.exchange(.init(target: target, previous: "long message", replacement: "long message more")) == "long message more")
        #expect(store.string(forKey: "draft") == "long message more", "with no box here to keep it")
        // The box here comes back with what it had kept of it.
        #expect(written.reconcile("long message") == "long message more")
        // Once it held one, an empty draft is one that was sent or thrown away.
        written.text = ""
        #expect(try written.exchange(.init(target: target, previous: "long message", replacement: "long message more")) == "")
        written.restore("long message")
        #expect(written.text.isEmpty)
        let sent = SessionInput()
        try await sent.sendChat("hello", was: [""]) { _ in }
        sent.restore("hello")
        #expect(sent.text.isEmpty)
    }

    /// Held far longer than the test may take, so that only the change ends it: the whole suite is too busy for a stopwatch.
    @Test(.timeLimit(.minutes(2))) func theDraftIsToldAsItChanges() async throws {
        let service = DictationService(), input = SessionInput()
        service.resolve = { _ in input }
        let held = Task { await input.changed(from: "", within: .seconds(600)) }
        for _ in 0..<20 { await Task.yield() }
        input.text = "typed here"
        await held.value
        // One that has not seen it is answered at once, and nothing new is waited for only so long.
        var read = InputRequest(target: InputTarget(task: "task", run: "run", mode: .chat), seen: "", wait: 5)
        #expect(try await service.read(read, client: "phone") == "typed here")
        (read.seen, read.wait) = ("typed here", 0)
        #expect(try await service.read(read, client: "phone") == "typed here")
    }

    @Test(arguments: ["look", "", "/review"]) func filesGoWithAPhonesMessage(text: String) async throws {
        let chat = ChatFixture().model(), file = ChatAttachment(path: "/a.jpg", name: "a.jpg")
        var checked: [Bool] = []
        try await TranscriptChatModel.sendShared(text, files: [file], in: chat, submit: "\t") { _, files, key, check in
            #expect(files == [file] && key == "\t")
            for _ in 0..<3 { try await check() }
        } check: { checked.append($0) }
        #expect(checked == [false, true, true] && chat.pendingPrompts == [TranscriptChatModel.shown(text, with: [file])])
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
                } check: { typed in if typed { throw PtyError.inputBusy } }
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
    #expect(chat.pendingPrompts == ["and the tests", "then the docs"] && chat.sendingPrompts == chat.pendingPrompts)
    fixture.transcript = AgentTranscript(revision: "r1", turns: [prompt("and the tests", at: Date())], hooks: "absent")
    await chat.refresh()
    #expect(chat.pendingPrompts == ["then the docs"], "The CLI still has the other in its queue")
}

/// A command the CLI answers by itself is in no transcript: its bubble goes with the CLI at its prompt.
@MainActor @Test func aCommandTheTranscriptNeverHasDoesNotStayAsSent() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    chat.setAgentState(busy: false, idle: true)
    fixture.show(chat)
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
    #expect(after.returned?.files == [shot, other])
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
    // At work on it: one back at its prompt lets go of the bubble after three seconds, which a busy Mac may take to get here.
    chat.setAgentState(busy: true, idle: false)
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

// Mid-turn a message goes to the CLI's own queue (Codex's Tab), and one sent to steer (⌘Return) into the turn at once,
// but for a command, which Codex refuses mid-turn. At its prompt each is entered.
@MainActor @Test func aMessageSentMidTurnGoesToTheCLIsOwnQueue() async {
    let fixture = ChatFixture()
    fixture.queuesMidTurn = true
    fixture.queueKey = "\t"
    let chat = fixture.model()
    await chat.refresh()
    chat.setAgentState(busy: true, idle: false)
    await chat.send("/compact")
    await chat.send("and the tests")
    await chat.send("/Users/me/a.swift fails")
    chat.setAgentState(busy: false, idle: true)
    await chat.send("/compact")
    // Mid-turn a message goes into the turn (Return), a command to the CLI's queue (Codex's Tab); a path is words.
    #expect(fixture.entered == ["/compact", "and the tests", "/Users/me/a.swift fails", "/compact"])
    #expect(fixture.submitted == ["\t", "\r", "\r", "\r"])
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
            fixture.show(chat)
            try? await eventually { fixture.watcher != nil }
            fixture.watcher?.show(AgentPermissionPrompt(id: "p1", details: .init(tool: "Bash", detail: "rm -rf build", reason: "")))
        }
        await chat.send("and the tests")
        #expect(fixture.typed.isEmpty && (chat.native?.box.text ?? chat.returned?.text) == "and the tests" && chat.pendingPrompts.isEmpty, "\(known)")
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
    fixture.show(chat)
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
    fixture.show(chat)
    chat.setAgentState(busy: false, idle: true)
    await chat.refresh()
    #expect(fixture.typed.isEmpty && fixture.watched.isEmpty && chat.native == nil && !chat.loaded)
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
        #expect(fixture.typed.isEmpty && chat.sendingPrompts == ["hello"], "Shown as sent as it starts")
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

/// A message the terminal was not given goes back into the box.
@MainActor @Test func aMessageNotGivenToTheTerminalGoesBackIntoTheBox() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.screen = question
    fixture.show(chat)
    defer { chat.retire() }
    let box = try #require(chat.native?.box)
    ChatFixture.write("first", in: box)
    box.act()
    try await eventually { chat.error != nil && box.text == "first" && !chat.hasUnsent }
    #expect(fixture.typed.isEmpty)
    fixture.screen = nil
    box.act()
    try await eventually { fixture.entered == ["first"] && box.text.isEmpty }
}

/// Stop is the terminal's Escape, and only while the agent works: at its prompt Escape does other things.
@MainActor @Test func stopInterruptsTheTerminalsTurn() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.show(chat)
    defer { chat.retire() }
    let box = try #require(chat.native?.box)
    chat.setAgentState(busy: false, idle: true)
    #expect(box.action?.kind == .send)
    chat.setAgentState(busy: true, idle: false)
    try await eventually { box.action?.kind == .stop }
    box.act()
    try await eventually { fixture.interrupts == 1 }
}

/// Escape in an empty box stops the agent, as in the CLIs; with something written it is the text's. Shift-Tab is the CLI's
/// own next mode, pressed in the terminal, but never into a question there.
@MainActor @Test func escapeStopsAndShiftTabIsTheCLIsNextMode() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.show(chat)
    defer { chat.retire() }
    let box = try #require(chat.native?.box)
    chat.setAgentState(busy: true, idle: false)
    try await eventually { box.action?.kind == .stop }
    ChatFixture.write("not yet", in: box)
    box.press("Escape")
    try await Task.sleep(for: .milliseconds(100))
    #expect(fixture.interrupts == 0)
    ChatFixture.write("", in: box)
    box.press("Escape")
    try await eventually { fixture.interrupts == 1 }
    // A prompt no hook told of is on the screen: Shift-Tab would pick in it.
    fixture.screen = ["  Select a review preset", "", "› 1. Review a commit", "  2. Custom review instructions", "", "  enter select · esc back"]
    box.press("BackTab")
    try await eventually { chat.error?.contains("is asking something") == true }
    #expect(fixture.keys.isEmpty)
    fixture.screen = ["› Ask Codex to do anything", "  ? for shortcuts"]
    box.press("BackTab")
    try await eventually { fixture.keys == ["\u{1b}[Z"] }
    chat.setAgentState(busy: true, idle: false, asking: true)
    box.press("BackTab")
    try await eventually { chat.error?.contains("is asking something") == true }
    #expect(fixture.keys.count == 1)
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
    #expect(fixture.typed.isEmpty && chat.sendingPrompts == ["/review"])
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
    fixture.show(chat)
    defer { chat.retire() }
    // Looked at as it is typed: a while after, a command its agent is done with goes by itself.
    var bubbles: [String] = []
    fixture.afterText = { [weak chat] in bubbles = chat?.sendingPrompts ?? [] }
    await chat.send("/review")
    #expect(fixture.typed == ["/review"] && bubbles == ["/review"])
    fixture.screen = ["  Select a review preset", "", "› 1. Review a commit", "  2. Custom review instructions", "", "  enter select · esc back"]
    // Before the chat has looked again: it looks as it is about to type.
    await chat.send("next")
    try await eventually { chat.native?.box.text == "next" }
    #expect(fixture.typed == ["/review"])
    try await eventually { chat.pendingPrompts.isEmpty && chat.menus?.menu?.choices.count == 2 }
}

/// Stop with a message waiting for the agent to start: it comes back to the box, never typed.
@MainActor @Test func stopGivesAMessageNotYetTypedBack() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.show(chat)
    defer { chat.retire() }
    chat.setAgentState(busy: false, idle: false, startedAt: Date())
    let sending = Task { await chat.send("next") }
    try await eventually { chat.sending && chat.native?.box.action?.kind == .stop }
    chat.native?.box.act()
    await sending.value
    try await eventually { chat.native?.box.text == "next" }
    #expect(fixture.typed.isEmpty && chat.error == nil)
}

/// Stop as a message is being typed: it comes back, and nothing says the agent asked something.
@MainActor @Test func stopAsAMessageIsTypedGivesItBackAndSaysSo() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.show(chat)
    defer { chat.retire() }
    chat.setAgentState(busy: true, idle: false)
    fixture.queuesMidTurn = true
    await chat.refresh()
    fixture.afterText = {
        chat.native?.box.act()
        // The Stop is heard between the text and the key that sends it.
        for _ in 0..<500 where !chat.stopTyping { try? await Task.sleep(for: .milliseconds(10)) }
        chat.setAgentState(busy: true, idle: false, asking: true)
    }
    await chat.send("half typed")
    try await eventually { fixture.interrupts == 1 }
    try await eventually { chat.native?.box.text == "half typed" }
    #expect(fixture.entered.isEmpty)
    #expect(chat.error?.contains("Stopped before this message was sent") == true)
}

/// A message sent right behind one that is stopped is stopped with it, however far the first had come.
@MainActor @Test func whatStopsAMessageStopsTheOneBehindIt() async throws {
    for typed in [false, true] {
        let fixture = ChatFixture(), chat = fixture.model()
        fixture.show(chat)
        defer { chat.retire() }
        if typed {
            chat.setAgentState(busy: true, idle: false)
            fixture.afterText = { for _ in 0..<500 where !chat.stopTyping { try? await Task.sleep(for: .milliseconds(10)) } }
        } else { chat.setAgentState(busy: false, idle: false, startedAt: Date()) }
        let first = Task { await chat.send("first") }
        try await eventually { chat.sending && (!typed || fixture.typed == ["first"]) }
        let second = Task { await chat.send("second") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(chat.native?.box.action?.kind == .stop)
        chat.native?.box.act()
        await first.value; await second.value
        #expect(fixture.entered.isEmpty && fixture.typed == (typed ? ["first"] : []))
        try await eventually { chat.native?.box.text == "first\nsecond" }
        #expect((chat.error != nil) == typed)
    }
}

/// After a relaunch the app only guesses that a question may be up: a list on the screen is shown all the same.
@MainActor @Test func aListIsShownWhileAQuestionIsOnlyGuessed() async throws {
    let fixture = ChatFixture()
    fixture.screen = ["  Select a review preset", "", "› 1. Review a commit", "  2. Custom review instructions", "", "  enter select · esc back"]
    let chat = fixture.model()
    chat.setAgentState(busy: false, idle: false, asking: true)
    fixture.show(chat)
    defer { chat.retire() }
    try await eventually { chat.menus?.menu?.choices.count == 2 }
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

/// The thread is shown again only once it moved on: a read that comes back with the same sequence, or with none (unchanged
/// since), shows nothing.
@MainActor @Test func theConversationIsShownAgainOnlyWhenItMovesOn() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.show(chat)
    chat.disappear()
    defer { chat.retire() }
    let native = try #require(chat.native)
    await chat.refresh()
    try await eventually { native.read == 1 }
    #expect(fixture.threadSinces.first == .some(nil), "the first read is a whole one")
    #expect(native.snapshot.json.contains(#""snapshotSequence":5"#))

    await chat.refresh()
    #expect(fixture.threadSinces.last == "t1")
    fixture.threadReply = ["revision": "t2", "snapshot": ["snapshotSequence": 9, "thread": ["id": "transcript-s1"]]]
    await chat.refresh()
    try await eventually { native.read == 2 }
    #expect(native.snapshot.json.contains(#""snapshotSequence":9"#), "The same sequence again was not shown")

    // A backend that can tell answers an unchanged thread with its revision alone.
    fixture.threadReply = ["revision": "t2"]
    await chat.refresh()
    fixture.threadReply = ["revision": "t1", "snapshot": ["snapshotSequence": 7, "thread": ["id": "transcript-s1"]]]
    await chat.refresh()
    try await Task.sleep(for: .milliseconds(50))
    #expect(native.read == 2, "Nothing unchanged or older is shown")
    #expect(fixture.threadSinces.last == "t2")
}

/// A long conversation opens at its end, and what came before follows with the next read.
@MainActor @Test func aLongConversationOpensAtItsEndAndTheRestFollows() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.threadEnd = ["revision": "end-t1", "partial": true, "snapshot": ["snapshotSequence": 4, "thread": ["id": "transcript-s1"]]]
    fixture.show(chat)
    defer { chat.retire() }
    let native = try #require(chat.native)
    try await eventually { native.read == 2 }
    #expect(fixture.threadSinces.prefix(2) == [nil, "end-t1"])
    #expect(native.snapshot.json.contains(#""snapshotSequence":5"#))
    chat.disappear()
    await chat.refresh()
    try await Task.sleep(for: .milliseconds(50))
    #expect(native.read == 2, "The whole of it is given once")
}

/// The agent's questions are answered by each question's id, and Cancel declines them as Esc does in the terminal.
@MainActor @Test func questionsAreAnsweredAndCancelDeclines() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.show(chat)
    defer { chat.retire() }
    try await eventually { fixture.watcher != nil }
    let two = AgentPrompt(kind: "question", choices: [.init(id: "answer", role: "allow"), .init(id: "deny", role: "deny")],
                          questions: [.init(id: "q-0", header: "A", question: "A?", options: [], multiSelect: false),
                                      .init(id: "q-1", header: "B", question: "B?", options: [], multiSelect: false)])
    let asked = { (id: String) in AgentPermissionPrompt(id: id, details: .init(tool: "AskUserQuestion", detail: "", reason: "", prompt: two)) }
    let both = ["q-0": ["Trigger word"], "q-1": ["Yes"]]
    fixture.watcher?.show(asked("q1"))
    try await chat.reply(to: asked("q1"), answers: both)
    fixture.watcher?.show(asked("q2"))
    try await chat.reply(to: asked("q2"), answers: [:])
    #expect(fixture.replies[0].0 == "q1" && fixture.replies[0].1 == AgentPromptReply(choice: "answer", answers: both))
    #expect(fixture.replies[1].0 == "q2" && fixture.replies[1].1 == AgentPromptReply(choice: "deny"))
    #expect(fixture.answers.isEmpty, "a question is not an approval")

    // Some questions answered and some not: refused, so the panel stays to finish.
    fixture.watcher?.show(asked("q3"))
    try await chat.reply(to: asked("q3"), answers: ["q-0": ["Yes"]])
    #expect(fixture.replies.count == 2 && chat.permission?.id == "q3" && chat.error != nil)

    // Answers for an approval would go back to the terminal unseen: refused.
    let approval = AgentPermissionPrompt(id: "p9", details: .init(tool: "Bash", detail: "ls", reason: ""))
    fixture.watcher?.show(approval)
    try await chat.reply(to: approval, answers: ["q-0": ["Yes"]])
    #expect(fixture.replies.count == 2)
}

/// An approval is answered through the permission route; one too long to have been shown whole goes to the terminal
/// instead. A plan is shown whole.
@MainActor @Test func approvalsAreAnsweredThroughThePermissionRoute() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.show(chat)
    defer { chat.retire() }
    try await eventually { fixture.watcher != nil && !fixture.threadSinces.isEmpty }
    let reads = fixture.threadSinces.count
    for (id, decision) in [("p1", "accept"), ("p2", "decline"), ("p4", "acceptForSession")] {
        try await chat.decide(AgentPermissionPrompt(id: id, details: .init(tool: "Bash", detail: "ls", reason: "")), decision)
    }
    #expect(fixture.answers.map { "\($0.0)=\($0.1)" } == ["p1=allow", "p2=deny", "p4=allow-lasting"])
    #expect(fixture.threadSinces.count > reads, "An answer reads the thread again")

    let long = AgentPermissionPrompt(id: "p5", details: .init(tool: "Bash", detail: "x", reason: "", truncated: true))
    fixture.watcher?.show(long)
    try await chat.decide(long, "accept")
    #expect(fixture.answers.last! == ("p5", "pass") && fixture.terminalShown == 1 && chat.permission == nil)

    let plan = AgentPrompt(kind: "plan", choices: [.init(id: "allow-edits", role: "allow"), .init(id: "allow", role: "allow"),
                                                   .init(id: "deny", role: "deny")], plan: "1. Do it")
    let asked = AgentPermissionPrompt(id: "p6", details: .init(tool: "ExitPlanMode", detail: "", reason: "", prompt: plan))
    fixture.watcher?.show(asked)
    try await chat.decide(asked, "accept")
    #expect(fixture.answers.last! == ("p6", "allow") && fixture.terminalShown == 1 && chat.permission == nil)
}

/// Claude suggests something in grey at an empty prompt, which reads here as a draft. The Mac it is on knows better, and types the message.
@MainActor @Test func aPairedMacsMessageIsTypedByThatMacWhateverItsPromptLooksLikeHere() async {
    let rule = String(repeating: "─", count: 60), fixture = ChatFixture()
    fixture.screen = ["", rule, "❯ now run the tests", rule, "  ⏵⏵ auto mode on (shift+tab to cycle)"]
    var handed: [String] = [], refused = false
    let chat = fixture.model(remoteDriver: ClaudeDriver()) { text in
        if refused { throw BackendError.operation("Claude is asking something in the terminal.") }
        handed.append(text)
        return true
    }
    defer { chat.retire() }
    await chat.send("one")
    #expect(handed == ["one"] && fixture.typed.isEmpty && chat.error == nil && chat.returned == nil)
    // What that Mac says against it is told, with the message back in the box.
    refused = true
    await chat.send("two")
    #expect(handed == ["one"] && fixture.typed.isEmpty)
    #expect(chat.returned?.text == "two" && chat.error == "Claude is asking something in the terminal.")

    // One with an older Cascade takes none: it is typed from here, and only at a prompt that looks empty.
    let older = fixture.model(remoteDriver: ClaudeDriver()) { _ in false }
    defer { older.retire() }
    fixture.screen = ["", rule, "❯ ", rule, "  ⏵⏵ auto mode on (shift+tab to cycle)"]
    await older.send("three")
    #expect(fixture.entered == ["three"] && older.error == nil)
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

@MainActor @Test func messagesSentRapidlyKeepTheirOrder() async throws {
    let fixture = ChatFixture(), chat = fixture.model()
    fixture.show(chat)
    defer { chat.retire() }
    let box = try #require(chat.native?.box)
    let messages = (1...8).map { "message-\($0)" }
    for message in messages { ChatFixture.write(message, in: box); box.act() }
    try await eventually { fixture.entered.count == messages.count }
    #expect(fixture.entered == messages, "\(fixture.entered)")
}

/// A session's chat off the screen reads nothing until it is shown again, and keeps watching for an approval meanwhile.
@MainActor @Test func aRestingChatReadsNothingUntilItIsShownAgain() async throws {
    let fixture = ChatFixture()
    let chat = fixture.model()
    defer { chat.retire() }
    fixture.show(chat)
    try await eventually { !fixture.threadSinces.isEmpty }
    chat.rest()
    let reads = fixture.threadSinces.count
    try await Task.sleep(for: .milliseconds(2500))
    #expect(fixture.threadSinces.count == reads, "no read while resting")
    #expect(fixture.unwatched.isEmpty, "an approval waiting is still watched for")
    #expect(chat.native != nil, "drawn still, for coming back at once")
    fixture.show(chat)
    try await eventually { fixture.threadSinces.count > reads }
    #expect(fixture.threadSinces.count > reads)
}

/// Past the last twelve left, a resting chat lets its drawn conversation go, and draws it again when shown.
@MainActor @Test func onlyTheLastChatsLeftStayDrawn() async throws {
    let fixtures = (0...DrawnChats.most).map { _ in ChatFixture() }
    let chats = fixtures.map { $0.model() }
    // A list of its own: the app's is shared with the tests beside it.
    let drawn = DrawnChats()
    chats.forEach { $0.drawn = drawn }
    defer { chats.forEach { $0.retire() } }
    for (fixture, chat) in zip(fixtures, chats) {
        fixture.show(chat)
        chat.rest()
    }
    #expect(chats.first?.native == nil, "the one left longest ago")
    #expect(chats.dropFirst().allSatisfy { $0.native != nil })
    let whole = fixtures[0].threadSinces.filter { $0 == nil }.count
    fixtures[0].show(chats[0])
    #expect(chats[0].native != nil)
    try await eventually { fixtures[0].threadSinces.filter { $0 == nil }.count > whole }
}
