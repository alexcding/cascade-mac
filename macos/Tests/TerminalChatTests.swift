import AppKit
import XCTest
@testable import Cascade

/// A terminal session's chat: its message box's own logic, and the whole of it in a window.
/// The window tests are skipped where the app beside the tests has no chat view. `CASCADE_CHAT_SHOTS=<folder>` keeps pictures of
/// it, and `CASCADE_CHAT_SNAPSHOT=<file>` shows that thread snapshot in place of the fixture.
@MainActor final class TerminalChatTests: XCTestCase {
    private final class Sent {
        var messages: [(text: String, files: [String])] = [], stops = 0, failures: [String] = [], kept = ""
        var refuse = false
    }

    private func composer(_ sent: Sent, history: [String] = [], draft: String = "", files: [String] = []) -> TerminalComposer {
        TerminalComposer(
            box: ChatPageComposer(), place: .init(agent: nil, folder: "/work"),
            source: .init(commands: { _, _ in [ComposerCompletion.Source.command("review", detail: "Look"), ComposerCompletion.Source.command("clear", detail: nil)] },
                          files: { _, _ in files.map { .init(id: "path:\($0)", kind: "path", title: $0, name: $0) } }),
            placeholder: "Ask", takesFiles: true,
            session: .init(
                send: { text, files in
                    if sent.refuse { throw ChatRPCError(message: "no") }
                    sent.messages.append((text, files.map(\.name)))
                },
                stop: { sent.stops += 1 },
                save: { ChatAttachment(path: "/tmp/\($0.name)", name: $0.name) },
                history: { history }, failed: { sent.failures.append($0) }, draft: draft, keep: { sent.kept = $0 }))
    }
    private func write(_ text: String, in box: ChatPageComposer) { box.edit(text, cursor: (text as NSString).length, collapsed: true) }
    private func until(_ what: String, _ done: () -> Bool) async throws {
        for _ in 0..<500 { if done() { return }; try await events(for: .milliseconds(10)) }
        XCTFail("never: \(what)")
    }

    /// With the app's events handled: a window hears from them that it is seen, and the chat view draws only then.
    private func events(for time: Duration) async throws {
        let end = ContinuousClock.now + time
        repeat {
            if NSApp != nil { while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) } }
            try await Task.sleep(for: .milliseconds(10))
        } while ContinuousClock.now < end
    }

    func testReturnSendsAndEmptiesTheBox() async throws {
        let sent = Sent(), composer = composer(sent), box = composer.box
        XCTAssertTrue(box.editable)
        XCTAssertEqual(box.action?.enabled, false, "there is nothing to send")
        write("Fix it", in: box)
        XCTAssertEqual(sent.kept, "Fix it", "a draft is kept as it is written")
        box.press("Enter")
        try await until("sent") { sent.messages.count == 1 }
        XCTAssertEqual(sent.messages[0].text, "Fix it")
        XCTAssertEqual(box.text, "")
        XCTAssertEqual(sent.kept, "")
        box.press("Enter")
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(sent.messages.count, 1, "an empty box sends nothing")
    }

    func testAMessageThatWasNotSentComesBackBeforeWhatWasWrittenSince() async throws {
        let sent = Sent(), composer = composer(sent), box = composer.box
        sent.refuse = true
        write("First", in: box)
        box.press("Enter")
        write("Second", in: box)
        try await until("given back") { box.text == "First\nSecond" }
        XCTAssertEqual(sent.failures, ["no"])
    }

    func testStopStandsWhereSendIsWhileTheAgentWorksAndNothingIsWritten() async throws {
        let sent = Sent(), composer = composer(sent), box = composer.box
        composer.setRunning(true)
        XCTAssertEqual(box.action?.kind, .stop)
        write("More", in: box)
        XCTAssertEqual(box.action?.kind, .send, "a terminal takes a message mid-turn")
        write("", in: box)
        box.act()
        try await until("stopped") { sent.stops == 1 }
        composer.setRunning(false)
        XCTAssertEqual(box.action?.kind, .send)
    }

    func testTheMenusPickWithTheKeyboard() async throws {
        let sent = Sent(), composer = composer(sent, files: ["src/a.swift"]), box = composer.box
        write("/re", in: box)
        try await until("the commands") { box.menu?.groups.first?.rows.count == 1 }
        box.press("Enter")
        XCTAssertEqual(box.text, "/review ", "a pick only writes")
        XCTAssertTrue(sent.messages.isEmpty)
        try await until("the menu is gone") { box.menu == nil }
        write("See @a", in: box)
        try await until("the files") { box.menu != nil }
        box.press("Tab")
        XCTAssertTrue(box.text.hasPrefix("See @src/a.swift"), box.text)
        write("/", in: box)
        try await until("the commands again") { box.menu != nil }
        box.closeMenu()
        try await until("closed") { box.menu == nil }
        XCTAssertEqual(box.text, "/")
    }

    /// A letter deleted from a command: a turn late, the field drew the new text with the last hint after it, "/re" as "/reiew".
    func testTheHintAndTheMenuChangeWithTheKeystroke() async throws {
        let composer = composer(Sent()), box = composer.box, field = ComposerTextView(frame: .zero)
        let suggestions = ComposerSuggestions(highlight: { _ in }, pick: { _ in })
        (box.field, box.suggestions) = (field, suggestions)
        write("/rev", in: box)
        try await until("the commands") { field.hint == "iew" }
        write("/re", in: box)
        XCTAssertEqual(field.hint, "view", "the field has it before it draws again")
        write("/", in: box)
        XCTAssertEqual(field.hint, "review", "the lit row's name")
        XCTAssertFalse(suggestions.isHidden)
        write("", in: box)
        XCTAssertTrue(suggestions.isHidden, "the menu goes with the slash")
        composer.give(back: "/compact", files: [])
        XCTAssertNil(box.menu, "a command given back offers no menu, not even for a frame")
        XCTAssertTrue(suggestions.isHidden)
        withExtendedLifetime(field) {}
    }

    func testUpGoesBackThroughWhatWasSent() {
        let composer = composer(Sent(), history: ["one", "two"]), box = composer.box
        box.press("ArrowUp"); XCTAssertEqual(box.text, "two")
        box.press("ArrowUp"); XCTAssertEqual(box.text, "one")
        box.press("ArrowUp"); XCTAssertEqual(box.text, "one", "there is none before the first")
        box.press("ArrowDown"); XCTAssertEqual(box.text, "two")
        box.press("ArrowDown"); XCTAssertEqual(box.text, "")
        write("mine", in: box)
        box.press("ArrowUp"); XCTAssertEqual(box.text, "mine", "over words of one's own the key is the text's")
    }

    func testFilesAreNamedAtTheCaretAndImagesGoWithTheMessage() async throws {
        let sent = Sent(), composer = composer(sent), box = composer.box
        write("Look at", in: box)
        box.add(ChatPageFiles(paths: ["/work/a.txt"]))
        XCTAssertEqual(box.text, "Look at @/work/a.txt ")
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        box.add(ChatPageFiles(images: [.init(name: "shot.png", mimeType: "image/png", data: try XCTUnwrap(image.tiffRepresentation))]))
        XCTAssertEqual(box.action?.enabled, false, "not before the image is a file")
        try await until("the image") { box.attachments.count == 1 }
        XCTAssertNotNil(box.thumbnails[box.attachments[0].id])
        box.press("Enter")
        try await until("sent") { sent.messages.count == 1 }
        XCTAssertEqual(sent.messages[0].files, ["shot.png"])
        XCTAssertTrue(box.attachments.isEmpty)
    }

    func testADraftIsThereTheNextTime() {
        let composer = composer(Sent(), draft: "Half a thought")
        XCTAssertEqual(composer.box.text, "Half a thought")
        XCTAssertEqual(composer.box.action?.enabled, true)
    }

    func testOnlyFilesOfTheFolderAreOpened() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("a dir"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        for name in ["a.swift", "a dir/b.swift", "odd:3"] { try Data().write(to: folder.appendingPathComponent(name)) }
        let root = try XCTUnwrap(ChatFileAccess.real(folder.path))
        func open(_ link: String) -> String? { TerminalChat.file(link, in: folder.path).map { "\($0.path.dropFirst(root.count + 1)) \($0.line ?? 0)" } }
        XCTAssertEqual(open("a.swift"), "a.swift 0")
        XCTAssertEqual(open("a.swift:12"), "a.swift 12")
        XCTAssertEqual(open("a.swift:12:4"), "a.swift 12")
        XCTAssertEqual(open("a.swift#L7"), "a.swift 7")
        XCTAssertEqual(open("a.swift#L7-L9"), "a.swift 7")
        XCTAssertEqual(open("a%20dir/b.swift:2"), "a dir/b.swift 2")
        XCTAssertEqual(open("file://\(folder.path)/a.swift"), "a.swift 0")
        XCTAssertEqual(open("odd:3"), "odd:3 0", "a file of that very name")
        XCTAssertNil(open("/etc/hosts"))
        XCTAssertNil(open("../../../../etc/hosts"))
        XCTAssertNil(open("nothing.swift"))
        XCTAssertNil(open("javascript:alert(1)"))
    }

    // MARK: In a window

    private final class Terminal {
        var typed: [String] = [], watcher: PermissionWatcher?, decisions: [(String, String)] = [], replies: [AgentPromptReply] = []
        var opened: [String] = [], links: [URL] = []
        var snapshot: JSONValue = .null, revision = 1, failure: (any Error)?
        /// What it was asked for in a step, how long that takes, and what is in it; nil and it cannot be had.
        var steps: [String] = [], takes = Duration.zero, inside: JSONValue?
    }

    /// A session's chat, shown in a window aside.
    private func show(_ terminal: Terminal, folder: String = "/tmp") async throws -> (chat: TranscriptChatModel, native: TerminalChat, window: NSWindow) {
        let library = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cascade.app/Contents/Frameworks/libCascadeChatView.dylib")
        guard FileManager.default.fileExists(atPath: library.path) else { throw XCTSkip("The chat view was not built.") }
        ChatTranscript.library = library.path
        _ = NSApplication.shared
        let chat = model(terminal, folder: folder)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = TranscriptChatOverlay(chat: chat, workspace: nil, agent: .claude) { .init(idle: true) }
        window.showAside()
        addTeardownBlock { @MainActor in chat.retire(); window.close() }
        try await until("the chat view") { chat.native?.transcript.view?.window === window && chat.native?.transcript.ready == true }
        return (chat, try XCTUnwrap(chat.native), window)
    }

    private func model(_ terminal: Terminal, folder: String = "/tmp") -> TranscriptChatModel {
        TranscriptChatModel(
            agentName: "Claude",
            load: { _ in AgentTranscript(revision: "r\(terminal.revision)", turns: [], hooks: "installed") },
            deliver: { text, _, _, clear in try await clear(); terminal.typed.append(text) },
            permissions: .init(runID: { "run" }, watch: { terminal.watcher = $1 }, unwatch: { _ in },
                               answer: { if let failure = terminal.failure { throw failure }; terminal.decisions.append(($0, $1)) }, reply: { terminal.replies.append($1) }),
            thread: .init(context: ChatPageContext(threadId: "transcript-\(UUID().uuidString)", projectId: "p", cwd: folder, projectName: "P"),
                          read: { _, _ in ["revision": .string("t\(terminal.revision)"), "snapshot": terminal.snapshot] },
                          step: { step in
                              terminal.steps.append(step)
                              try await Task.sleep(for: terminal.takes)
                              guard let inside = terminal.inside else { throw ChatRPCError(message: "no") }
                              return inside
                          }),
            openLink: { terminal.links.append($0); return true },
            openFile: { path, line in terminal.opened.append("\(path) \(line ?? 0)") },
            // Never the app's own folder of pasted images, which has room for a hundred of a kind.
            stage: { image in
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("chat-test-\(UUID().uuidString).png")
                guard (try? image.contents[0].data.write(to: file)) != nil else { return nil }
                self.addTeardownBlock { try? FileManager.default.removeItem(at: file) }
                return file.path
            },
            interval: .milliseconds(50))
    }

    private func fixture() throws -> JSONValue {
        let file = TestPaths.macos.appendingPathComponent("web/chat/test/fixtures/claude-turn-with-approval.json")
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: ProcessInfo.processInfo.environment["CASCADE_CHAT_SNAPSHOT"].map { URL(fileURLWithPath: $0) } ?? file))
        return try XCTUnwrap(read["done"]?["thread"] ?? read["snapshot"]?["thread"])
    }

    func testASessionsChatIsDrawnAndSends() async throws {
        let terminal = Terminal()
        terminal.snapshot = ["snapshotSequence": 1, "thread": try fixture()]
        let (chat, native, window) = try await show(terminal)
        let view = try XCTUnwrap(native.transcript.view)
        try await until("it fills the pane") { view.frame.size == CGSize(width: 900, height: 700) && !view.isHidden }
        func web(_ view: NSView) -> Bool { String(describing: type(of: view)).contains("WKWebView") || view.subviews.contains(where: web) }
        XCTAssertFalse(web(try XCTUnwrap(window.contentView)), "no web view at all")

        try await until("the box") { native.box.field?.window === window }
        write("Go on", in: native.box)
        native.box.press("Enter")
        try await until("typed into the terminal") { terminal.typed == ["Go on"] }
        XCTAssertEqual(native.box.text, "")
        // Written in the field and sent in one go, as dictation does: the field on screen is empty after too.
        let field = try XCTUnwrap(native.box.field)
        field.insertText("At once", replacementRange: field.selectedRange())
        native.box.press("Enter")
        try await until("typed as well") { terminal.typed == ["Go on", "At once"] }
        try await events(for: .milliseconds(100))
        XCTAssertEqual(field.string, "")

        // What it links to goes to the app, and only a file of its folder.
        native.transcript.tell(["kind": "link", "url": "https://example.com/a"])
        native.transcript.tell(["kind": "link", "url": "/etc/hosts"])
        XCTAssertEqual(terminal.links.map(\.absoluteString), ["https://example.com/a"])
        XCTAssertTrue(terminal.opened.isEmpty)
        chat.zoom(0.1)
        XCTAssertEqual(ChatPageZoom.current, 1.1, accuracy: 0.001)
        chat.zoom(nil)
        // The conversation alone is zoomed: the box keeps its width, its height and its text's size.
        let scroll = try XCTUnwrap(field.enclosingScrollView)
        func box() -> (CGRect, CGFloat?) { (scroll.convert(scroll.bounds, to: nil), field.font?.pointSize) }
        try await events(for: .milliseconds(100))
        let before = box()
        defer { chat.zoom(nil) }
        for step in [1.0, -1.5] {
            chat.zoom(step)
            try await events(for: .milliseconds(200))
            XCTAssertEqual(box().0, before.0, "at \(ChatPageZoom.current)")
            XCTAssertEqual(box().1, before.1)
        }
        chat.zoom(nil)
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try await shoot(window, to: folder, "terminal-chat") }
    }

    /// From one session's chat to another's in the same views: each has its own draft, conversation and prompt, and nothing of one is told the other.
    func testAnotherSessionsChatTakesItsPlace() async throws {
        let terminals = [Terminal(), Terminal()]
        for terminal in terminals { terminal.snapshot = ["snapshotSequence": 1, "thread": try fixture()] }
        let (one, first, window) = try await show(terminals[0]), two = model(terminals[1])
        addTeardownBlock { @MainActor in two.retire() }
        let page = try XCTUnwrap(window.contentView as? TranscriptChatOverlay)
        func go(to chat: TranscriptChatModel) { page.show(chat: chat, workspace: nil, agent: .claude) { .init(idle: true) } }
        func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] { ((view as? V).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) } }
        try await until("the box") { first.box.field?.window === window && first.box.editable }
        let field = try XCTUnwrap(first.box.field), box = try XCTUnwrap(views(ChatBox.self, in: page).first)
        XCTAssertTrue(window.makeFirstResponder(field))
        field.insertText("for one ", replacementRange: field.selectedRange())
        field.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: field.selectedRange())

        go(to: two)
        let second = try XCTUnwrap(two.native)
        XCTAssertTrue(views(ChatBox.self, in: page) == [box] && second.box.field === field && first.box.field == nil, "the same box")
        XCTAssertFalse(field.hasMarkedText())
        XCTAssertEqual(field.string, "")
        XCTAssertEqual(second.box.text, "")
        XCTAssertTrue(first.box.text.hasPrefix("for one"), first.box.text)
        XCTAssertFalse(window.firstResponder === field, "no key goes to it unasked")
        XCTAssertFalse(field.undoManager?.canUndo ?? true, "the last chat's words are not undone into this one")
        try await until("its conversation") { second.transcript.view?.window === window && first.transcript.view?.window == nil }

        let kept = first.box.text
        field.insertText("for two", replacementRange: field.selectedRange())
        XCTAssertEqual(second.box.text, "for two")
        XCTAssertTrue(field.undoManager?.canUndo ?? false)
        first.composer.give(back: "not sent", files: [])
        XCTAssertEqual(field.string, "for two", "one off the screen writes in its own draft alone")
        XCTAssertEqual(first.box.text, "not sent\n\(kept)")
        second.box.press("Enter")
        try await until("typed into its own terminal") { terminals[1].typed == ["for two"] }
        XCTAssertTrue(terminals[0].typed.isEmpty)

        go(to: one)
        XCTAssertEqual(field.string, first.box.text, "its draft is there again")
        try await until("watched") { terminals[0].watcher != nil && one.permission == nil && field.window === window }
        try await events(for: .milliseconds(150))
        terminals[0].watcher?.show(AgentPermissionPrompt(id: "a", details: .init(tool: "Bash", detail: "npm test", reason: "Run the tests")))
        try await until("the approval") { views(AgentPromptPanel.self, in: page).count == 1 && box.isHidden }
        go(to: two)
        XCTAssertTrue(views(AgentPromptPanel.self, in: page).isEmpty && !box.isHidden && box.isEnabled, "it asks in its own session alone")
        XCTAssertTrue(second.box.takeKeyboard())
        try await events(for: .milliseconds(100))
        page.layoutSubtreeIfNeeded()
        XCTAssertEqual(second.transcript.view?.frame.size, page.bounds.size)
        XCTAssertTrue(terminals[0].decisions.isEmpty && terminals[1].decisions.isEmpty)
    }

    func testAnApprovalAndQuestionsAreAnsweredInTheBoxsPlace() async throws {
        let terminal = Terminal()
        terminal.snapshot = ["snapshotSequence": 1, "thread": try fixture()]
        let (chat, _, window) = try await show(terminal)
        try await until("watched") { terminal.watcher != nil }
        let shots = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"]
        let bash = AgentPermissionPrompt(id: "a", details: .init(tool: "Bash", detail: "npm test -- --watch=false", reason: "Run the tests"))
        terminal.watcher?.show(bash)
        XCTAssertEqual(chat.permission?.id, "a")
        if let shots { try await shoot(window, to: shots, "approval") }
        try await chat.decide(bash, "accept")
        XCTAssertEqual(terminal.decisions.map(\.1), ["allow"])
        XCTAssertNil(chat.permission)

        let cut = AgentPermissionPrompt(id: "b", details: .init(tool: "Write", detail: "a.txt", reason: "", truncated: true))
        terminal.watcher?.show(cut)
        try await chat.decide(cut, "accept")
        XCTAssertEqual(terminal.decisions.last?.1, "pass", "one not shown whole is the terminal's")

        let questions = AgentPrompt(kind: "question", choices: [], questions: [
            .init(id: "q", header: "Database", question: "Which one?", options: [.init(label: "SQLite", description: "A file"), .init(label: "Postgres", description: "A server")], multiSelect: false),
        ])
        let asked = AgentPermissionPrompt(id: "c", details: .init(tool: "AskUserQuestion", detail: "", reason: "", prompt: questions))
        terminal.watcher?.show(asked)
        if let shots { try await shoot(window, to: shots, "question") }
        try await chat.reply(to: asked, answers: ["q": ["SQLite"]])
        XCTAssertEqual(terminal.replies.map(\.choice), ["answer"])

        // One that did not get through is asked again; one answered in the terminal meanwhile is not.
        terminal.watcher?.show(bash)
        terminal.failure = BackendError.http(500)
        try await chat.decide(bash, "accept")
        XCTAssertEqual(chat.permission?.id, "a")
        XCTAssertNotNil(chat.error)
        chat.dismissError()
        terminal.failure = BackendError.http(410)
        try await chat.decide(bash, "accept")
        XCTAssertNil(chat.permission)
        XCTAssertNil(chat.error)
        terminal.failure = nil

        // Never by voice control or a program while nobody is there.
        terminal.watcher?.show(bash)
        let before = terminal.decisions.count
        await VoiceGuard.unattended {
            do { try await chat.decide(bash, "accept"); XCTFail("refused") } catch {}
        }
        VoiceGuard.personActed()
        XCTAssertEqual(terminal.decisions.count, before)
        XCTAssertEqual(chat.permission?.id, "a", "it still asks")
    }

    func testTheBoxGivesUpTheKeyboardWhileSomethingIsAsked() async throws {
        let terminal = Terminal()
        terminal.snapshot = ["snapshotSequence": 1, "thread": try fixture()]
        let (_, native, window) = try await show(terminal)
        try await until("the box has the keyboard") { native.box.field != nil && window.firstResponder === native.box.field && terminal.watcher != nil }
        terminal.watcher?.show(AgentPermissionPrompt(id: "a", details: .init(tool: "Bash", detail: "ls", reason: "")))
        try await until("given up") { window.firstResponder !== native.box.field }
        terminal.watcher?.show(nil)
        try await until("had back") { window.firstResponder === native.box.field }
    }

    func testAnImageInTheBoxGoesToTheAgentThatComes() async throws {
        let first = Terminal(), second = Terminal()
        first.snapshot = ["snapshotSequence": 1, "thread": try fixture()]
        second.snapshot = first.snapshot
        let (old, box, _) = try await show(first), (new, next, _) = try await show(second)
        let image = NSImage(size: NSSize(width: 2, height: 2), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
        write("This one", in: box.box)
        box.box.add(ChatPageFiles(images: [.init(name: "shot.png", mimeType: "image/png", data: try XCTUnwrap(image.tiffRepresentation))]))
        try await until("attached") { box.box.attachments.count == 1 }
        XCTAssertTrue(old.hasUnsent)
        new.takeUnsent(from: old)
        old.retire()
        try await until("taken over") { next.box.attachments.map(\.label) == ["shot.png"] && next.box.text == "This one" }
        XCTAssertEqual(next.box.attachments.first?.kind, "image")
    }

    func testARowOpensThoughItsChatGaveWayToOthers() async throws {
        let terminal = Terminal()
        terminal.snapshot = ["snapshotSequence": 1, "thread": try fixture()]
        let (_, native, _) = try await show(terminal)
        let shown = native.rowsShown
        native.transcript.tell(["kind": "toggle", "key": "none"])
        try await until("toggled") { native.rowsShown == shown + 1 }
        for index in 0...ChatRowsBridge.kept { _ = await ChatRowsBridge.shared.load(#"{"id":"t\#(index)","messages":[]}"#, revision: "1", of: "other-\(index)") }
        native.transcript.tell(["kind": "toggle", "key": "none"])
        try await until("read again and toggled") { native.rowsShown == shown + 3 }
        for index in 0...ChatRowsBridge.kept { await ChatRowsBridge.shared.forget("other-\(index)") }
    }

    /// A step is a row alone, and what is in it is asked for as it is opened: a wheel while it takes a while, and another try when it fails.
    func testWhatIsInAStepIsReadAsItIsOpened() async throws {
        let shots = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"]
        let terminal = Terminal(), at = "2026-10-05T10:00:0"
        func step(_ call: String, _ says: String) -> JSONValue {
            ["id": .string("tool:" + call), "kind": "tool.completed", "turnId": "one", "createdAt": .string(at + "2.000Z"),
             "payload": ["itemType": "command_execution", "status": "completed", "data": ["toolCallId": .string(call), "toolName": "Bash", "input": ["description": .string(says)], "more": true]]]
        }
        terminal.snapshot = ["snapshotSequence": 1, "thread": [
            "id": "t", "messages": [["id": "u", "role": "user", "text": "Run it", "createdAt": .string(at + "0.000Z")],
                                    ["id": "a", "role": "assistant", "text": "Done.", "turnId": "one", "createdAt": .string(at + "9.000Z")]],
            "activities": [step("c", "Run the tests"), step("d", "Look at the log")],
            "session": ["status": "ready"], "latestTurn": ["turnId": "one", "state": "completed"]]]
        let (_, native, window) = try await show(terminal)
        try await until("read") { native.read > 0 }
        func press(_ key: String, rows: Int, _ what: String) async throws {
            let shown = native.rowsShown
            native.transcript.tell(["kind": "toggle", "key": .string(key)])
            try await until(what) { native.rowsShown == shown + rows }
            // And no more than those.
            try await events(for: .milliseconds(300))
            XCTAssertEqual(native.rowsShown, shown + rows, what)
            if let shots { try await shoot(window, to: shots, "step-" + what) }
        }
        try await press("run:~tool:c", rows: 1, "rows")
        XCTAssertEqual(terminal.steps, [], "its rows are there with nothing asked for")
        // Soon here: no wheel comes and goes.
        terminal.inside = ["status": "completed", "data": ["toolCallId": "c", "toolName": "Bash", "input": ["command": "npm test"], "result": ["content": "12 passed"]]]
        try await press("~tool:c", rows: 2, "opened")
        XCTAssertEqual(terminal.steps, ["c"])
        try await press("~tool:c", rows: 1, "closed")
        // Not soon, and then not at all.
        terminal.inside = nil
        terminal.takes = .milliseconds(shots == nil ? 400 : 4000)
        if let shots {
            native.transcript.tell(["kind": "toggle", "key": "~tool:d"])
            try await shoot(window, to: shots, "step-loading")
            native.transcript.tell(["kind": "toggle", "key": "~tool:d"])
            try await events(for: .seconds(4))
            terminal.steps = ["c"]
        }
        try await press("~tool:d", rows: 3, "failed")
        terminal.takes = .zero
        terminal.inside = ["status": "completed", "data": ["toolName": "Bash", "input": ["command": "tail log"]]]
        try await press("again:d", rows: 2, "again")
        XCTAssertEqual(terminal.steps, ["c", "d", "d"])
        // Read again, it asks for nothing it has.
        terminal.revision += 1
        try await events(for: .milliseconds(500))
        XCTAssertEqual(terminal.steps, ["c", "d", "d"])
    }

    private func shoot(_ window: NSWindow, to folder: String, _ name: String) async throws {
        typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        try await events(for: .milliseconds(1200))
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        let image = try XCTUnwrap(capture(.null, 8, UInt32(window.windowNumber), 1)?.takeRetainedValue())
        try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }
}
