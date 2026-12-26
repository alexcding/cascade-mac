import AppKit
import SwiftUI
import XCTest
@testable import Cascade

/// A chat on its page with the conversation drawn by the shared chat view under it (`ChatTranscript`), in a window of its own.
/// Skipped where the app beside the tests has no library. `CASCADE_CHAT_SHOTS=<folder>` keeps pictures of it, and
/// `CASCADE_CHAT_SNAPSHOT=<file>` shows that thread snapshot in place of the page's fixture.
final class ChatTranscriptTests: XCTestCase {
    private typealias Capture = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?

    /// A thread's page in a window of its own, with the library beside the tests, once its conversation is in place.
    @MainActor private func open(_ thread: JSONValue) async throws -> (page: ChatPageModel, window: NSWindow, transcript: ChatTranscript, view: NSView, place: ChatTranscript.Place) {
        let library = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cascade.app/Contents/Frameworks/libCascadeChatView.dylib")
        guard FileManager.default.fileExists(atPath: library.path) else { throw XCTSkip("The chat view was not built.") }
        ChatTranscript.library = library.path
        UserDefaults.standard.set(true, forKey: ChatTranscript.settingKey)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: ChatTranscript.settingKey) }
        ChatPageAssets.useBuiltPage()
        _ = NSApplication.shared
        let snapshot: JSONValue = ["snapshotSequence": 1, "thread": thread]
        let page = ChatPageModel(context: ChatPageContext(threadId: try XCTUnwrap(thread["id"]?.string), projectId: thread["projectId"]?.string ?? "p", cwd: "/tmp", projectName: "P"),
                                 backend: TranscriptPageBackend(read: { snapshot }, respond: { _, _ in .null }))
        let transcript = try XCTUnwrap(page.transcript, "the library is there and the setting is on")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: ChatPageView(page: page).background(Theme.paneBackground))
        window.showAside()
        addTeardownBlock { @MainActor in page.retire(); window.close() }
        try await Self.until { transcript.view?.window === window && transcript.view?.isHidden == false }
        let view = try XCTUnwrap(transcript.view), place = try XCTUnwrap(transcript.place)
        XCTAssertTrue(view.window === window)
        return (page, window, transcript, view, place)
    }

    private static func fixture() throws -> JSONValue {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../web/chat/test/fixtures/claude-turn-with-approval.json")
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: ProcessInfo.processInfo.environment["CASCADE_CHAT_SNAPSHOT"].map { URL(fileURLWithPath: $0) } ?? file))
        return try XCTUnwrap(read["done"]?["thread"] ?? read["thread"] ?? read["snapshot"]?["thread"])
    }

    @MainActor func testTheConversationIsDrawnUnderThePage() async throws {
        let environment = ProcessInfo.processInfo.environment
        let (page, window, transcript, view, place) = try await open(try Self.fixture())
        XCTAssertGreaterThan(place.frame.height, 300)
        XCTAssertGreaterThan(place.foot, 40, "the message box stands over its foot")

        // The pointer is the conversation's over it, and the page's over the message box's room.
        let host = try XCTUnwrap(view.superview as? ChatPageSurfaceHost)
        let hit = { (x: CGFloat, y: CGFloat) in host.hitTest(host.convert(CGPoint(x: x, y: y), to: host.superview)) }
        XCTAssertTrue(hit(place.frame.midX, place.frame.minY + 80)?.isDescendant(of: view) == true)
        XCTAssertFalse(hit(place.frame.midX, place.frame.maxY - 10)?.isDescendant(of: view) == true)

        // Something is drawn where the page left the gap: the page itself draws nothing there.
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
        page.retire()
        XCTAssertNil(transcript.view, "it goes with its page")
    }

    /// The reader scrolls, goes back to the end, selects and copies, and opens a link; a reply that grows is followed.
    @MainActor func testTheReaderWorksTheConversation() async throws {
        // Never the person's own clipboard.
        let copied = NSPasteboard(name: .init("cascade-chat-transcript-tests"))
        copied.clearContents()
        ChatTranscript.pasteboard = copied
        addTeardownBlock { @MainActor in ChatTranscript.pasteboard = .general }
        let (page, window, transcript, view, place) = try await open(try Self.long(reply: "[A link that is all of this line](https://example.com/a)"))
        var said: [JSONValue] = [], opened: [URL] = []
        let tell = transcript.tell
        transcript.tell = { said.append($0); tell($0) }
        page.onEvent = { if case .openLink(let url) = $0 { opened.append(url) } }
        let atEnd = { said.last { $0["kind"] == "atEnd" }?["atEnd"]?.bool }
        try await Self.events(for: .milliseconds(500))
        // Where the conversation ends: over the message box, with the room Synara keeps there.
        let foot = view.convert(NSPoint(x: view.bounds.minX + 120, y: view.isFlipped ? view.bounds.maxY - place.foot - 64 : view.bounds.minY + place.foot + 64), to: nil)

        for up in stride(from: CGFloat(0), to: 60, by: 6) where opened.isEmpty {
            try await Self.click(window, view, [NSPoint(x: foot.x, y: foot.y + up)])
        }
        XCTAssertEqual(opened.first?.absoluteString, "https://example.com/a")

        try Self.wheel(view, at: NSPoint(x: foot.x, y: foot.y + 200), by: 900)
        try await Self.until { atEnd() == false && transcript.place?.over.count == 2 }
        XCTAssertEqual(atEnd(), false)
        XCTAssertEqual(transcript.place?.over.count, 2, "the page shows its button, which keeps the pointer")

        // A search is the page's to show; after it the conversation is where it was, and the button is there again.
        page.find()
        try await Self.until { transcript.place == nil }
        XCTAssertTrue(view.isHidden)
        _ = try await page.webView?.evaluateJavaScript("document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true })); 1")
        try await Self.until { transcript.place?.over.count == 2 }
        XCTAssertEqual(transcript.place?.over.count, 2)
        XCTAssertFalse(view.isHidden)

        try await Self.click(window, view, stride(from: CGFloat(150), to: 330, by: 9).map { NSPoint(x: foot.x + $0 / 2, y: foot.y + $0) })
        XCTAssertTrue(window.firstResponder === view, "a press in the conversation gives it the keyboard")
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try Self.picture(of: window, to: folder, "selected.png") }
        // As Edit → Copy asks for it: the first of the view and what is behind it that can.
        XCTAssertTrue(window.firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil) == true)
        try await Self.events(for: .milliseconds(200))
        XCTAssertTrue(copied.string(forType: .string)?.contains("It has a second paragraph too.") == true)

        page.transcript?.toEnd()
        try await Self.until { atEnd() == true && transcript.place?.over.count == 1 }
        XCTAssertEqual(atEnd(), true)

        // A message sent is gone to from anywhere.
        try Self.wheel(view, at: NSPoint(x: foot.x, y: foot.y + 200), by: 900)
        try await Self.until { atEnd() == false }
        page.receiveSnapshot(["snapshotSequence": 3, "thread": try Self.long(reply: "Short.", asked: "And one more?")])
        try await Self.until { atEnd() == true }
        XCTAssertEqual(atEnd(), true)
        page.receiveSnapshot(["snapshotSequence": 4, "thread": try Self.long(reply: "Short.")])
        try await Self.events(for: .milliseconds(500))

        // It grows by several windows, a piece at a time, and its end stays in view.
        said = []
        for length in stride(from: 5, through: 60, by: 5) {
            let reply = (1...length).map { "Line \($0) of a reply that is still being written." }.joined(separator: "\n\n")
            page.receiveSnapshot(["snapshotSequence": .number(Double(length + 1)), "thread": try Self.long(reply: reply, writing: length < 60)])
            try await Self.events(for: .milliseconds(150))
        }
        try await Self.events(for: .milliseconds(1500))
        XCTAssertFalse(said.contains { $0["atEnd"] == false }, "it was followed all the way")
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try Self.picture(of: window, to: folder, "grown.png") }

        // Another zoom of the page is another size of the text, and the end is still the end.
        page.webView?.pageZoom = 1.25
        transcript.setZoom(1.25)
        try await Self.events(for: .milliseconds(1200))
        XCTAssertFalse(said.contains { $0["atEnd"] == false })
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try Self.picture(of: window, to: folder, "zoomed.png") }
    }

    /// A long conversation opens with its end alone, and what is read stays where it is when the rest has come over it.
    @MainActor func testEarlierMessagesComeOverWhatIsRead() async throws {
        let (page, window, transcript, view, place) = try await open(try Self.long(reply: "Short.", from: 8))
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
            let part = CGRect(x: place.frame.minX + 100, y: place.frame.minY + 60, width: place.frame.width - 200, height: place.frame.height - place.foot - 160)
            let cut = try XCTUnwrap(image.cropping(to: part.applying(.init(scaleX: scale, y: scale))))
            return try XCTUnwrap(NSBitmapImageRep(cgImage: cut).tiffRepresentation)
        }
        try await Self.events(for: .milliseconds(2500))
        let before = try words()
        XCTAssertEqual(before, try words())
        page.receiveSnapshot(["snapshotSequence": 2, "thread": try Self.long(reply: "Short.")])
        try await Self.events(for: .milliseconds(1500))
        XCTAssertEqual(before, try words(), "nothing moved")
        // They are there, over it.
        try Self.wheel(view, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), by: 500)
        try await Self.events(for: .milliseconds(1500))
        XCTAssertNotEqual(before, try words())
    }

    /// A page kept across chats goes by the setting as each opens, and a view closed before it was made leaves nothing.
    @MainActor func testAKeptPageFollowsTheSetting() async throws {
        let (first, _, transcript, _, _) = try await open(try Self.fixture())
        first.retire()
        XCTAssertNil(transcript.view)
        let host = ChatPageHost()
        addTeardownBlock { @MainActor in host.close() }
        let chat = { (id: String) in
            ChatPageModel(context: ChatPageContext(threadId: id, projectId: "p", cwd: "/tmp", projectName: "P"), backend: TranscriptPageBackend(read: { .null }, respond: { _, _ in .null }), page: host)
        }
        let on = chat("a")
        XCTAssertNotNil(on.transcript)
        UserDefaults.standard.set(false, forKey: ChatTranscript.settingKey)
        on.retire()
        let off = chat("b")
        XCTAssertNil(off.transcript)
        UserDefaults.standard.set(true, forKey: ChatTranscript.settingKey)
        off.retire()
        let again = chat("c")
        try await Self.until { again.transcript?.view != nil }
        // The next chat's host has the page before the last one's lets go of it, as SwiftUI does it.
        let transcript2 = try XCTUnwrap(again.transcript), view = try XCTUnwrap(transcript2.view)
        let last = ChatPageSurfaceHost(frame: NSRect(x: 0, y: 0, width: 600, height: 400)), next = ChatPageSurfaceHost(frame: last.frame)
        last.show(host.webView, transcript: transcript2)
        next.show(host.webView, transcript: transcript2)
        last.show(nil)
        transcript2.setPlace(ChatTranscript.Place(["x": 0, "y": 0, "width": 600, "height": 400]))
        XCTAssertFalse(view.superview === next && !view.isHidden, "nothing shows before the chat's own conversation is there")
        transcript2.show("[]", keep: 0, thread: "c", folder: "/tmp")
        XCTAssertTrue(view.superview === next && !view.isHidden)
        again.retire()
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

    /// A press at the first of `points`, dragged over the rest and let go, told to the window alone: the pointer stays where it is.
    @MainActor private static func click(_ window: NSWindow, _ view: NSView, _ points: [NSPoint]) async throws {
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
    @MainActor private static func wheel(_ view: NSView, at point: NSPoint, by: Int32) throws {
        let event = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: by, wheel2: 0, wheel3: 0))
        event.location = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.height ?? 0) - point.y)
        view.scrollWheel(with: try XCTUnwrap(NSEvent(cgEvent: event)))
    }

    @MainActor private static func picture(of window: NSWindow, to folder: String, _ name: String) throws {
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue()))
        try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
    }

    @MainActor private static func until(_ ready: () -> Bool) async throws {
        for _ in 0..<150 where !ready() { try await events(for: .milliseconds(100)) }
    }

    /// A while in which the app takes its events, as a running app does: a window hears only so that it is on screen.
    @MainActor private static func events(for time: Duration) async throws {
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
