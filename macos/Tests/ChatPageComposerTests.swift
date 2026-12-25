import AppKit
import SwiftUI
import Testing
import UniformTypeIdentifiers

/// The message box as its page would drive it: what it is told, and what it says back.
@MainActor private final class Box {
    let composer = ChatPageComposer()
    var said: [[String: JSONValue]] = []
    var added: [ChatPageFiles] = []

    init() {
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
    let box = Box()
    let view = ComposerScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 60))
    let coordinator: ChatPageComposerField.Coordinator
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
    var text: ComposerTextView { view.textView }

    init(_ value: String = "") {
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

@MainActor @Test func dictationEditsOnlyTheOriginalChatDraft() {
    let box = Box(), composer = box.composer
    box.text("Check tests", seq: 0, cursor: 6)
    let draft = composer.draftID
    composer.insertDictation("the new", into: draft)
    #expect(box.types == ["edit"])
    #expect(composer.text == "Check the new tests")
    #expect(composer.caret == 13)
    composer.reset()
    box.text("different chat", seq: box.seq)
    composer.insertDictation("late result", into: draft)
    #expect(box.types == ["edit"])
    #expect(composer.text == "different chat")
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

@MainActor @Test func dictationSendFollowsTheEditAndNeverPressesStop() {
    let box = Box()
    box.text("existing", seq: 0)
    box.composer.receive(["action": ["kind": "stop", "enabled": true, "busy": false, "label": "Stop"]])
    box.composer.insertDictation("message", into: box.composer.draftID, send: true)
    #expect(box.types == ["edit", "send"])
    #expect(box.composer.text == "existing message")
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

@MainActor @Test func delayedDictationCannotAnswerANewQuestionInTheSameThread() {
    let box = Box()
    box.text("ordinary draft", seq: 0)
    let draft = box.composer.draftID
    box.composer.receive(["inputContext": "request-1/question-1", "disabled": false])
    box.text("", seq: 0)
    #expect(box.composer.editable && !box.composer.sharingDraft)
    box.composer.insertDictation("not an answer", into: draft, send: true)
    let answer = box.composer.draftID
    box.composer.receive(["inputContext": "request-1/question-2"])
    box.text("", seq: 0)
    box.composer.insertDictation("previous answer", into: answer, send: true)
    #expect(box.types.isEmpty && box.composer.text.isEmpty)
    box.composer.receive(["inputContext": ""])
    box.text("ordinary draft", seq: 0)
    box.composer.insertDictation("expired", into: draft, send: true)
    #expect(box.types.isEmpty && box.composer.text == "ordinary draft")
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
