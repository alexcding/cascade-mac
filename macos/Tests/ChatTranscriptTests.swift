import AppKit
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
        /// Reads from its end, `first` messages of it at first and all once older ones are wanted.
        var part: JSONValue?
        var parts: [ChatPart] = []
        /// As long as a real one takes to be read.
        var takes: Duration?
        /// Older ones cannot be had.
        var away = false
        func snapshot(threadID: String, part asked: ChatPart) async throws -> JSONValue {
            parts.append(asked)
            if let takes { try await Task.sleep(for: takes) }
            if away, asked.last == 10 { throw ChatRPCError(message: "away") }
            guard let part, asked.last != 10 else { return ["snapshotSequence": 1, "thread": thread, "from": "q0", "earlier": false] }
            return ["snapshotSequence": 1, "thread": part, "from": part["messages"]?.array?.first?["id"] ?? .null, "earlier": true]
        }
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
        window.contentView = LiveChatPage(chat)
        window.showInSight()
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
        let file = TestPaths.macos.appendingPathComponent("web/chat/test/fixtures/claude-turn-with-approval.json")
        let read = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: ProcessInfo.processInfo.environment["CASCADE_CHAT_SNAPSHOT"].map { URL(fileURLWithPath: $0) } ?? file))
        return try XCTUnwrap(read["done"]?["thread"] ?? read["thread"] ?? read["snapshot"]?["thread"])
    }

    @MainActor func testImagePreview() async throws {
        let name = "Account usage.png"
        let directory = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent(name)
        let bitmap: NSBitmapImageRep
        if let input = ProcessInfo.processInfo.environment["CASCADE_CHAT_PREVIEW"] {
            bitmap = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: URL(fileURLWithPath: input))))
        } else {
            bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 260, bitsPerSample: 8,
                                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                     bytesPerRow: 0, bitsPerPixel: 0))
        }
        let size = NSSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: file)
        let path = directory.lastPathComponent + "/" + name.replacingOccurrences(of: " ", with: "%20")
        let (chat, _, window, transcript, view) = try await open(try Self.long(reply: "- Results\n\n![Account usage](\(path))"))
        try await Self.events(for: .milliseconds(600))
        let foot = view.convert(NSPoint(x: 230, y: view.isFlipped ? view.bounds.maxY - transcript.foot : transcript.foot), to: nil)
        for up in stride(from: CGFloat(100), to: 320, by: 24) where chat.chat.imagePreview == nil {
            try await Self.click(window, view, [NSPoint(x: foot.x, y: foot.y + up)])
        }
        let panel = try XCTUnwrap(chat.chat.imagePreview)
        try await Self.until { panel.isVisible && panel.title == name }
        let picture = try XCTUnwrap(panel.scroll.documentView as? NSImageView)
        XCTAssertEqual(picture.image?.size, size)
        XCTAssertGreaterThan(picture.bounds.width, 0)
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] {
            panel.showInSight()
            try await Self.events(for: .milliseconds(250))
            try Self.picture(of: panel, to: folder, "preview.png")
        }
        panel.scroll.magnification = 2
        panel.cancelOperation(nil)
        XCTAssertFalse(panel.isVisible)
        transcript.told(12, "data:image/png;base64," + data.base64EncodedString())
        try await Self.until { panel.isVisible && picture.image != nil }
        XCTAssertEqual(picture.image?.size, size)
        XCTAssertEqual(panel.scroll.magnification, 1)
        panel.close()
        transcript.told(1, path)
        try await Self.until { panel.isVisible && panel.title == name }
        XCTAssertEqual(picture.image?.size, size)
        XCTAssertNil(ChatImagePreview.load(file.path, folder: "/tmp/elsewhere"))
        XCTAssertNil(ChatImagePreview.load("https://example.com/image.png", folder: "/tmp"))
        chat.retire()
        XCTAssertFalse(panel.isVisible)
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

    /// AppKit can commit a new window size before the next display-link tick.
    /// The layer must already have a drawable at the new size in that transaction.
    @MainActor func testResizeDoesNotStretchThePreviousFrame() async throws {
        let (_, _, window, _, view) = try await open(try Self.long(reply: "A line that wraps as the window narrows."))
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer)
        try await Self.events(for: .milliseconds(300))
        let scale = window.backingScaleFactor
        for size in [CGSize(width: 660, height: 620), CGSize(width: 1060, height: 800), CGSize(width: 760, height: 710)] {
            window.setContentSize(size)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(view.bounds.size, size)
            XCTAssertEqual(layer.drawableSize, CGSize(width: size.width * scale, height: size.height * scale))
            try await Self.events(for: .milliseconds(40))
        }
        // The title bar's zoom action runs outside a manual edge drag.
        window.styleMask = [.titled, .resizable]
        window.contentView?.layoutSubtreeIfNeeded()
        let original = window.frame.size
        for zoomed in [true, false] {
            window.zoom(nil)
            window.contentView?.layoutSubtreeIfNeeded()
            XCTAssertEqual(window.frame.size != original, zoomed)
            XCTAssertEqual(layer.drawableSize, view.convertToBacking(view.bounds).size)
            XCTAssertFalse(layer.presentsWithTransaction, "ordinary scrolling should stay asynchronous")
            try await Self.events(for: .milliseconds(350))
        }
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

    /// PingFang, 59 MB of it, is mapped from the system volume (`rune-fonts.patch`) and not copied into the app's memory.
    @MainActor func testChineseTextLeavesTheFontOnDisk() async throws {
        func heap() -> Int { var all = malloc_statistics_t(); malloc_zone_statistics(nil, &all); return Int(all.size_in_use) >> 20 }
        _ = try await open(try Self.long(reply: "Plain words."))
        try await Self.events(for: .milliseconds(400))
        let before = heap()
        _ = try await open(try Self.long(reply: "测试中文和表情，世界你好。"))
        try await Self.events(for: .seconds(1))
        XCTAssertLessThan(heap() - before, 40, "MB the heap grew by")
    }

    @MainActor func testIdleAndHiddenTerminalsGiveTheirFramesBack() async throws {
        // A size of its own, so no other view's frames are counted.
        let frame = NSRect(x: 0, y: 0, width: 611, height: 373)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        let view = WorkspaceTerminalView(frame: frame), state = TerminalViewState()
        state.mount(view)
        window.contentView = view
        window.showAside()
        let stream = try XCTUnwrap(view.stream)
        func write(_ lines: Range<Int>) async throws {
            for n in lines { stream.feed(Data("line \(n)\r\n".utf8)); try await Self.events(for: .milliseconds(30)) }
        }
        // No cursor, so nothing is drawn once the output ends.
        stream.feed(Data("\u{1b}[?25l".utf8))
        try await write(0..<12)
        let full = try XCTUnwrap(view.metal).drawableSize
        XCTAssertGreaterThan(Self.frames(of: full), 1)
        try await Self.events(for: .seconds(3))
        XCTAssertEqual(Self.frames(of: full), 1, "only the frame on screen stays")
        let drawn = view.submittedFrameCount
        try await write(12..<16)
        XCTAssertGreaterThan(view.submittedFrameCount, drawn, "it draws again")
        XCTAssertTrue(view.text()?.contains("line 15") == true)
        state.isSurfaceVisible = false
        try await Self.events(for: .milliseconds(300))
        XCTAssertEqual(Self.frames(of: full), 0, "a hidden one keeps none")
        state.isSurfaceVisible = true
        try await write(16..<18)
        XCTAssertNotNil(view.metal)
        XCTAssertEqual(view.metal?.drawableSize, full)
    }

    @MainActor func testIdleChatKeepsItsPictureAndResumesScrolling() async throws {
        let (chat, _, window, transcript, view) = try await open(try Self.long(reply: "At the end."))
        let layer = try XCTUnwrap(view.layer as? CAMetalLayer)
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        func ink() throws -> Int {
            let image = NSBitmapImageRep(cgImage: try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue()))
            return Self.inked(image, in: view.convert(view.bounds, to: nil), of: window)
        }
        try await Self.events(for: .milliseconds(600))
        let full = layer.drawableSize
        XCTAssertEqual(layer.maximumDrawableCount, 3)
        XCTAssertTrue(chat.chat.atEnd)
        try await Self.events(for: .seconds(3))
        XCTAssertEqual(Self.frames(of: full), 1, "only the displayed frame stays resident")
        XCTAssertGreaterThan(try ink(), 200)
        try Self.wheel(view, at: view.convert(NSPoint(x: 200, y: 280), to: nil), by: 900)
        try await Self.until { !chat.chat.atEnd }
        XCTAssertFalse(chat.chat.atEnd)
        XCTAssertGreaterThan(try ink(), 200)
        transcript.toEnd()
        try await Self.until { chat.chat.atEnd }
        XCTAssertTrue(chat.chat.atEnd)
        XCTAssertEqual(layer.drawableSize, full)
    }

    /// A display that tells when frames are shown is believed, and one that never does (Screen Sharing's) holds no frame for ever.
    func testAFrameIsShownAsFarAsItsDisplayTells() {
        let real: CGDirectDisplayID = 1, virtual: CGDirectDisplayID = 2
        var displays = DisplayTimes(), frames = FrameReports()
        func tell(_ frame: Int, _ display: CGDirectDisplayID, _ time: CFTimeInterval) {
            frames.told(frame, at: time)
            displays.told(display, at: time)
        }
        func showed(_ frame: Int, _ display: CGDirectDisplayID) -> Bool { frames.showed(frame, untimed: displays.neverTells(display)) }

        tell(1, virtual, 0); tell(2, virtual, 0)
        XCTAssertFalse(showed(2, virtual), "too few to know the display by")
        tell(3, virtual, 0)
        XCTAssertTrue(showed(3, virtual))
        XCTAssertFalse(showed(4, virtual), "given to the screen, and not told of")
        // The window goes to a real display, which skips the first frame there.
        tell(4, real, 0)
        XCTAssertFalse(showed(4, real), "what the other display did says nothing of this one")
        tell(5, real, 10)
        XCTAssertTrue(showed(5, real))
        // Covered by another window: any number of frames skipped, and the one before may be on the screen.
        for id in 6...20 { tell(id, real, 0) }
        XCTAssertFalse(showed(20, real))
        tell(21, real, 11)
        XCTAssertTrue(showed(21, real))
        // Back again, where no time is ever told.
        tell(22, virtual, 0)
        XCTAssertTrue(showed(22, virtual))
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
            let made = LiveChatPage(chat)
            window.contentView = made
            try await Self.until { view.window === window && layer.drawableSize == full }
            XCTAssertEqual(layer.drawableSize, full)
            try await Self.events(for: .milliseconds(400))
            XCTAssertGreaterThan(try drawn(), 200, "the conversation shows in a page made anew")
        }
        chat.retire()
    }

    /// Left at its end, a chat is at its end from the first when switched to; what was written meanwhile is gone to at once.
    @MainActor func testAChatSwitchedToOpensAtItsEnd() async throws {
        let (chat, thread, window, transcript, view) = try await open(try Self.long(reply: "Short."))
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        let words = { () throws -> Data in
            let image = try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue())
            let scale = CGFloat(image.width) / window.frame.width
            let part = CGRect(x: 100, y: 60, width: window.frame.width - 200, height: window.frame.height - transcript.foot - 100)
            // Compare pixels directly. Encoding a TIFF on the main actor
            // for each frame can starve the very animation being measured.
            let crop = try XCTUnwrap(image.cropping(to: part.applying(.init(scaleX: scale, y: scale))))
            let bitmap = NSBitmapImageRep(cgImage: crop)
            let pixels = try XCTUnwrap(bitmap.bitmapData)
            let row = (bitmap.pixelsWide * bitmap.bitsPerPixel + 7) / 8
            return withExtendedLifetime(bitmap) {
                // Padding after a row is not part of the rendered image.
                var bytes = Data(capacity: row * bitmap.pixelsHigh)
                for y in 0..<bitmap.pixelsHigh {
                    bytes.append(pixels.advanced(by: y * bitmap.bytesPerRow), count: row)
                }
                return bytes
            }
        }
        // How many places the page is seen at while it goes to what came.
        let places = { () async throws -> Int in
            var previous: Data?
            var seen = 0
            let end = ContinuousClock.now + .milliseconds(900)
            while ContinuousClock.now < end {
                try await Self.events(for: .milliseconds(10))
                let now = try words()
                if previous != now { seen += 1; previous = now }
            }
            return seen
        }
        let reply = { (lines: Int) in try Self.long(reply: "Short." + (0..<lines).map { "\n\nMore, line \($0)." }.joined()) }
        try await Self.events(for: .milliseconds(2500))
        XCTAssertTrue(chat.chat.atEnd)
        thread.thread = try reply(4); chat.changed()
        let glided = try await places()

        window.contentView = nil
        try await Self.events(for: .milliseconds(300))
        let made = LiveChatPage(chat)
        window.contentView = made
        try await Self.until { chat.chat.atEnd && view.window === window && view.frame.width == 900 }
        XCTAssertTrue(chat.chat.atEnd)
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
        // The split view can reopen at its minimum width on a 1× display.
        // The drawable must cover the entire reopened view, in pixels.
        XCTAssertGreaterThanOrEqual(view.bounds.width, split.splitViewItems[0].minimumThickness)
        XCTAssertEqual(layer.drawableSize, view.convertToBacking(view.bounds).size)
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

        // Start past the short second paragraph. The gap between paragraphs
        // can put the first point on that line, where a mid-word start would
        // correctly copy only part of the sentence.
        try await Self.click(window, view, stride(from: CGFloat(206), to: 386, by: 9).map { NSPoint(x: foot.x + 210, y: foot.y + $0) })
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

    /// Read from its end: what is before that is asked for once, as the reader nears it, and moves nothing.
    @MainActor func testOlderMessagesAreReadAsTheReaderNearsThem() async throws {
        guard ChatTranscript.available else { throw XCTSkip("The chat view was not built.") }
        let backend = Thread(try Self.long(reply: "Short."))
        backend.part = try Self.long(reply: "Short.", from: 8)
        let chat = LiveChat(context: ChatPageContext(threadId: "t", projectId: "p", cwd: "/tmp", projectName: "P"), backend: backend)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 400), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = LiveChatPage(chat); window.showInSight()
        addTeardownBlock { @MainActor in chat.retire(); window.close() }
        try await Self.until { chat.chat.transcript.view?.window === window && chat.chat.transcript.foot > 40 }
        try await Self.events(for: .milliseconds(1200))
        XCTAssertEqual(backend.parts, [.first], "its end is enough to open it")
        let view = try XCTUnwrap(chat.chat.transcript.view)
        for _ in 0..<12 where backend.parts.count < 2 {
            try Self.wheel(view, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), by: 200)
            try await Self.events(for: .milliseconds(100))
        }
        try await Self.events(for: .milliseconds(1500))
        XCTAssertEqual(backend.parts.dropFirst().first, ChatPart(last: 10, from: "q8"))
        XCTAssertEqual(backend.parts.count, 2, "asked once")
        XCTAssertFalse(chat.chat.atEnd)
    }

    /// The reader is at the very top before they are there: it says so over the first message, says when they could not be had, and
    /// neither that nor their coming moves what is read.
    @MainActor func testOlderMessagesOnTheirWayAreSaidAndMoveNothing() async throws {
        guard ChatTranscript.available else { throw XCTSkip("The chat view was not built.") }
        let backend = Thread(try Self.long(reply: "Short."))
        backend.part = try Self.long(reply: "Short.", from: 8)
        let chat = LiveChat(context: ChatPageContext(threadId: "t", projectId: "p", cwd: "/tmp", projectName: "P"), backend: backend)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = LiveChatPage(chat); window.showInSight()
        addTeardownBlock { @MainActor in chat.retire(); window.close() }
        let transcript = chat.chat.transcript
        try await Self.until { transcript.view?.window === window && transcript.foot > 40 }
        try await Self.events(for: .milliseconds(1200))
        XCTAssertEqual(transcript.older, .more)
        let view = try XCTUnwrap(transcript.view)
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        let shots = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"]
        /// The words under the room at the top, and a picture of all of it.
        func words(_ name: String) throws -> NSBitmapImageRep {
            let image = try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue())
            if let shots { try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shots).appendingPathComponent("older-\(name).png")) }
            let scale = CGFloat(image.width) / window.frame.width
            let part = CGRect(x: 100, y: 50, width: view.frame.width - 200, height: view.frame.height - transcript.foot - 110)
            return NSBitmapImageRep(cgImage: try XCTUnwrap(image.cropping(to: part.applying(.init(scaleX: scale, y: scale)))))
        }
        backend.takes = .milliseconds(2500); backend.away = true
        for _ in 0..<20 { try Self.wheel(view, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), by: 400) }
        try await Self.until { transcript.older == .loading }
        XCTAssertEqual(transcript.older, .loading)
        try await Self.events(for: .milliseconds(1200))
        let before = try words("loading")
        try await Self.until { transcript.older == .failed }
        try await Self.events(for: .milliseconds(300))
        XCTAssertNil(Self.difference(before, try words("failed")), "nothing moved")
        XCTAssertEqual(backend.parts.filter { $0.last == 10 }.count, 1)
        // Pressed, in the middle of its room.
        backend.away = false; backend.takes = .milliseconds(600)
        try await Self.click(window, view, [view.convert(NSPoint(x: view.bounds.midX, y: view.isFlipped ? 26 : view.bounds.height - 26), to: nil)])
        try await Self.until { transcript.older == .loading }
        try await Self.until { transcript.older == .none }
        XCTAssertEqual(transcript.older, .none, "all of it is here")
        try await Self.events(for: .milliseconds(1200))
        XCTAssertNil(Self.difference(before, try words("came")), "nor as they came")
        XCTAssertEqual(backend.parts.filter { $0.last == 10 }.count, 2)
    }

    /// Where two pictures differ, nil if they do not: the place tells what drew it. A line that stands between two of the screen's pixels
    /// is drawn at either, by how far down the page it is, so one pixel up or down is no difference; two are.
    private static func difference(_ one: NSBitmapImageRep, _ other: NSBitmapImageRep) -> String? {
        guard one.tiffRepresentation != other.tiffRepresentation else { return nil }
        guard one.pixelsWide == other.pixelsWide, one.pixelsHigh == other.pixelsHigh else { return "\(one.size) and \(other.size)" }
        func has(_ picture: NSBitmapImageRep, _ color: NSColor?, _ x: Int, _ y: Int) -> Bool {
            (max(0, y - 1)...min(picture.pixelsHigh - 1, y + 1)).contains { picture.colorAt(x: x, y: $0) == color }
        }
        var room = CGRect.null, count = 0
        for y in 0..<one.pixelsHigh {
            for x in 0..<one.pixelsWide {
                let (was, now) = (one.colorAt(x: x, y: y), other.colorAt(x: x, y: y))
                // What comes in at the very edge has nothing beyond it to be told from.
                guard was != now, y > 0, y < one.pixelsHigh - 1, !has(other, was, x, y) || !has(one, now, x, y) else { continue }
                room = room.union(CGRect(x: x, y: y, width: 1, height: 1)); count += 1
            }
        }
        return count == 0 ? nil : "\(count) pixels in \(room) of \(one.pixelsWide)x\(one.pixelsHigh)"
    }

    /// Put back in a view made anew, as the window makes one for each chat, the conversation never drops behind the message box.
    @MainActor func testAChatGoneBackToKeepsItsRoomForTheBox() async throws {
        let (chat, _, window, transcript, _) = try await open(try Self.long(reply: "Short."))
        try await Self.events(for: .milliseconds(500))
        let foot = transcript.foot
        for _ in 0..<3 {
            window.contentView = nil
            try await Self.events(for: .milliseconds(100))
            let made = LiveChatPage(chat)
            transcript.feet = []
            window.contentView = made
            try await Self.until { transcript.view?.window === window }
            try await Self.events(for: .milliseconds(300))
            XCTAssertEqual(transcript.feet, [], "it stands as it was left")
            XCTAssertEqual(transcript.foot, foot)
        }
    }

    private struct Picture: @unchecked Sendable { let at: Duration, image: CGImage }
    /// What a window shows for half a second, taken as fast as it can be.
    private nonisolated static func pictures(of window: UInt32, since start: ContinuousClock.Instant) async -> [Picture] {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return [] }
        let capture = unsafeBitCast(symbol, to: Capture.self)
        var seen: [Picture] = []
        while ContinuousClock.now - start < .milliseconds(500) {
            if let image = capture(.null, 1 << 3, window, 1)?.takeRetainedValue() { seen.append(Picture(at: ContinuousClock.now - start, image: image)) }
            try? await Task.sleep(for: .milliseconds(4))
        }
        return seen
    }
    /// From one chat to another, never opened or gone back to, the window shows one or the other all the way.
    @MainActor func testNoEmptyPageIsShownBetweenTwoChats() async throws {
        guard ChatTranscript.available else { throw XCTSkip("The chat view was not built.") }
        _ = NSApplication.shared
        var chats: [Int: ChatCoordinator] = [:]
        /// Told it is not at its end, the arrow that goes there comes up.
        var arrows = 0
        /// Made as it is first gone to, as in the app.
        let chat = { @MainActor (n: Int) throws -> ChatCoordinator in
            if let made = chats[n] { return made }
            let backend = Thread(try Self.long(reply: "The last of chat \(n)." + String(repeating: "\n\nMore.", count: n)))
            backend.takes = .milliseconds(30)
            let live = LiveChat(context: ChatPageContext(threadId: "s\(n)", projectId: "p", cwd: "/tmp", projectName: "P"), backend: backend)
            let made = ChatCoordinator(model: ChatViewModel(threadID: "s\(n)", shell: nil, projectName: "P", live: live))
            let tell = live.chat.transcript.tell
            live.chat.transcript.tell = { note in
                if note["atEnd"]?.bool == false { arrows += 1 }
                tell(note)
            }
            chats[n] = made
            return made
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let stage = ChatStage(try chat(0))
        stage.view.frame = NSRect(x: 0, y: 0, width: 900, height: 760)
        window.contentView = stage.view; window.showInSight()
        addTeardownBlock { @MainActor in chats.values.forEach { $0.retire() }; window.close() }
        try await Self.until { chats[0]!.model.live.chat.inSight }
        try await Self.events(for: .milliseconds(1000))
        for n in [1, 2, 0, 1] {
            // Taken beside the app, which is at work just when an empty page would show.
            let start = ContinuousClock.now, number = UInt32(window.windowNumber)
            let pictures = Task.detached { await Self.pictures(of: number, since: start) }
            try await Self.events(for: .milliseconds(30))
            stage.show(try chat(n))
            try await Self.events(for: .milliseconds(500))
            let seen = await pictures.value
            XCTAssertGreaterThan(seen.count, 5)
            for picture in seen {
                XCTAssertGreaterThan(Self.inked(NSBitmapImageRep(cgImage: picture.image), in: CGRect(x: 0, y: 0, width: 900, height: 760), of: window), 200, "to \(n), \(picture.at) on")
            }
            // The one before it is gone, and this one is there.
            try await Self.until { chats.allSatisfy { ($0.value.model.live.chat.transcript.view?.window != nil) == ($0.key == n) } }
            XCTAssertTrue(chats.allSatisfy { ($0.value.model.live.chat.transcript.view?.window != nil) == ($0.key == n) })
        }
        XCTAssertEqual(arrows, 0)
    }

    /// Another chat is shown in its place and it is gone back to: it is where it was left, and at its end if it was left there.
    @MainActor func testAChatGoneBackToIsWhereItWasLeft() async throws {
        let (chat, thread, window, transcript, view) = try await open(try Self.long(reply: "Short."))
        let other = LiveChat(context: ChatPageContext(threadId: "b", projectId: "p", cwd: "/tmp", projectName: "P"), backend: Thread(try Self.long(reply: "Second.")))
        addTeardownBlock { @MainActor in other.retire() }
        let capture = unsafeBitCast(try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage")), to: Capture.self)
        let words = { () throws -> Data in
            let image = try XCTUnwrap(capture(.null, 1 << 3, UInt32(window.windowNumber), 1)?.takeRetainedValue())
            let scale = CGFloat(image.width) / window.frame.width
            let part = CGRect(x: 100, y: 60, width: window.frame.width - 200, height: window.frame.height - transcript.foot - 160)
            return try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(image.cropping(to: part.applying(.init(scaleX: scale, y: scale))))).tiffRepresentation)
        }
        let away = { @MainActor in
            chat.rest(true); window.contentView = LiveChatPage(other)
            try await Self.events(for: .milliseconds(1000))
            XCTAssertNil(transcript.view?.window)
        }
        try await Self.events(for: .milliseconds(500))
        try Self.wheel(view, at: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil), by: 900)
        try await Self.until { !chat.chat.atEnd }
        try await Self.events(for: .milliseconds(2000))
        let left = try words()
        try await away()
        XCTAssertNotEqual(left, try words())
        // Nothing is read for it meanwhile.
        let reads = thread.parts.count
        chat.changed()
        try await Self.events(for: .milliseconds(200))
        XCTAssertEqual(thread.parts.count, reads)
        window.contentView = LiveChatPage(chat); chat.rest(false)
        try await Self.events(for: .milliseconds(2000))
        XCTAssertEqual(thread.parts.count, reads + 1)
        XCTAssertEqual(left, try words(), "it is where it was left")
        XCTAssertFalse(chat.chat.atEnd)

        chat.chat.toEnd()
        try await Self.until { chat.chat.atEnd }
        try await away()
        window.contentView = LiveChatPage(chat); chat.rest(false)
        try await Self.events(for: .milliseconds(1500))
        XCTAssertTrue(chat.chat.atEnd)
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
    static func frames(of size: CGSize) -> Int {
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
    @MainActor private static func stepCanvases(_ view: NSView) {
        if let canvas = view as? RuneCanvas { canvas.drawFrame(1 / 60) }
        else { for child in view.subviews { stepCanvases(child) } }
    }

    @MainActor static func events(for time: Duration) async throws {
        let manual = ProcessInfo.processInfo.environment["CASCADE_CHAT_CLOCK"] == "1"
        let end = ContinuousClock.now + time
        while ContinuousClock.now < end {
            // A covered test window receives no display link callbacks.
            for window in NSApp.windows where window.isVisible && (manual || !window.occlusionState.contains(.visible)) {
                if let content = window.contentView { stepCanvases(content) }
            }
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
