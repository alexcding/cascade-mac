import AppKit
import CoreImage
import GhosttyTerminal
import Testing
import WebKit
@testable import Cascade

/// What voice control finds, clicks and sees inside a terminal and a chat.
@MainActor @Suite struct VoiceTerminalTests {
    // MARK: The text

    @Test func linksFilesAndPicturesAreFoundWhereTheyAreWritten() {
        let rows = ["See https://example.com/a/b?c=1. Then", "edited src/main.swift:12 and [Image #2]", "看 docs/readme.md（ok)", "v1.2 and/or 3/4 done"]
        let items = TerminalText.items(in: rows)
        #expect(items.map(\.label) == ["https://example.com/a/b?c=1", "src/main.swift:12", "[Image #2]", "docs/readme.md"])
        #expect(items.map(\.kind) == [.link, .link, .picture, .link])
        #expect(items.map(\.row) == [0, 1, 1, 2])
        // A Chinese character takes two columns.
        #expect(items.map(\.column) == [4, 7, 29, 3])
        #expect(TerminalText.columns("日本e\u{301}🦀") == 7)
    }

    @Test func aPromptsChoicesAreFoundOnlyAroundItsMarker() {
        let prompt = ["1. an older list", "2. of the agent's", "", "│ Do you want to proceed?      │", "│ ❯ 1. Yes                     │",
                      "│   2. Yes, and don't ask again │", "│      for npm commands        │", "│   3. No (esc)                │"]
        let choices = TerminalText.items(in: prompt)
        #expect(choices.map(\.label) == ["1. Yes", "2. Yes, and don't ask again", "3. No (esc)"])
        #expect(choices.map(\.marked) == [true, false, false])
        #expect(choices.map(\.row) == [4, 5, 7] && choices.allSatisfy { $0.column == 4 && $0.kind == .choice })
        // The marker further down: the ones above it are choices as well.
        #expect(TerminalText.items(in: ["  1. A", "  2. B", "› 3. C"]).map(\.label) == ["1. A", "2. B", "3. C"])
        // A list an agent wrote is no menu, nor is one beside what the person is writing.
        #expect(TerminalText.items(in: ["1. first", "2. second"]).isEmpty)
        #expect(TerminalText.items(in: ["1. first", "2. second", "> fix it"]).isEmpty)
        // Nor what the person sent before, over the empty line they write on.
        #expect(TerminalText.items(in: ["> 1. fix it", "  2. test it", "", "working", "", "❯", "  ? for shortcuts"]).isEmpty)
        #expect(TerminalText.items(in: ["> 1. fix it", "  2. test it", "", "│ > │"]).isEmpty)
        // Two prompts whose choices read the same are told apart by what they ask.
        let ask = { (command: String) in TerminalText.menu(in: [command, "Proceed?", "────", "❯ 1. Yes", "  2. No"]) }
        #expect(ask("npm test") == ask("npm test") && ask("npm test") != ask("rm -rf build"))
    }

    @Test func wordsReadInAPictureAreFoundNearestToWhereTheyWereSeen() throws {
        let rows = ["open docs here", "", "then Open Docs there, open docs"]
        #expect(TerminalText.find("open docs", in: rows, near: 2, column: 6)?.column == 5)
        #expect(TerminalText.find("open docs", in: rows, near: 2, column: 30)?.column == 22)
        #expect(TerminalText.find("open docs", in: rows, near: 0, column: 0)?.row == 0)
        #expect(TerminalText.find("nowhere", in: rows, near: 0, column: 0) == nil)
        #expect(TerminalText.find(" ", in: rows, near: 0, column: 0) == nil)
    }

    // MARK: A real terminal

    /// A Ghostty terminal in a window, whose program is `answer`: it is given each key written to it.
    @MainActor private final class Shown {
        let view: WorkspaceTerminalView, window: NSWindow, state: TerminalViewState, memory: InMemoryTerminalSession
        var written: [String] = []
        var opened: [String] = []
        var answer: (String) -> String? = { _ in nil }
        let mouse = Bytes()

        init() async throws {
            _ = NSApplication.shared
            let mouse = mouse
            memory = InMemoryTerminalSession(write: { mouse.append($0) }, resize: { _ in })
            state = TerminalViewState(terminalConfiguration: TerminalStyle(font: CodeFont(size: 13)).resolve().configuration)
            view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
            view.delegate = state; view.controller = state.controller
            view.configuration = .init(backend: .inMemory(memory), fontSize: 13)
            window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false; window.contentView = view
            view.layoutSubtreeIfNeeded()
            for _ in 0..<150 where state.surfaceSize == nil || state.surface == nil { try await Task.sleep(for: .milliseconds(20)) }
            try await Task.sleep(for: .milliseconds(150))
            try #require(state.surface != nil && state.surfaceSize != nil)
            view.openLink = { [weak self] url, _, _ in self?.opened.append(url) }
            let memory = memory
            VoiceTerminals.register(view, text: { await Task.detached { memory.waitForPendingOutput(); return memory.readViewportText() }.value }) { [weak self] keys in
                self?.written.append(keys)
                if let drawn = self?.answer(keys) { self?.show(drawn) }
            }
        }
        func show(_ text: String) {
            memory.receive("\u{1b}[2J\u{1b}[H" + text.replacingOccurrences(of: "\n", with: "\r\n"))
            memory.waitForPendingOutput(); state.controller.tick()
        }
        func close() { window.contentView = nil; window.close() }
    }

    final class Bytes: @unchecked Sendable {
        private let lock = NSLock(); private var data = Data()
        func append(_ more: Data) { lock.withLock { data.append(more) } }
        func take() -> String { lock.withLock { defer { data = Data() }; return String(decoding: data, as: UTF8.self) } }
    }

    @Test(.timeLimit(.minutes(1))) func aLinkInATerminalIsOpenedByName() async throws {
        let shown = try await Shown()
        defer { shown.close() }
        shown.show("hello\nsee https://example.com/docs for more\nand src/file.swift:3")
        let control = TerminalControl()
        let elements = await control.look(in: [shown.window])
        #expect(elements.map(\.id) == ["c1.1", "c1.2"] && elements.map(\.kind) == ["link in the terminal", "link in the terminal"])
        try await control.press("c1.1")
        // Twice running: the pointer rests on the link already.
        try await control.press("c1.1")
        try await control.press("c1.2")
        #expect(shown.opened == ["https://example.com/docs", "https://example.com/docs", "src/file.swift:3"])
        // It has moved down since the look, and is found again.
        shown.show("\n\n\n\nsee https://example.com/docs for more")
        try await control.press("c1.1")
        #expect(shown.opened.count == 4)
        // Gone: nothing is clicked in its place.
        shown.show("nothing")
        await #expect(throws: AppControl.Failure.self) { try await control.press("c1.1") }
        #expect(shown.opened.count == 4 && shown.written.isEmpty)
        // At a place in a picture, by the words read there, and never by the place alone.
        shown.show("one\ntwo https://example.com/two\nthree")
        try await control.click("c1", x: 0.1, y: 0.02, words: "example.com/two")
        #expect(shown.opened.last == "https://example.com/two")
        let count = shown.opened.count
        await #expect(throws: AppControl.Failure.self) { try await control.click("c1", x: 0.1, y: 0.07, words: "gone by now") }
        await #expect(throws: AppControl.Failure.self) { try await control.click("c1", x: 0.1, y: 0.07, words: "") }
        #expect(shown.opened.count == count)
    }

    @Test(.timeLimit(.minutes(1))) func aChoiceIsPickedWithTheKeysThePromptListensTo() async throws {
        let shown = try await Shown()
        defer { shown.close() }
        var on = 1, picked: Int?
        var command = "npm test"
        func menu() -> String { "\(command)\nProceed?\n" + ["Yes", "Always", "No"].enumerated().map { "\($0.offset + 1 == on ? "❯" : " ") \($0.offset + 1). \($0.element)" }.joined(separator: "\n") }
        shown.answer = { keys in
            switch keys {
            case "\u{1b}[B": on = min(3, on + 1)
            case "\u{1b}[A": on = max(1, on - 1)
            case "\r": picked = on
            default: Issue.record("unexpected keys")
            }
            return menu()
        }
        shown.show(menu())
        let control = TerminalControl()
        let elements = await control.look(in: [shown.window])
        #expect(elements.map(\.label) == ["1. Yes", "2. Always", "3. No"] && elements.first?.value == "marked")
        try await control.press("c1.3")
        #expect(picked == 3 && shown.written == ["\u{1b}[B", "\u{1b}[B", "\r"])
        // Back up, from where the marker is now.
        try await control.press("c1.1")
        #expect(picked == 1)
        // On it already: seen to move away and back before Return.
        shown.written = []
        try await control.press("c1.1")
        #expect(shown.written == ["\u{1b}[B", "\u{1b}[A", "\r"])
        // Read in a picture, it is picked the same way.
        try await control.click("c1", x: 0.1, y: 0.1, words: "Always")
        #expect(picked == 2)
        // Another prompt has come whose choices read the same: it is not answered.
        (picked, shown.written, command) = (nil, [], "rm -rf build")
        shown.show(menu())
        await #expect(throws: AppControl.Failure.self) { try await control.press("c1.1") }
        await #expect(throws: AppControl.Failure.self) { try await control.click("c1", x: 0.1, y: 0.1, words: "Yes") }
        #expect(picked == nil && shown.written.isEmpty)
        command = "npm test"
        shown.show(menu())
        // A menu that does not answer to the keys is left alone: Return would pick another choice.
        (picked, shown.written) = (nil, [])
        shown.answer = { _ in nil }
        await #expect(throws: (any Error).self) { try await control.press("c1.3") }
        #expect(!shown.written.contains("\r"))
    }

    @Test(.timeLimit(.minutes(1))) func whatAPersonIsWritingIsNeverSent() async throws {
        let shown = try await Shown()
        defer { shown.close() }
        shown.show("some output\n\n> delete everything")
        let control = TerminalControl()
        _ = await control.look(in: [shown.window])
        // The words are the draft's own row, which the same sign stands before.
        await #expect(throws: (any Error).self) { try await control.click("c1", x: 0.1, y: 0.1, words: "delete everything") }
        await #expect(throws: (any Error).self) { try await control.click("c1", x: 0.1, y: 0.02, words: "some output") }
        // No key either: an arrow at a shell's prompt brings back an old command.
        #expect(shown.written.isEmpty)
        // A numbered list being written looks like a menu, but its marker never moves.
        shown.show("some output\n\n> 1. fix the retry\n  2. add tests")
        #expect(await control.look(in: [shown.window]).count == 2)
        for id in ["c1.1", "c1.2"] { await #expect(throws: (any Error).self) { try await control.press(id) } }
        #expect(!shown.written.contains("\r"))
    }

    @Test(.timeLimit(.minutes(1))) func aProgramThatTakesTheMouseIsClicked() async throws {
        let shown = try await Shown()
        defer { shown.close() }
        shown.show("\u{1b}[?1000h\u{1b}[?1006hfirst\nsecond button")
        _ = shown.mouse.take()
        let control = TerminalControl()
        _ = await control.look(in: [shown.window])
        try await control.click("c1", x: 0.5, y: 0.5, words: "second")
        try await Task.sleep(for: .milliseconds(50))
        // Row 2, pressed and let go.
        let sent = shown.mouse.take()
        #expect(sent.contains(";2M") && sent.contains(";2m"), "\(sent.debugDescription)")
        #expect(shown.written.isEmpty)
    }

    // MARK: A page

    @Test func aQueuedDictationCannotFollowFocusToAnotherFieldInTheSamePage() async throws {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.loadHTMLString("<input><input><input type=password>", baseURL: nil)
        for _ in 0..<200 where view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        func focus(_ index: Int) async throws -> String? {
            _ = try await view.evaluateJavaScript("document.querySelectorAll('input')[\(index)].focus()")
            return try await view.evaluateJavaScript(VoiceDictation.focusedField, in: nil, contentWorld: .defaultClient) as? String
        }
        let first = try #require(try await focus(0))
        let second = try #require(try await focus(1))
        #expect(first != second)
        let insert = VoiceDictation.insert("private", field: first)
        #expect(try await view.evaluateJavaScript(insert, in: nil, contentWorld: .defaultClient) as? Bool == false)
        #expect(try await view.evaluateJavaScript("document.activeElement.value") as? String == "")
        #expect(try await focus(2) == nil)
        #expect(try await focus(0) == first)
        #expect(try await view.evaluateJavaScript(insert, in: nil, contentWorld: .defaultClient) as? Bool == true)
        #expect(try await view.evaluateJavaScript("document.activeElement.value") as? String == "private")
    }

    @Test(.timeLimit(.minutes(1))) func aPlaceInAChatsPictureIsClickedByItsWords() async throws {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        view.loadHTMLString("""
        <body style="margin:0"><button style="position:absolute;left:10px;top:10px" onclick="document.title='first'">Open file</button>
        <button style="position:absolute;left:10px;top:200px" onclick="document.title='second'">Open file</button>
        <button style="position:absolute;left:200px;top:10px;width:40px;height:40px" aria-label="Copy" onclick="document.title='icon'"></button>
        <p style="position:absolute;left:200px;top:100px" onclick="document.title='words'">words</p></body>
        """, baseURL: nil)
        for _ in 0..<200 where view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let script = { (x: Double, y: Double, words: String) in
            try await view.evaluateJavaScript(WebControl.click(x: x, y: y, words: words), in: nil, contentWorld: .defaultClient) as? Bool
        }
        // A little off the second: the nearest with those words.
        #expect(try await script(0.1, 0.6, "open file") == true)
        #expect(try await view.evaluateJavaScript("document.title") as? String == "second")
        #expect(try await script(0.1, 0.06, "open file") == true)
        #expect(try await view.evaluateJavaScript("document.title") as? String == "first")
        // Other words are there by now: nothing is clicked, with those named or with none.
        #expect(try await script(0.1, 0.06, "gone by now") == false)
        #expect(try await script(0.1, 0.06, "") == false)
        #expect(try await view.evaluateJavaScript("document.title") as? String == "first")
        // An icon has no words to name.
        #expect(try await script(0.55, 0.1, "") == true)
        #expect(try await view.evaluateJavaScript("document.title") as? String == "icon")
        #expect(try await script(0.52, 0.4, "words") == true)
        #expect(try await view.evaluateJavaScript("document.title") as? String == "words")
        #expect(try await script(0.95, 0.95, "") == false)
    }

    // MARK: Pictures

    @Test(.timeLimit(.minutes(1))) func aPictureIsOfTheViewAloneAndGoesOnceAnswered() async throws {
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { window.contentView = nil; window.close() }
        view.loadHTMLString("<body style='background:#ff0000'></body>", baseURL: nil)
        for _ in 0..<200 where view.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let picture = try #require(await VoicePictures.take([("w1", view)]).first)
        #expect(picture.id == "w1" && picture.width == 400 && picture.height == 300)
        #expect(picture.file.pathExtension == "jpg" && picture.file.deletingLastPathComponent().lastPathComponent == "CascadeVoice")
        let image = try #require(CIImage(contentsOf: picture.file))
        #expect(image.extent.size == CGSize(width: 400, height: 300))
        VoicePictures.remove([picture])
        #expect(!FileManager.default.fileExists(atPath: picture.file.path))
        // What has nothing drawn gives none.
        #expect(await VoicePictures.take([("c1", NSView(frame: view.frame))]).isEmpty)
    }
}
