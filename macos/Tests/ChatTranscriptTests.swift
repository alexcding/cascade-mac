import AppKit
import SwiftUI
import XCTest
@testable import Cascade

/// A chat of our own in a window: its conversation drawn by the shared chat view (`ChatTranscript`), and its message box.
/// Skipped where the app beside the tests has no library. `CASCADE_CHAT_SHOTS=<folder>` keeps pictures of it, and
/// `CASCADE_CHAT_SNAPSHOT=<file>` shows that thread snapshot in place of the fixture.
final class ChatTranscriptTests: XCTestCase {
    private typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// Before the first chat of the run, which loads the library.
    @MainActor override func setUp() async throws {
        ChatTranscript.library = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cascade.app/Contents/Frameworks/libCascadeChatView.dylib").path
    }

    @MainActor private final class Thread: ChatPageBackend {
        var thread: JSONValue
        init(_ thread: JSONValue) { self.thread = thread }
        var answers = 0
        func call(_ method: String, params: JSONValue) async throws -> JSONValue {
            if params["command"]?["type"] == "thread.approval.respond" { answers += 1 }
            return ["sequence": 1]
        }
        func providers() async throws -> JSONValue { [] }
        func snapshot(threadID: String) async throws -> JSONValue { ["snapshotSequence": 1, "thread": thread] }
    }

    /// A thread in a window of its own, with the library beside the tests, once its conversation is in place.
    @MainActor private func open(_ thread: JSONValue) async throws -> (chat: LiveChat, thread: Thread, window: NSWindow, transcript: ChatTranscript, view: NSView) {
        guard ChatTranscript.available else { throw XCTSkip("The chat view was not built.") }
        _ = NSApplication.shared
        let backend = Thread(thread)
        let chat = LiveChat(context: ChatPageContext(threadId: try XCTUnwrap(thread["id"]?.string), projectId: thread["projectId"]?.string ?? "p", cwd: "/tmp", projectName: "P"), backend: backend)
        let transcript = chat.chat.transcript
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSHostingView(rootView: LiveChatView(live: chat))
        content.sizingOptions = []
        window.contentView = content
        window.showAside()
        addTeardownBlock { @MainActor in chat.retire(); window.close() }
        try await Self.until { transcript.view?.window === window && transcript.view?.isHidden == false && transcript.foot > 40 }
        return (chat, backend, window, transcript, try XCTUnwrap(transcript.view))
    }

    /// Never by voice control or a program while nobody is there.
    @MainActor func testAnApprovalIsThePersonsToAnswer() async throws {
        let backend = Thread(["id": "t", "projectId": "p", "modelSelection": ["provider": "claudeAgent", "model": "opus"], "messages": [],
                              "activities": [["id": "a", "kind": "approval.requested", "payload": ["requestId": "r1", "requestKind": "command", "detail": "ls"]]]])
        let chat = LiveChat(context: ChatPageContext(threadId: "t", projectId: "p", cwd: "/tmp", projectName: "P"), backend: backend)
        addTeardownBlock { @MainActor in chat.retire() }
        for _ in 0..<200 where chat.permission == nil { try await Task.sleep(for: .milliseconds(10)) }
        let asked = try XCTUnwrap(chat.permission)
        await VoiceGuard.unattended { do { try await chat.decide(asked, "accept"); XCTFail("answered") } catch {} }
        XCTAssertEqual(backend.answers, 0)
        XCTAssertNotNil(chat.permission)
        VoiceGuard.personActed()
        try await chat.decide(asked, "accept")
        XCTAssertEqual(backend.answers, 1)
        XCTAssertNil(chat.permission)
    }

    private static func fixture() throws -> JSONValue {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../web/chat/test/fixtures/claude-turn-with-approval.json")
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: ProcessInfo.processInfo.environment["CASCADE_CHAT_SNAPSHOT"].map { URL(fileURLWithPath: $0) } ?? file))
        return try XCTUnwrap(read["done"]?["thread"] ?? read["thread"] ?? read["snapshot"]?["thread"])
    }

    @MainActor func testTheConversationIsDrawnBehindTheBox() async throws {
        let environment = ProcessInfo.processInfo.environment
        let (chat, _, window, transcript, view) = try await open(try Self.fixture())
        XCTAssertEqual(view.frame.size, CGSize(width: 900, height: 760))
        XCTAssertGreaterThan(transcript.foot, 40, "the message box stands over its foot")

        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        var drawn = 0
        for dark in [false, true] {
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            for _ in 0..<30 {
                try await Self.events(for: .milliseconds(200))
                let image = NSBitmapImageRep(cgImage: try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue()))
                drawn = Self.inked(image, in: view.convert(view.bounds, to: nil), of: window)
                if drawn > 200 { break }
            }
            XCTAssertGreaterThan(drawn, 200, "the conversation shows \(dark ? "dark" : "light")")
            if let folder = environment["CASCADE_CHAT_SHOTS"] {
                try await Self.events(for: .milliseconds(800))
                let image = NSBitmapImageRep(cgImage: try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue()))
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(dark ? "dark.png" : "light.png"))
            }
        }
        chat.retire()
        XCTAssertNil(transcript.view, "it goes with its chat")
    }

    /// The conversation stands right over the message box: what is sent ends at the box's right edge and what is answered starts at its left.
    @MainActor func testTheConversationIsAsWideAsTheMessageBox() async throws {
        let (chat, _, window, _, view) = try await open(try Self.fixture())
        window.setContentSize(NSSize(width: 1200, height: 900))
        try await Self.until { view.frame.width == 1200 }
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        // Clear of the marks at its left and the scroll bar at its right, and over the box.
        let edges = { () throws -> (left: CGFloat, right: CGFloat)? in
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue()))
            let scale = CGFloat(image.pixelsWide) / window.frame.width
            guard let ground = image.colorAt(x: Int(100 * scale), y: 4)?.usingColorSpace(.sRGB) else { return nil }
            var found: [Int] = []
            for y in stride(from: 4, to: Int(600 * scale), by: 2) {
                for x in Int(70 * scale)..<Int(1180 * scale) {
                    guard let here = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if abs(here.redComponent - ground.redComponent) + abs(here.greenComponent - ground.greenComponent) > 0.02 { found.append(x) }
                }
            }
            return found.min().flatMap { left in found.max().map { (CGFloat(left) / scale, CGFloat($0 + 1) / scale) } }
        }
        try await Self.events(for: .milliseconds(800))
        let found = try XCTUnwrap(try edges()), box = (1200 - ComposerMetrics.width) / 2
        XCTAssertEqual(found.left, box, accuracy: 3)
        XCTAssertEqual(found.right, 1200 - box, accuracy: 3)
        chat.retire()
    }

    /// Its page hidden, or taken off screen, a chat lets its frames go; seen again it is drawn at once, and stays.
    @MainActor func testAChatOutOfSightLetsItsFramesGo() async throws {
        let (chat, _, window, transcript, view) = try await open(try Self.fixture())
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer), page = try XCTUnwrap(window.contentView)
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        let drawn = { () throws -> Int in
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue()))
            return Self.inked(image, in: view.convert(view.bounds, to: nil), of: window)
        }
        for _ in 0..<30 where try drawn() <= 200 { try await Self.events(for: .milliseconds(200)) }
        XCTAssertGreaterThan(try drawn(), 200)
        let full = layer.drawableSize, none = CGSize(width: 1, height: 1)
        XCTAssertGreaterThanOrEqual(full.width, 900)

        XCTAssertGreaterThan(Self.frames(of: full), 0)

        // As the workspace deck hides a session's page, then as the switch to the terminal takes it out.
        let ways: [(String, away: () -> Void, back: () -> Void)] = [
            ("hidden", { page.isHidden = true }, { page.isHidden = false }),
            ("taken out", { window.contentView = nil }, { window.contentView = page }),
        ]
        // Several times each: a frame drawn while a view is put back is lost only now and then.
        for (way, away, back) in ways + Array(repeating: ways, count: 4).joined() {
            away()
            XCTAssertEqual(layer.drawableSize, none, way)
            // Told of its window meanwhile, it takes none.
            transcript.hostChanged()
            try await Self.events(for: .milliseconds(300))
            XCTAssertEqual(layer.drawableSize, none, way)
            for _ in 0..<20 where Self.frames(of: full) > 0 { try await Self.events(for: .milliseconds(100)) }
            XCTAssertEqual(Self.frames(of: full), 0, "no frame is kept while it is \(way)")
            back()
            XCTAssertEqual(layer.drawableSize, full, way)
            try await Self.events(for: .milliseconds(400))
            XCTAssertGreaterThan(try drawn(), 200, "the conversation shows again after it was \(way)")
        }
        // Back from the terminal a session's chat is put in a page made anew.
        for _ in 0..<5 {
            window.contentView = nil
            XCTAssertEqual(layer.drawableSize, none)
            try await Self.events(for: .milliseconds(300))
            let made = NSHostingView(rootView: LiveChatView(live: chat))
            made.sizingOptions = []
            window.contentView = made
            try await Self.until { view.window === window && layer.drawableSize == full }
            XCTAssertEqual(layer.drawableSize, full)
            try await Self.events(for: .milliseconds(400))
            XCTAssertGreaterThan(try drawn(), 200, "the conversation shows in a page made anew")
        }
        chat.retire()
    }

    /// Switched to, a chat is at its end from the first, wherever it was left; what was written meanwhile is gone to at once.
    @MainActor func testAChatSwitchedToOpensAtItsEnd() async throws {
        let (chat, thread, window, transcript, view) = try await open(try Self.long(reply: "Short."))
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        let words = { () throws -> Data in
            let image = try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue())
            let scale = CGFloat(image.width) / window.frame.width
            let part = CGRect(x: 100, y: 60, width: window.frame.width - 200, height: window.frame.height - transcript.foot - 100)
            return try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(image.cropping(to: part.applying(.init(scaleX: scale, y: scale))))).tiffRepresentation)
        }
        // How many places the page is seen at while it goes to what came.
        let places = { () async throws -> Int in
            var seen: [Data] = []
            let end = ContinuousClock.now + .milliseconds(900)
            while ContinuousClock.now < end {
                try await Self.events(for: .milliseconds(10))
                let now = try words()
                if seen.last != now { seen.append(now) }
            }
            return seen.count
        }
        let reply = { (lines: Int) in try Self.long(reply: "Short." + (0..<lines).map { "\n\nMore, line \($0)." }.joined()) }
        try await Self.events(for: .milliseconds(2500))
        XCTAssertTrue(chat.chat.atEnd)
        thread.thread = try reply(4); chat.changed()
        let glided = try await places()

        try Self.wheel(view, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), by: 900)
        try await Self.until { !chat.chat.atEnd }
        XCTAssertFalse(chat.chat.atEnd)
        window.contentView = nil
        try await Self.events(for: .milliseconds(300))
        let made = NSHostingView(rootView: LiveChatView(live: chat))
        made.sizingOptions = []
        window.contentView = made
        try await Self.until { chat.chat.atEnd && view.window === window && view.frame.width == 900 }
        XCTAssertTrue(chat.chat.atEnd, "it is not where it was left")
        thread.thread = try reply(8); chat.changed()
        let landed = try await places()
        XCTAssertTrue(chat.chat.atEnd)
        XCTAssertGreaterThan(glided, 6, "a reply followed is glided after")
        XCTAssertLessThanOrEqual(landed, 4, "one switched to is not")
    }

    /// The pane beside it maximized and put back is no switch: the reader's place is kept.
    @MainActor func testAChatFoldedForThePaneKeepsItsPlace() async throws {
        let (chat, _, window, _, view) = try await open(try Self.long(reply: "Short."))
        let page = try XCTUnwrap(window.contentView), layer = try XCTUnwrap(view.layer as? CAMetalLayer)
        window.contentView = nil
        let split = NSSplitViewController(), screen = NSViewController(), pane = NSViewController()
        screen.view = page; pane.view = NSView()
        for each in [screen, pane] { split.addSplitViewItem(NSSplitViewItem(viewController: each)) }
        split.splitViewItems[0].minimumThickness = 500; split.splitViewItems[0].canCollapse = true
        window.contentViewController = split
        window.setContentSize(NSSize(width: 900, height: 760))
        try await Self.until { view.window === window && view.frame.width >= 500 && chat.chat.atEnd }
        try await Self.events(for: .milliseconds(500))
        try Self.wheel(view, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), by: 900)
        try await Self.until { !chat.chat.atEnd }
        XCTAssertFalse(chat.chat.atEnd)
        split.splitViewItems[0].isCollapsed = true
        try await Self.events(for: .milliseconds(300))
        XCTAssertEqual(layer.drawableSize, CGSize(width: 1, height: 1), "folded, it is out of sight")
        split.splitViewItems[0].isCollapsed = false
        try await Self.events(for: .milliseconds(800))
        XCTAssertGreaterThan(layer.drawableSize.width, 500)
        XCTAssertFalse(chat.chat.atEnd, "it is where it was left")
    }

    /// The reader scrolls, goes back to the end, selects and copies, and opens a link; a reply that grows is followed.
    @MainActor func testTheReaderWorksTheConversation() async throws {
        // Never the person's own clipboard.
        let copied = NSPasteboard(name: .init("cascade-chat-transcript-tests"))
        copied.clearContents()
        ChatTranscript.pasteboard = copied
        addTeardownBlock { @MainActor in ChatTranscript.pasteboard = .general }
        let (chat, thread, window, transcript, view) = try await open(try Self.long(reply: "[A link that is all of this line](https://example.com/a)"))
        var said: [JSONValue] = [], opened: [URL] = []
        let tell = transcript.tell
        transcript.tell = { said.append($0); tell($0) }
        chat.onEvent = { if case .openLink(let url) = $0 { opened.append(url) } }
        let atEnd = { said.last { $0["kind"] == "atEnd" }?["atEnd"]?.bool }
        try await Self.events(for: .milliseconds(500))
        // Where the conversation ends: over the message box.
        let foot = view.convert(NSPoint(x: view.bounds.minX + 120, y: view.isFlipped ? view.bounds.maxY - transcript.foot - 8 : view.bounds.minY + transcript.foot + 8), to: nil)

        for up in stride(from: CGFloat(0), to: 120, by: 6) where opened.isEmpty {
            try await Self.click(window, view, [NSPoint(x: foot.x, y: foot.y + up)])
        }
        XCTAssertEqual(opened.first?.absoluteString, "https://example.com/a")

        try Self.wheel(view, at: NSPoint(x: foot.x, y: foot.y + 200), by: 900)
        try await Self.until { atEnd() == false }
        XCTAssertEqual(atEnd(), false)
        XCTAssertFalse(chat.chat.atEnd, "the button to the end shows")

        try await Self.click(window, view, stride(from: CGFloat(206), to: 386, by: 9).map { NSPoint(x: foot.x + $0 / 2, y: foot.y + $0) })
        XCTAssertTrue(window.firstResponder === view, "a press in the conversation gives it the keyboard, not \(String(describing: window.firstResponder))")
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try Self.picture(of: window, to: folder, "selected.png") }
        // As Edit → Copy asks for it: the first of the view and what is behind it that can.
        XCTAssertTrue(window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil) == true)
        try await Self.events(for: .milliseconds(200))
        XCTAssertTrue(copied.string(forType: .string)?.contains("It has a second paragraph too.") == true)

        transcript.toEnd()
        try await Self.until { atEnd() == true }
        XCTAssertEqual(atEnd(), true)

        // A message sent is gone to from anywhere.
        try Self.wheel(view, at: NSPoint(x: foot.x, y: foot.y + 200), by: 900)
        try await Self.until { atEnd() == false }
        thread.thread = try Self.long(reply: "Short.", asked: "And one more?"); chat.changed()
        try await Self.until { atEnd() == true }
        XCTAssertEqual(atEnd(), true)
        thread.thread = try Self.long(reply: "Short."); chat.changed()
        try await Self.events(for: .milliseconds(500))

        // It grows by several windows, a piece at a time, and its end stays in view.
        said = []
        for length in stride(from: 5, through: 60, by: 5) {
            let reply = (1...length).map { "Line \($0) of a reply that is still being written." }.joined(separator: "\n\n")
            thread.thread = try Self.long(reply: reply, writing: length < 60); chat.changed()
            try await Self.events(for: .milliseconds(150))
        }
        try await Self.events(for: .milliseconds(1500))
        XCTAssertFalse(said.contains { $0["atEnd"] == false }, "it was followed all the way")
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try Self.picture(of: window, to: folder, "grown.png") }

        // Another zoom is another size of the text, and the end is still the end.
        transcript.setZoom(1.25)
        try await Self.events(for: .milliseconds(1200))
        XCTAssertFalse(said.contains { $0["atEnd"] == false })
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try Self.picture(of: window, to: folder, "zoomed.png") }
    }

    /// What a press opens stays where it was pressed though the page was at its end; closed again, the end is followed as before.
    @MainActor func testWhatIsOpenedAtTheEndStaysInView() async throws {
        guard case .object(var long) = try Self.long(reply: "Done.") else { return XCTFail() }
        let output = (1...80).map { "line \($0)" }.joined(separator: "\n")
        long["activities"] = [["id": "run", "kind": "tool.completed", "turnId": "t19", "createdAt": long["latestTurn"]?["startedAt"] ?? .null,
                               "payload": ["itemType": "command_execution", "status": "completed", "data": ["toolCallId": "run", "toolName": "Bash", "input": ["command": "make"], "result": .string(output)]]]]
        if case .object(var turn)? = long["latestTurn"] { turn["completedAt"] = .null; long["latestTurn"] = .object(turn) }
        if case .object(var session)? = long["session"] { session["status"] = "running"; session["activeTurnId"] = "t19"; long["session"] = .object(session) }
        let (_, _, window, transcript, view) = try await open(.object(long))
        var said: [JSONValue] = []
        let tell = transcript.tell
        transcript.tell = { said.append($0); tell($0) }
        let atEnd = { said.last { $0["kind"] == "atEnd" }?["atEnd"]?.bool }, pressed = { said.filter { $0["kind"] == "toggle" }.count }
        try await Self.events(for: .milliseconds(500))
        let foot = view.convert(NSPoint(x: view.bounds.minX + 120, y: view.isFlipped ? view.bounds.maxY - transcript.foot - 8 : view.bounds.minY + transcript.foot + 8), to: nil)
        // The run's line, over the reply; what is under it, if anything opens there, is no bigger than the page.
        var at = foot
        for up in stride(from: CGFloat(0), to: 300, by: 8) where pressed() == 0 {
            at = NSPoint(x: foot.x, y: foot.y + up)
            try await Self.click(window, view, [at])
        }
        XCTAssertEqual(pressed(), 1)
        try await Self.until { atEnd() == false }
        XCTAssertEqual(atEnd(), false, "the page went after what was opened")
        try await Self.events(for: .milliseconds(600))
        XCTAssertEqual(atEnd(), false)
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try Self.picture(of: window, to: folder, "opened.png") }
        // It is still under the pointer.
        try await Self.click(window, view, [at])
        XCTAssertEqual(pressed(), 2)
        try await Self.until { atEnd() == true }
        XCTAssertEqual(atEnd(), true)
    }

    /// A long conversation opens with its end alone, and what is read stays where it is when the rest has come over it.
    @MainActor func testEarlierMessagesComeOverWhatIsRead() async throws {
        let (chat, thread, window, transcript, view) = try await open(try Self.long(reply: "Short.", from: 8))
        var away = false
        let tell = transcript.tell
        transcript.tell = { if $0["kind"] == "atEnd" { away = $0["atEnd"] == false }; tell($0) }
        try await Self.events(for: .milliseconds(500))
        try Self.wheel(view, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), by: 250)
        try await Self.until { away }
        XCTAssertTrue(away)
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        // The words alone: the bars beside them and the scroll bar tell of a longer conversation.
        let words = { () throws -> Data in
            let image = try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue())
            let scale = CGFloat(image.width) / window.frame.width
            let part = CGRect(x: view.frame.minX + 100, y: view.frame.minY + 60, width: view.frame.width - 200, height: view.frame.height - transcript.foot - 160)
            let cut = try XCTUnwrap(image.cropping(to: part.applying(.init(scaleX: scale, y: scale))))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: cut).tiffRepresentation)
        }
        try await Self.events(for: .milliseconds(2500))
        let before = try words()
        XCTAssertEqual(before, try words())
        thread.thread = try Self.long(reply: "Short."); chat.changed()
        try await Self.events(for: .milliseconds(1500))
        XCTAssertEqual(before, try words(), "nothing moved")
        // They are there, over it.
        try Self.wheel(view, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), by: 500)
        try await Self.events(for: .milliseconds(1500))
        XCTAssertNotEqual(before, try words())
    }

    /// Twenty messages with their answers, or those from `first`, the last one's being `reply`.
    private static func long(reply: String, writing: Bool = false, asked: String? = nil, from first: Int = 0) throws -> JSONValue {
        guard case .object(var thread) = try fixture() else { throw CocoaError(.coderReadCorrupt) }
        let at = { (n: Int) in JSONValue.string(String(format: "2026-10-05T17:%02d:00.000Z", n)) }
        var messages: [JSONValue] = []
        for n in first..<20 {
            messages.append(["id": .string("q\(n)"), "role": "user", "text": .string("Question \(n)?"), "attachments": [], "turnId": .null, "streaming": false, "source": "native", "createdAt": at(2 * n), "updatedAt": at(2 * n)])
            let text = n == 19 ? reply : "This is answer \(n), with enough words in it to be selected from.\n\nIt has a second paragraph too."
            messages.append(["id": .string("a\(n)"), "role": "assistant", "text": .string(text), "attachments": [], "turnId": .string("t\(n)"), "streaming": .bool(writing && n == 19), "source": "native",
                             "createdAt": at(2 * n + 1), "updatedAt": at(2 * n + 1)])
        }
        if let asked { messages.append(["id": "asked", "role": "user", "text": .string(asked), "attachments": [], "turnId": .null, "streaming": false, "source": "native", "createdAt": at(41), "updatedAt": at(41)]) }
        thread["messages"] = .array(messages)
        thread["activities"] = []; thread["proposedPlans"] = []; thread["checkpoints"] = []
        thread["latestTurn"] = ["turnId": "t19", "state": writing ? "running" : "completed", "requestedAt": at(38), "startedAt": at(38), "completedAt": writing ? .null : at(40), "assistantMessageId": "a19"]
        if case .object(var session)? = thread["session"] {
            session["status"] = writing ? "running" : "ready"; session["activeTurnId"] = writing ? "t19" : .null
            thread["session"] = .object(session)
        }
        return .object(thread)
    }

    /// How many pictures of this size the process pays for, a layer's frames among them: one macOS may take costs nothing.
    private static func frames(of size: CGSize) -> Int {
        // A row is a little longer than its pixels.
        let bytes = Int(size.width * size.height) * 4, sizes = bytes...(bytes + bytes / 20)
        var address: mach_vm_address_t = 0, found = 0
        while true {
            var length: mach_vm_size_t = 0, depth: natural_t = 1024
            var info = vm_region_submap_info_64()
            var count = mach_msg_type_number_t(MemoryLayout<vm_region_submap_info_64>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: Int32.self, capacity: Int(count)) { mach_vm_region_recurse(mach_task_self_, &address, &length, &depth, $0, &count) }
            }
            guard result == KERN_SUCCESS else { return found }
            if info.user_tag == UInt32(VM_MEMORY_IOSURFACE), sizes.contains(Int(length)) {
                var state = VM_PURGABLE_NONVOLATILE
                // Reads its state and changes nothing.
                if mach_vm_purgable_control(mach_task_self_, address, VM_PURGABLE_GET_STATE, &state) != KERN_SUCCESS || state & VM_PURGABLE_STATE_MASK == VM_PURGABLE_NONVOLATILE { found += 1 }
            }
            address += length
        }
    }

    /// A press at the first of `points`, dragged over the rest and let go, told to the window alone: the pointer stays where it is.
    @MainActor static func click(_ window: NSWindow, _ view: NSView, _ points: [NSPoint]) async throws {
        let send = { (type: NSEvent.EventType, at: NSPoint) in
            guard let event = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                 eventNumber: 0, clickCount: 1, pressure: 1) else { return }
            switch type {
            // Through the window, which is what gives a view the keyboard.
            case .leftMouseDown: window.sendEvent(event)
            case .leftMouseDragged: view.mouseDragged(with: event)
            default: view.mouseUp(with: event)
            }
        }
        send(.leftMouseDown, points[0])
        for point in points.dropFirst() { try await events(for: .milliseconds(40)); send(.leftMouseDragged, point) }
        try await events(for: .milliseconds(40))
        send(.leftMouseUp, points[points.count - 1])
        try await events(for: .milliseconds(60))
    }

    /// A turn of the wheel over `point` of the window. An event made here has no window, so its place is the screen's.
    @MainActor static func wheel(_ view: NSView, at point: NSPoint, by: Int32) throws {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: by, wheel2: 0, wheel3: 0))
        event.location = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
    }

    @MainActor static func picture(of window: NSWindow, to folder: String, _ name: String) throws {
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue()))
        try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
    }

    @MainActor static func until(_ ready: @escaping () -> Bool) async throws {
        for _ in 0..<150 where !ready() { try await events(for: .milliseconds(100)) }
    }

    /// A while in which the app takes its events, as a running app does: a window hears only so that it is on screen.
    @MainActor static func events(for time: Duration) async throws {
        let end = ContinuousClock.now + time
        while ContinuousClock.now < end {
            while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// How many of the points looked at differ from the ground, in the upper half of `frame`.
    private static func inked(_ image: NSBitmapImageRep, in frame: CGRect, of window: NSWindow) -> Int {
        let scale = CGFloat(image.pixelsWide) / window.frame.width
        let color = { (x: CGFloat, y: CGFloat) in image.colorAt(x: Int(x * scale), y: Int((window.frame.height - y) * scale))?.usingColorSpace(.sRGB) }
        guard let ground = color(frame.maxX - 40, frame.maxY - 4) else { return 0 }
        var count = 0
        for y in stride(from: frame.midY, to: frame.maxY, by: 2) {
            for x in stride(from: frame.minX + 40, to: frame.maxX - 40, by: 2) {
                guard let here = color(x, y) else { continue }
                if abs(here.redComponent - ground.redComponent) + abs(here.greenComponent - ground.greenComponent) > 0.3 { count += 1 }
            }
        }
        return count
    }
}
