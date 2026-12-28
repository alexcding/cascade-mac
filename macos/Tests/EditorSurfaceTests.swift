import AppKit
import XCTest
@testable import Cascade

/// A file in the editor, in a window and worked as a person works it (`RuneEditorSurface`). How it edits and draws are the crate's
/// own tests (`crates/cascade-chat-view/src/editor_tests.rs`). `CASCADE_CHAT_SHOTS=<folder>` keeps pictures.
final class EditorSurfaceTests: XCTestCase {
    /// Before the first shared view of the run, which loads the library.
    @MainActor override func setUp() async throws { OpenPullRequestTests.useLibrary() }

    @MainActor private struct Shown {
        let surface: RuneEditorSurface, window: NSWindow, canvas: EditorCanvas, page: EditorPage
        var text: String { page.text }
        func press(_ characters: String, code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) throws {
            canvas.keyDown(with: try Self.event(window, characters, code, flags))
        }
        static func event(_ window: NSWindow, _ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                           context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
    }
    @MainActor private func open(_ text: String, _ path: String = "/tmp/Fixture.swift", readOnly: Bool = false, prepare: (RuneEditorSurface) -> Void = { _ in }) async throws -> Shown {
        guard ChatTranscript.available else { throw XCTSkip("The chat view was not built.") }
        _ = NSApplication.shared
        let surface = RuneEditorSurface()
        prepare(surface)
        try await surface.load(.init(content: text, readOnly: readOnly, revision: String(repeating: "a", count: 64)), path: path)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let frame = try XCTUnwrap(surface.view as? EditorFrame)
        window.contentView = frame
        window.showAside()
        frame.layoutSubtreeIfNeeded()
        addTeardownBlock { @MainActor in surface.dispose(); window.close() }
        try await ChatTranscriptTests.until { frame.page.view?.window === window && frame.page.place(of: NSRange(location: 0, length: 0)) != nil }
        frame.takeKeyboard()
        return Shown(surface: surface, window: window, canvas: try XCTUnwrap(frame.page.view as? EditorCanvas), page: frame.page)
    }

    @MainActor func testItEditsAndTracksWhatWasSaved() async throws {
        var told: [Bool] = []
        let shown = try await open("let title = \"Unicode 🦊\"\n") { $0.changed = { told.append($0) } }
        let first = try await shown.surface.snapshot(freeze: false)
        XCTAssertEqual(first.content, "let title = \"Unicode 🦊\"\n")
        XCTAssertFalse(first.dirty)
        XCTAssertTrue(shown.window.firstResponder === shown.canvas)

        try shown.press("\u{F701}", code: 125, .command) // ⌘↓
        try shown.press("x")
        let edited = try await shown.surface.snapshot(freeze: true)
        XCTAssertEqual(edited.content, "let title = \"Unicode 🦊\"\nx")
        XCTAssertTrue(edited.dirty)
        try shown.press("y")
        XCTAssertFalse(shown.text.contains("y"), "frozen while the save is on its way")
        let left = try await shown.surface.acknowledge(version: edited.version)
        XCTAssertFalse(left)
        try await shown.surface.unfreeze()
        try shown.press("y")
        XCTAssertTrue(shown.text.hasSuffix("xy"))
        XCTAssertTrue(shown.page.edit(.undo))
        XCTAssertFalse(shown.page.dirty, "undone to what is on disk")
        try await ChatTranscriptTests.until { told.first == true && told.last == false }

        shown.surface.dispose()
        XCTAssertNil(shown.surface.view)
        do { _ = try await shown.surface.snapshot(freeze: false); XCTFail("it is gone") } catch {}
    }

    @MainActor func testTheKeysOfAMac() async throws {
        let shown = try await open("one two three\nfour\n", "/tmp/a.txt")
        try shown.press("\u{F703}", code: 124, .option) // ⌥→
        XCTAssertEqual(shown.page.selection, NSRange(location: 3, length: 0))
        try shown.press("\u{F703}", code: 124, [.option, .shift])
        XCTAssertEqual(shown.page.selection, NSRange(location: 3, length: 4))
        try shown.press("\u{7F}", code: 51)
        XCTAssertEqual(shown.text, "one three\nfour\n")
        try shown.press("k", code: 40, .control) // ⌃K, to the line's end
        XCTAssertEqual(shown.text, "one\nfour\n")
        try shown.press("\r", code: 36)
        XCTAssertEqual(shown.text, "one\n\nfour\n")
        // What voice control types, without a key press.
        shown.canvas.insertText("hi there")
        XCTAssertEqual(shown.text, "one\nhi there\nfour\n")
        // An accent chosen from the keys held down replaces its letter.
        shown.canvas.insertText("é", replacementRange: NSRange(location: 6, length: 1))
        XCTAssertEqual(shown.text, "one\nhiéthere\nfour\n")
        // Composed text is not the file's until it is chosen.
        shown.canvas.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(shown.canvas.hasMarkedText())
        shown.canvas.insertText("你", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertFalse(shown.canvas.hasMarkedText())
        XCTAssertEqual(shown.text, "one\nhié你there\nfour\n")
    }

    @MainActor func testCopyCutPasteAndSelectAllWorkFromTheEditMenu() async throws {
        let board = NSPasteboard.withUniqueName(), general = SharedView.pasteboard
        SharedView.pasteboard = board
        addTeardownBlock { @MainActor in SharedView.pasteboard = general; board.releaseGlobally() }
        let shown = try await open("one two", "/tmp/a.txt")
        let host = try XCTUnwrap(shown.canvas.superview as? ChatSurfaceHost)
        host.selectAll(nil)
        XCTAssertEqual(shown.page.selection, NSRange(location: 0, length: 7))
        shown.page.selection = NSRange(location: 0, length: 4)
        host.cut(nil)
        try await ChatTranscriptTests.until { board.string(forType: .string) == "one " }
        XCTAssertEqual(shown.text, "two")
        try shown.press("\u{F703}", code: 124, .command)
        host.paste(nil)
        XCTAssertEqual(shown.text, "twoone ")
        host.undo(nil)
        XCTAssertEqual(shown.text, "two")
        host.redo(nil)
        XCTAssertEqual(shown.text, "twoone ")
        shown.page.selection = NSRange(location: 0, length: 3)
        XCTAssertTrue(shown.canvas.tryToPerform(#selector(NSText.delete(_:)), with: nil))
        XCTAssertEqual(shown.text, "one ")
        XCTAssertTrue(shown.canvas.tryToPerform(#selector(NSText.delete(_:)), with: nil))
        XCTAssertEqual(shown.text, "one ", "nothing is selected")
        XCTAssertTrue(shown.canvas.tryToPerform(#selector(NSTextView.pasteAsPlainText(_:)), with: nil))
        XCTAssertEqual(shown.text, "one one ")
    }

    /// What an input method asks to replace while it composes is in what it composes, not in the file.
    @MainActor func testComposingReplacesNothingElse() async throws {
        let shown = try await open("one two", "/tmp/a.txt"), none = NSRange(location: NSNotFound, length: 0)
        shown.page.selection = NSRange(location: 7, length: 0)
        shown.canvas.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: none)
        shown.canvas.setMarkedText("你", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: 0, length: 2))
        shown.canvas.insertText("你好", replacementRange: NSRange(location: 0, length: 1))
        XCTAssertEqual(shown.text, "one two你好")
    }

    @MainActor func testAReadOnlyFileIsReadAndCopiedOnly() async throws {
        let shown = try await open("one", readOnly: true)
        try shown.press("x")
        shown.canvas.insertText("y")
        XCTAssertFalse(EditorFinderClient(page: shown.page).isEditable)
        XCTAssertEqual(shown.text, "one")
        XCTAssertTrue(shown.page.edit(.selectAll) && shown.page.hasSelection)
        try await shown.surface.unfreeze()
        XCTAssertFalse(shown.page.writable, "read-only is the file's, not a save's")
    }

    @MainActor func testItGoesToALineAndTheFindBarMarksAndReplaces() async throws {
        let text = (1...400).map { "line \($0)\n" }.joined()
        let shown = try await open(text, "/tmp/a.txt")
        shown.surface.focus(line: 300, column: 6)
        XCTAssertEqual((text as NSString).substring(from: shown.page.selection.location).prefix(3), "300")
        try await ChatTranscriptTests.until { shown.page.place(of: shown.page.selection).map { $0.minY > 0 && $0.maxY < 360 } == true }

        let frame = try XCTUnwrap(shown.surface.view as? EditorFrame)
        shown.surface.find()
        try await ChatTranscriptTests.until { frame.isFindBarVisible && frame.findBarView?.superview === frame }
        frame.layoutSubtreeIfNeeded()
        let bar = try XCTUnwrap(frame.findBarView)
        XCTAssertGreaterThan(bar.frame.height, 10)
        XCTAssertEqual(shown.canvas.superview?.frame.minY, bar.frame.maxY, "the text is under the bar, not behind it")
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] {
            try await ChatTranscriptTests.events(for: .milliseconds(400))
            try ChatTranscriptTests.picture(of: shown.window, to: folder, "editor-find.png")
        }
        shown.canvas.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(frame.isFindBarVisible)
        XCTAssertTrue(shown.window.firstResponder === shown.canvas)

        // Replace All, whichever way round the ranges come, is one step to undo.
        let client = EditorFinderClient(page: shown.page)
        let ranges = [NSRange(location: 7, length: 4), NSRange(location: 0, length: 4)].map { NSValue(range: $0) }
        XCTAssertFalse(client.shouldReplaceCharacters(inRanges: ranges, with: ["row"]))
        XCTAssertTrue(shown.text.hasPrefix("row 1\nrow 2\nline 3"))
        XCTAssertTrue(shown.page.edit(.undo))
        XCTAssertEqual(shown.text, text)
    }

    @MainActor func testItTakesTheThemeAndTheFontAndFollowsTheAppearance() async throws {
        let shown = try await open("import Foundation\n\n// A fox\nfunc greet(name: String) -> Int {\n    print(\"hello 🦊 你好\")\n    return 42\n}\n") {
            $0.setStyle(EditorStyle(darkTheme: "Dracula", lightTheme: "Solarized Light"))
        }
        func paper() throws -> [Int] {
            shown.window.displayIfNeeded()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("editor-shots-\(ProcessInfo.processInfo.processIdentifier)").path
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: folder) }
            try ChatTranscriptTests.picture(of: shown.window, to: folder, "one")
            let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: URL(fileURLWithPath: folder + "/one"))))
            // The picture is in the display's colours.
            let one = try XCTUnwrap(image.cgImage?.cropping(to: CGRect(x: image.pixelsWide - 60, y: image.pixelsHigh - 40, width: 1, height: 1)))
            var bytes = [UInt8](repeating: 0, count: 4)
            CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.draw(one, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return bytes.prefix(3).map(Int.init)
        }
        func near(_ a: [Int], _ hex: UInt32) -> Bool { zip(a, [hex >> 16 & 255, hex >> 8 & 255, hex & 255]).allSatisfy { abs($0 - Int($1)) <= 6 } }
        for (appearance, hex, name) in [(AppAppearance.dark, UInt32(0x282A36), "editor-dark.png"), (.light, 0xFDF6E3, "editor-light.png")] {
            shown.surface.setAppearance(appearance)
            var seen: [Int] = []
            for _ in 0..<30 where seen.isEmpty || !near(seen, hex) {
                try await ChatTranscriptTests.events(for: .milliseconds(100))
                seen = try paper()
            }
            XCTAssertTrue(near(seen, hex), "\(appearance): \(seen)")
            if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try ChatTranscriptTests.picture(of: shown.window, to: folder, name) }
        }
        let low = try XCTUnwrap(shown.page.place(of: NSRange(location: 20, length: 0)))
        shown.surface.setFont(CodeFont(family: "Menlo", size: 20))
        try await ChatTranscriptTests.until { (shown.page.place(of: NSRange(location: 20, length: 0))?.height ?? 0) > low.height }
    }

    /// The caret blinks a few times a second; between two of them nothing is drawn.
    @MainActor func testAnEditorAtRestDrawsOnlyItsCaret() async throws {
        let shown = try await open("one\n")
        try await ChatTranscriptTests.events(for: .milliseconds(500))
        // As in the window in front, which a test's never is.
        shown.page.library?.editorFocus(shown.page.id, true, true)
        shown.canvas.refresh()
        var asks = 0
        let link = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in MainActor.assumeIsolated { if shown.canvas.isDrawing { asks += 1 } } }
        defer { link.invalidate() }
        try await Task.sleep(for: .seconds(2))
        print("EDITOR drawing in \(asks) of 200 looks at rest")
        XCTAssertLessThan(asks, 60)
    }

    /// The old editor needed 10 to 25 ms for a width of a file like this, and minutes for a line of a megabyte.
    @MainActor func testAWidthIsQuickAndALongLineOpens() async throws {
        let long = try await open(String(repeating: "let x = 1; ", count: 91_000), "/tmp/a.js")
        try long.press("z")
        XCTAssertEqual(long.text.utf16.count, 1_001_001)
        let shown = try await open(String(repeating: "    let value = call(argument, another: argument) // and why it is so\n", count: 1_700))
        let start = ContinuousClock.now
        for step in 0..<20 { shown.canvas.superview?.superview?.setFrameSize(NSSize(width: 520 - CGFloat(step) * 6, height: 360)); shown.surface.view?.layoutSubtreeIfNeeded() }
        let each = (ContinuousClock.now - start) / 20
        print("EDITOR a width took \(each)")
        XCTAssertLessThan(each, .milliseconds(40))
    }
}
