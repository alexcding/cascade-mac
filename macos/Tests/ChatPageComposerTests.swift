import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers

/// The message box as its page would drive it: what it is told, and what it says back.
@MainActor private final class Box {
    let composer: ChatPageComposer
    var said: [[String: JSONValue]] = []
    var added: [ChatPageFiles] = []

    init(dictation: ComposerDictation? = nil) {
        composer = ChatPageComposer(dictation: dictation)
        composer.tell = { [unowned self] in said.append($0) }
        composer.add = { [unowned self] in added.append($0) }
    }
    /// The page's text, answering the edit numbered `seq`.
    func text(_ value: String, seq: Int, cursor: Int? = nil) {
        composer.receive(["text": ["value": .string(value), "cursor": .number(Double(cursor ?? (value as NSString).length)), "seq": .number(Double(seq))]])
    }
    var seq: Int { said.last { $0["type"] == "edit" }?["seq"]?.number.map { Int($0) } ?? 0 }
    var types: [String] { said.compactMap { $0["type"]?.string } }
}

/// The box's field in a window of its own.
@MainActor private final class Field {
    let box: Box
    let view = ComposerScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
    let coordinator: ChatPageComposerField.Coordinator
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
    var text: ComposerTextView { view.textView }

    init(_ value: String = "", dictation: ComposerDictation? = nil) {
        box = Box(dictation: dictation)
        coordinator = .init(box.composer)
        view.textView.delegate = coordinator
        view.textView.composer = coordinator
        coordinator.textView = view.textView
        box.composer.field = view.textView
        window.isReleasedWhenClosed = false
        window.contentView = view
        box.text(value, seq: 0)
        sync()
        box.said = []
    }
    func sync() { coordinator.show(box.composer.text, caret: box.composer.caret) }
    func press(_ selector: Selector) { text.doCommand(by: selector) }
}

@MainActor @Test func theBoxDrawsWhatThePageSaysOfItPartByPart() throws {
    let box = Box(), composer = box.composer
    #expect(!composer.told && !composer.editable)
    box.text("half a thought", seq: 0)
    composer.receive(["placeholder": "Ask anything", "disabled": false, "takesFiles": true,
                      "action": ["kind": "stop", "enabled": true, "busy": false, "label": "Stop"],
                      "permission": ["label": "Full access", "help": "h", "fullAccess": true,
                                     "rows": [["id": "full-access", "label": "Full access", "detail": "d", "selected": true]]],
                      "context": ["percent": 40, "label": "Context window 40%", "title": "Context", "lines": ["40%"]]])
    #expect(composer.editable && composer.text == "half a thought" && composer.placeholder == "Ask anything")
    #expect(composer.action?.kind == .stop && composer.permission?.rows.count == 1 && composer.meter?.percent == 40)
    composer.receive(["action": nil, "disabled": true])
    #expect(composer.action == nil && !composer.editable && composer.permission != nil, "Parts left out stay")
    composer.act()
    #expect(box.said.isEmpty, "No button, nothing pressed")
    composer.receive(.null)
    #expect(!composer.told && composer.text.isEmpty && composer.permission == nil)
}

@MainActor @Test func whatIsWrittenIsKeptAndThePagesOwnTextIsTakenInAnswerToIt() {
    let box = Box(), composer = box.composer
    box.text("", seq: 0)
    composer.edit("/re", cursor: 3, collapsed: true)
    composer.edit("/re", cursor: 3, collapsed: true)
    #expect(box.types == ["edit"], "Said once")
    composer.edit("/rev", cursor: 4, collapsed: true)
    box.text("/re", seq: 1)
    #expect(composer.text == "/rev", "The page's echo of an older edit is not news")
    box.text("/review ", seq: 2)
    #expect(composer.text == "/review " && composer.caret == 8, "A command it put in is")
}

/// Return sends, and the next message is begun before the page has said the first one went.
@MainActor @Test func aMessageBegunAsTheLastOneGoesKeepsOnlyItsOwnText() {
    let box = Box(), composer = box.composer
    box.text("", seq: 0)
    composer.edit("first", cursor: 5, collapsed: true)
    composer.edit("firstn", cursor: 6, collapsed: true)
    box.text("", seq: 1)
    #expect(composer.text == "n")
    #expect(box.said.last?["text"] == "n" && box.seq == 3, "And the page is told")
}

@MainActor @Test func aFieldsKeysGoToThePageWhereItHasAMeaningForThem() {
    let field = Field("one\ntwo")
    let box = field.box
    // On the last of two lines Up is the text's own; on the first it is the page's.
    field.press(#selector(NSResponder.moveUp(_:)))
    #expect(!box.types.contains("key"))
    field.press(#selector(NSResponder.moveUp(_:)))
    #expect(box.said.last?["key"] == "ArrowUp")
    // Which had no use for it: the caret goes to the start, as in any text.
    field.coordinator.perform("ArrowUp")
    #expect(field.text.selectedRange().location == 0)
    field.press(#selector(NSResponder.insertNewline(_:)))
    #expect(box.said.last?["key"] == "Enter" && field.text.string == "one\ntwo")
    field.press(#selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)))
    #expect(field.text.string == "\none\ntwo", "Option-Return is a line")
    #expect(box.said.last?["text"] == "\none\ntwo")
}

@MainActor @Test func theMenusKeysAreThePages() {
    let field = Field("/")
    field.box.composer.receive(["menu": ["groups": [["id": "g", "label": nil, "rows": [["id": "a", "kind": "slash-command", "title": "Compact"]]]],
                                         "activeId": "a", "status": nil, "footer": nil]])
    let keys: [(Selector, String)] = [(#selector(NSResponder.moveDown(_:)), "ArrowDown"), (#selector(NSResponder.insertTab(_:)), "Tab"),
                                      (#selector(NSResponder.insertNewline(_:)), "Enter")]
    for (selector, key) in keys {
        field.press(selector)
        #expect(field.box.said.last?["key"]?.string == key)
    }
    field.press(#selector(NSResponder.cancelOperation(_:)))
    #expect(field.box.types.last == "closeMenu")
    #expect(field.text.string == "/")
}

@MainActor @Test func thePagesTextGoesInTheFieldAndIsNoEditOfThePersons() {
    let field = Field("@re")
    field.text.insertText("a", replacementRange: field.text.selectedRange())
    #expect(field.box.said.last?["text"] == "@rea" && field.box.said.last?["cursor"] == 4)
    let edits = field.box.said.count
    field.box.text("@README.md then", seq: field.box.seq, cursor: 11)
    field.sync()
    #expect(field.text.string == "@README.md then" && field.text.selectedRange().location == 11)
    #expect(field.box.said.count == edits)
}

@MainActor @Test func aPictureOrALongTextPastedGoesBesideTheMessage() throws {
    let box = Box(), composer = box.composer
    box.text("", seq: 0)
    composer.receive(["takesFiles": true, "collapsesPaste": ["lines": 3, "characters": 100]])
    let board = NSPasteboard(name: .init("composer-test-\(UUID().uuidString)"))
    defer { board.releaseGlobally() }
    let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    board.clearContents()
    board.setData(try #require(rep.tiffRepresentation), forType: .tiff)
    #expect(composer.addFiles(from: board))
    #expect(box.added.first?.images.first?.mimeType == "image/png", "Sent as an image the agents take")

    board.clearContents()
    board.setString("a\nb\nc\nd", forType: .string)
    #expect(!composer.addFiles(from: board) && composer.addLongText(from: board))
    #expect(box.said.last?["type"] == "paste")
    board.clearContents()
    board.setString("short", forType: .string)
    #expect(!composer.addLongText(from: board))
    composer.receive(["takesFiles": false])
    board.clearContents()
    board.setData(try #require(rep.tiffRepresentation), forType: .tiff)
    #expect(!composer.addFiles(from: board), "Not while the agent waits for an answer")
}

/// Through the page's model: only its own chat's box, and nothing once the chat has left the page.
@MainActor @Test func aPagesBoxIsItsOwnChats() async throws {
    var pushed: [JSONValue] = []
    let page = ChatPageModel(context: ChatPageContext(threadId: "t1", projectId: "p", cwd: "/tmp", projectName: "P"),
                             backend: TranscriptPageBackend(read: { .null }, respond: { _, _ in .null }), output: {
        if case .push("composer", let note) = $0 { pushed.append(note) }
    })
    func say(_ name: String, _ payload: JSONValue) { page.receive(message: ["kind": "event", "name": .string(name), "payload": payload]) }
    say("ready", [:])
    say("composer", ["threadId": "other", "state": ["placeholder": "no"]])
    #expect(page.composer.placeholder.isEmpty)
    say("composer", ["threadId": "t1", "state": ["placeholder": "yes", "text": ["value": "", "cursor": 0, "seq": 0]]])
    #expect(page.composer.placeholder == "yes")
    page.composer.edit("hi", cursor: 2, collapsed: true)
    #expect(pushed.last?["threadId"] == "t1" && pushed.last?["text"] == "hi")
    say("composerModelPanel", ["threadId": "t1"])
    #expect(page.composer.choosingModel)
    page.retire()
    #expect(!page.composer.told)
    page.composer.closeMenu()
    #expect(pushed.count == 1)
}

@Test func aSubagentsThreadHasNoBox() {
    var context = ChatPageContext(threadId: "t", projectId: "p", cwd: "/", projectName: "P")
    #expect(context.hasComposer)
    context.readOnly = true
    #expect(!context.hasComposer)
    context.terminal = .init()
    #expect(context.hasComposer)
}

/// A dictation whose sound and words a test gives it. Each piece of sound is answered with `heard`, and the
/// recording with `transcript`.
@MainActor private final class Dictated: DictationMicrophone {
    private var stream = AsyncThrowingStream<Data, Error>.makeStream()
    private(set) var actions: [DictationFrame.Action] = []
    var heard = "", transcript = ""
    /// What the recording ends with instead of a transcript.
    var failure: DictationFailure?
    lazy var dictation = ComposerDictation(capture: DictationCapture(microphone: self)) { [unowned self] frame in
        actions.append(frame.action)
        if frame.action == .finish, let failure { throw failure }
        return frame.action == .finish ? transcript : heard
    }

    func permission() async -> Bool { true }
    func start() throws -> AsyncThrowingStream<Data, Error> {
        stream = AsyncThrowingStream<Data, Error>.makeStream()
        return stream.stream
    }
    func stop() { stream.continuation.finish() }
    func sound() {
        let samples = (0..<3200).map { Int16(12_000 * sin(Double($0) * 0.12)) }
        stream.continuation.yield(samples.withUnsafeBytes { Data($0) })
    }

    func begin(in field: any DictationField) async throws {
        dictation.start(in: field)
        try await wait { self.dictation.capture.phase == .listening }
    }
    /// Says a piece, which the recogniser now hears all of it as `words`.
    func say(_ words: String) async throws {
        heard = words
        let count = actions.count
        sound()
        try await wait { self.actions.count > count }
        // The reply is taken up on the main actor's next turns.
        for _ in 0..<10 { await Task.yield() }
    }
    func wait(_ ready: () -> Bool) async throws {
        for _ in 0..<400 where !ready() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }
}

/// One at a time: the microphone is one dictation's, and another begun ends it.
@MainActor @Suite(.serialized) struct DictationInTheMessageTests {
    @Test func dictationIsWrittenInTheMessageAsItIsSaid() async throws {
        let mic = Dictated(), box = Box(dictation: mic.dictation), composer = box.composer
        box.text("Check tests", seq: 0, cursor: 6)
        try await mic.begin(in: composer)
        try await mic.say("the")
        #expect(composer.text == "Check the tests" && composer.caret == 9)
        try await mic.say("the new")
        #expect(composer.text == "Check the new tests" && composer.caret == 13)
        #expect(mic.dictation.capture.wave.bars.count == 8)
        #expect(mic.dictation.capture.wave.bars.allSatisfy { $0 > 0.5 })
        mic.transcript = "the newest"
        mic.dictation.finish()
        try await mic.wait { !mic.dictation.active }
        #expect(composer.text == "Check the newest tests")
        #expect(Set(box.types) == ["edit"], "Kept, not sent")
    }

    @Test func cancellingADictationTakesItsWordsBack() async throws {
        let mic = Dictated(), box = Box(dictation: mic.dictation), composer = box.composer
        box.text("Check tests", seq: 0, cursor: 6)
        try await mic.begin(in: composer)
        try await mic.say("the new")
        mic.dictation.cancel()
        #expect(composer.text == "Check tests" && !mic.dictation.active)
    }

    @Test func correctionsAndWordsWrittenAroundADictationStay() async throws {
        let mic = Dictated(), box = Box(dictation: mic.dictation), composer = box.composer
        box.text("Please", seq: 0)
        try await mic.begin(in: composer)
        try await mic.say("check the text")
        composer.edit("Please check the tests", cursor: 22, collapsed: true)
        try await mic.say("check the text again")
        #expect(composer.text == "Please check the tests again")
        // Before the words: theirs, and the caret stays where they write.
        composer.edit("Now please check the tests again", cursor: 3, collapsed: true)
        mic.transcript = "check the text again now"
        mic.dictation.finish()
        try await mic.wait { !mic.dictation.active }
        #expect(composer.text == "Now please check the tests again now")
        #expect(composer.caret == 3)
    }

    /// What the person writes beside the words is never taken back with them, in a script with spaces or not.
    @Test(arguments: [("hello", " and a paragraph\nof my own"), ("hello", "\nnext line"), ("你好", "这是我自己写的"), ("hello", " @a.md ")])
    func cancellingLeavesWhatWasWrittenBesideTheWords(words: String, own: String) async throws {
        let mic = Dictated(), box = Box(dictation: mic.dictation), composer = box.composer
        box.text("", seq: 0)
        try await mic.begin(in: composer)
        try await mic.say(words)
        composer.edit(words + own, cursor: (words + own).utf16.count, collapsed: true)
        mic.dictation.cancel()
        #expect(composer.text == own)

        // Before them, and on both sides at once.
        box.text("", seq: box.seq)
        try await mic.begin(in: composer)
        try await mic.say(words)
        composer.edit(own + words, cursor: own.utf16.count, collapsed: true)
        try await mic.say(words + " more")
        #expect(composer.text.hasPrefix(own) && composer.text.hasSuffix(words + " more"))
        composer.edit("A " + composer.text + " B", cursor: 0, collapsed: true)
        mic.dictation.cancel()
        #expect(composer.text.hasPrefix("A " + own) && composer.text.hasSuffix(" B") && !composer.text.contains(words))
    }

    @Test func aLetterTypedOntoTheLastWordCorrectsItAndTheRestIsThePersons() async throws {
        let mic = Dictated(), box = Box(dictation: mic.dictation), composer = box.composer
        box.text("", seq: 0)
        try await mic.begin(in: composer)
        try await mic.say("run the test")
        composer.edit("run the tests", cursor: 13, collapsed: true)
        try await mic.say("run the test again")
        #expect(composer.text == "run the tests again")
        composer.edit("run the tests again\n\nThen stop.", cursor: 31, collapsed: true)
        mic.transcript = "Run the test again now"
        mic.dictation.finish()
        try await mic.wait { !mic.dictation.active }
        #expect(composer.text.hasSuffix("again now\n\nThen stop."), "\(composer.text)")
    }

    /// Words picked out to be typed over stay picked out while more is said.
    @Test func aSelectionHoldsTheWordsStill() async throws {
        let mic = Dictated(), field = Field(dictation: mic.dictation), box = field.box
        try await mic.begin(in: box.composer)
        try await mic.say("check the text")
        field.sync()
        field.text.setSelectedRange(NSRange(location: 10, length: 4))
        try await mic.say("check the text again")
        field.sync()
        #expect(field.text.string == "check the text" && field.text.selectedRange() == NSRange(location: 10, length: 4))
        field.text.insertText("tests", replacementRange: field.text.selectedRange())
        try await mic.say("check the text again")
        field.sync()
        #expect(field.text.string == "check the tests again")
        mic.dictation.cancel()
    }

    /// The microphone was on and nothing was said: Return was for what was typed.
    @Test func returnSendsATypedMessageWhenNothingWasSaid() async throws {
        let mic = Dictated(), field = Field(dictation: mic.dictation), box = field.box
        mic.failure = .silence
        try await mic.begin(in: box.composer)
        field.text.insertText("typed", replacementRange: field.text.selectedRange())
        field.press(#selector(NSResponder.insertNewline(_:)))
        try await mic.wait { !mic.dictation.active }
        #expect(box.types.last == "send" && box.composer.text == "typed" && mic.dictation.failure == nil)

        // Kept rather than sent, or with nothing typed, it says that nothing was heard.
        let seq = box.seq
        box.said = []
        try await mic.begin(in: box.composer)
        mic.dictation.finish()
        try await mic.wait { !mic.dictation.active }
        #expect(!box.types.contains("send") && mic.dictation.failure != nil)
        box.text("", seq: seq)
        #expect(box.composer.text.isEmpty)
        try await mic.begin(in: box.composer)
        mic.dictation.finish(send: true)
        try await mic.wait { !mic.dictation.active }
        #expect(!box.types.contains("send") && mic.dictation.failure != nil)
    }

    /// The recording failed and its live words are being kept for a look: Send pressed then sends nothing.
    @Test func aLateSendDoesNotSendWhatAFailedRecordingLeft() async throws {
        let mic = Dictated(), capture = DictationCapture(microphone: mic)
        var kept: [String] = []
        capture.start(exchange: { frame in
            if frame.action == .finish { throw DictationFailure("offline") }
            return frame.action == .audio ? "live words" : ""
        }) { words in
            capture.finish(send: true)
            kept.append(words)
            #expect(!capture.shouldSend && !capture.sendable)
        }
        try await mic.wait { capture.phase == .listening }
        mic.sound()
        try await mic.wait { capture.preview == "live words" }
        capture.finish()
        try await mic.wait { !capture.active }
        #expect(kept == ["live words"] && capture.failure == "offline")
    }

    /// The draft a dictation was begun in is gone: a question the agent asks takes the box, or another chat does.
    @Test func aDictationEndsWithItsDraft() async throws {
        let mic = Dictated(), box = Box(dictation: mic.dictation), composer = box.composer
        box.text("ordinary draft", seq: 0)
        try await mic.begin(in: composer)
        try await mic.say("more")
        composer.receive(["inputContext": "request-1/question-1", "disabled": false])
        box.text("", seq: 0)
        #expect(composer.editable && !composer.sharingDraft)
        #expect(!mic.dictation.active && composer.text.isEmpty)
        try await mic.begin(in: composer)
        try await mic.say("answer")
        #expect(composer.text == "answer")
        composer.reset()
        box.text("different chat", seq: 0)
        try await Task.sleep(for: .milliseconds(50))
        #expect(!mic.dictation.active && composer.text == "different chat")
        #expect(!box.types.contains("send"))
    }

    /// Return stops the microphone and sends once the last words are in; Escape takes them back.
    @Test func returnSendsADictationAndEscapeCancelsIt() async throws {
        let mic = Dictated(), field = Field(dictation: mic.dictation), box = field.box
        box.composer.receive(["action": ["kind": "stop", "enabled": true, "busy": false, "label": "Stop"]])
        try await mic.begin(in: box.composer)
        try await mic.say("run test")
        field.sync()
        #expect(field.text.string == "run test")
        mic.transcript = "run tests"
        field.press(#selector(NSResponder.insertNewline(_:)))
        #expect(!box.types.contains("send") && !box.types.contains("key"))
        try await mic.wait { !mic.dictation.active }
        #expect(box.types.suffix(2) == ["edit", "send"], "Never the Stop the button stood for")
        #expect(box.composer.text == "run tests")

        box.text("", seq: box.seq)
        try await mic.begin(in: box.composer)
        try await mic.say("never mind")
        field.sync()
        field.press(#selector(NSResponder.cancelOperation(_:)))
        #expect(!mic.dictation.active && box.composer.text.isEmpty)
    }

    /// ⌘Return sends the page's other way, dictating or not; the arrow and plain Return never do.
    @Test func returnKeepsItsCommandKeyThroughADictation() async throws {
        let mic = Dictated(), field = Field(dictation: mic.dictation), box = field.box
        mic.transcript = "and the docs"
        try await mic.begin(in: box.composer)
        try await mic.say("and the docs")
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0,
                                                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        field.sync()
        #expect(field.coordinator.handles(key) && !box.types.contains("key"))
        try await mic.wait { !mic.dictation.active }
        #expect(box.said.last?["type"] == "key" && box.said.last?["key"] == "Enter" && box.said.last?["meta"] == true)
        #expect(!box.types.contains("send"))

        box.said = []
        try await mic.begin(in: box.composer)
        try await mic.say("more")
        mic.dictation.finish(send: true)
        try await mic.wait { !mic.dictation.active }
        #expect(box.types.last == "send" && !box.types.contains("key"))
    }

    /// The box is one across chats: why a dictation failed is told in its own chat alone.
    @Test func aFailureStaysWithItsChat() async throws {
        let mic = Dictated(), box = Box(dictation: mic.dictation)
        mic.failure = .silence
        box.composer.receive(["inputContext": "one"])
        box.text("", seq: 0)
        try await mic.begin(in: box.composer)
        mic.dictation.finish()
        try await mic.wait { !mic.dictation.active }
        #expect(mic.dictation.failure != nil)
        box.composer.receive(["inputContext": "two"])
        #expect(mic.dictation.failure == nil)
    }

    /// A list of the agent's hides the box: the microphone goes with it, and what was said stays.
    @Test func aListInTheBoxesPlaceEndsTheDictation() async throws {
        let mic = Dictated(), box = Box(dictation: mic.dictation), covered = Covered()
        box.text("", seq: 0)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: CoveredBox(composer: box.composer, covered: covered))
        window.showAside()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        try await mic.begin(in: box.composer)
        try await mic.say("review the")
        try await Task.sleep(for: .milliseconds(100))
        #expect(mic.dictation.active)
        covered.on = true
        try await mic.wait { !mic.dictation.active }
        #expect(box.composer.text == "review the" && !box.types.contains("send"))
    }
}

@Observable @MainActor private final class Covered { var on = false }
private struct CoveredBox: View {
    let composer: ChatPageComposer
    let covered: Covered
    var body: some View { ChatPageComposerView(composer: composer, terminal: nil, find: {}).disabled(covered.on) }
}

@MainActor @Test func dictationPreservesAttachmentsAndRemovesControlKeys() {
    let line = DictationCapture.singleLine("  run\r\nthe\ttests\u{1b}\u{0} ")
    #expect(line == "run the tests")
    let draft = "𝑥 \u{fffc}."
    let edited = DictationCapture.inserting("and 𝑦", into: draft, at: 4)
    #expect(edited.text == "𝑥 \u{fffc} and 𝑦.")
    #expect(edited.caret == edited.text.utf16.count - 1)
}

@Test func aHypothesisReplacesOnlyTheUnfinishedPhrase() {
    var transcript = DictationTranscript()
    transcript.receive("Review", final: false)
    transcript.receive("Review this.", final: true)
    transcript.receive(" And then", final: false)
    transcript.receive(" Then run tests.", final: true)
    #expect(transcript.text == "Review this. Then run tests.")
}

@MainActor @Test func theMacRejectsStaleEditsAndSeparatesChatAndTerminal() throws {
    let chat = SessionInput(), terminal = SessionInput()
    let target = InputTarget(task: "task", run: "run", mode: .chat)
    let first = InputRequest(target: target, previous: "", replacement: "phone")
    #expect(try chat.exchange(first) == "phone")
    chat.text = "Mac edit"
    #expect(try chat.exchange(first) == "Mac edit")
    #expect(terminal.text.isEmpty)
    chat.reset()
    #expect(chat.text.isEmpty && !chat.connected)
}

@MainActor @Test func unavailableOrReplacedSessionsCannotReceiveMobileAudio() async throws {
    let service = DictationService()
    let id = UUID()
    let target = InputTarget(task: "task", run: "old", mode: .terminal)
    let frame = DictationFrame(id: id, sequence: 0, action: .startAAC, target: target)
    await #expect(throws: DictationFailure.self) { try await service.exchange(frame, client: "phone") }
    let input = SessionInput()
    service.resolve = { $0 == target ? input : nil }
    _ = try await service.exchange(frame, client: "phone")
    let audio = DictationFrame(id: id, sequence: 1, action: .audio, target: target, packets: [Data([0, 0])])
    await #expect(throws: DictationFailure.self) { try await service.exchange(audio, client: "other") }
    input.recording?.text = "corrected on Mac"
    let read = InputRequest(target: target, recording: id)
    #expect(try service.input(read, client: "phone") == "corrected on Mac")
    #expect(throws: DictationFailure.self) { try service.input(read, client: "other") }
    service.resolve = { _ in nil }
    await #expect(throws: DictationFailure.self) { try await service.exchange(audio, client: "phone") }
    #expect(input.recording == nil)
}

@MainActor @Test func earlyMobileEditPreservesTheRestoredPageDraft() throws {
    let input = SessionInput()
    let target = InputTarget(task: "task", run: "run", mode: .chat)
    _ = try input.exchange(.init(target: target, previous: "", replacement: "phone"))
    let combined = input.reconcile("persisted")
    #expect(combined == "persisted\nphone")
    #expect(input.reconcile(combined) == combined)
    _ = try input.exchange(.init(target: target, previous: combined, replacement: "new"))
    #expect(input.reconcile(combined) == "new")
    _ = try input.exchange(.init(target: target, previous: "new", replacement: ""))
    #expect(input.reconcile("new").isEmpty)
}
