import AppKit
import XCTest
@testable import Cascade

/// An open pull request in the Pull Requests page, its Summary and its Changes: what the app asks and is told for the shared view, and the view itself
/// in a window, worked as a person works it. What it draws and each thing that can be done in it are the crate's own tests
/// (`crates/cascade-chat-view/src/review/tests.rs` and `tests/talk.rs`). Those in a window are skipped where the app beside the tests has no
/// library; `CASCADE_CHAT_SHOTS=<folder>` keeps pictures.
final class OpenPullRequestTests: XCTestCase {
    /// Before the first shared view of the run, which loads the library.
    @MainActor override func setUp() async throws { Self.useLibrary() }
    @MainActor static func useLibrary() {
        ChatTranscript.library = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cascade.app/Contents/Frameworks/libCascadeChatView.dylib").path
    }

    private final class Backend: PullRequestsBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [(method: String, params: JSONValue)] = []
        var calls: [(method: String, params: JSONValue)] { lock.withLock { _calls } }
        func calls(_ method: String) -> [JSONValue] { calls.filter { $0.method == method }.map(\.params) }
        var failure: ChatRPCError?
        func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
            lock.withLock { _calls.append((method, params)) }
            if let failure { throw failure }
            switch method {
            case "githubInbox.list": return ["items": [], "errors": [], "repositoryBatches": []]
            case "pullRequests.detail": return PullRequestFixture.detail(Int(params["number"]?.number ?? 0))
            case "pullRequests.changes": return Self.changes
            case "pullRequests.conversation": return Self.conversation
            case "pullRequests.write": return params["op"] == "viewed" ? [:] : ["threads": [], "pending": .null]
            case "pullRequests.blob": return ["base64": "AAEC"]
            case "pullRequests.upload": return ["url": "https://github.com/user-attachments/assets/1"]
            default: return .null
            }
        }
        static let conversation: JSONValue = [
            "pull": ["id": "PR", "url": "https://github.invalid/o/r/pull/7", "title": "Count", "body": "What it **does**.", "state": "OPEN", "headRefName": "topic", "baseRefName": "main", "headRefOid": "bbbbbbb",
                     "author": ["login": "ann"], "createdAt": "2026-12-20T10:00:00Z", "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN"],
            "viewer": ["login": "me", "avatarUrl": ""], "canWrite": true, "canTriage": true, "ways": ["MERGE"], "way": "MERGE", "threads": [], "pending": .null, "stack": .null,
            "checks": ["state": .null, "count": 0, "all": []], "told": [["__typename": "IssueComment", "id": "C1", "body": "Hello", "createdAt": "2026-12-20T11:00:00Z", "author": ["login": "bob"]]],
        ]
        static let changes: JSONValue = [
            "pull": ["id": "PR", "url": "https://github.invalid/o/r/pull/7", "state": "OPEN", "headRefName": "topic", "baseRefOid": "aaaaaaa", "headRefOid": "bbbbbbb",
                     "headRepository": ["nameWithOwner": "o/r"], "author": ["login": "ann"], "files": [["path": "Basket.swift", "viewerViewedState": "UNVIEWED"]],
                     "commits": [["oid": "bbbbbbb", "abbreviatedOid": "bbbbbbb", "messageHeadline": "Count", "committedDate": "2026-12-20T10:00:00Z", "parents": ["nodes": [["oid": "aaaaaaa"]]]]]],
            "viewer": ["login": "me", "avatarUrl": ""], "canWrite": true, "threads": [], "pending": .null, "truncated": false,
            "patch": "diff --git a/Basket.swift b/Basket.swift\n--- a/Basket.swift\n+++ b/Basket.swift\n@@ -1,3 +1,3 @@\n struct Basket {\n-    var count = 0\n+    var count = 1\n }\n",
        ]
    }

    private static let pull = PullRequestPage.Pull(projectID: "p", repository: "o/r", number: 7)
    private static let url = URL(string: "https://github.invalid/o/r/pull/7")!

    @MainActor private func model(_ backend: Backend, preferences: UserDefaults? = nil) -> PullRequestsViewModel {
        let model = PullRequestsViewModel(preferences: preferences)
        model.connect(backend)
        model.looking = true; model.shown = true
        addTeardownBlock { @MainActor in model.retire() }
        return model
    }
    /// The person opens a pull request on a tab, or with nil goes back to the list.
    @MainActor private func go(_ model: PullRequestsViewModel, _ number: Int?, tab: PullRequestPage.Tab = .changes) {
        guard let number else { return model.closePullRequest() }
        model.select(PullRequestFixture.listed(number, repository: "o/r", url: "https://github.invalid/o/r/pull/\(number)"))
        model.turn(to: tab)
    }

    // MARK: What it asks

    @MainActor func testItsCallsAreForThePullRequestOpened() {
        let changes = PullRequestPage(Self.pull, url: Self.url, preferences: "")
        defer { changes.close() }
        XCTAssertEqual(changes.place(["head": "abc", "repository": "other/one", "number": 9]),
                       ["head": "abc", "projectId": "p", "repository": "o/r", "number": 7], "whatever the view names")
        for (address, good) in ["https://avatars.githubusercontent.com/u/1?s=64": true, "https://private-user-images.githubusercontent.com/1/a.png?jwt=x": true, "https://githubusercontent.com/a": false, "http://avatars.githubusercontent.com/u/1": false,
                                "https://github.com/a.png": false, "https://avatars.githubusercontent.com.evil.example/u/1": false, "file:///etc/passwd": false] {
            XCTAssertEqual(PullRequestPage.isGitHubs(URL(string: address)!), good, address)
        }
    }

    @MainActor func testPicturesComeFromTheBackendOrGitHubsHostOfFacesAlone() async throws {
        let changes = PullRequestPage(Self.pull, url: Self.url, preferences: "")
        defer { changes.close() }
        var asked: [String] = [], faces: [URL] = []
        changes.ask = { method, params in asked.append("\(method) \(params["path"]?.string ?? "") \(params["head"]?.string ?? "")"); return ["base64": "AAEC"] }
        changes.fetch = { faces.append($0); return nil }
        changes.heard(["type": "picture", "key": "abc:a.png", "head": "abc", "path": "a.png"])
        changes.heard(["type": "picture", "key": "https://avatars.githubusercontent.com/u/1"])
        changes.heard(["type": "picture", "key": "https://evil.example/u/1"])
        changes.heard(["type": "picture", "key": "https://avatars.githubusercontent.com/u/2", "url": "https://evil.example/u/2"])
        // One in a comment, by the address GitHub signed for it.
        changes.heard(["type": "picture", "key": "https://github.com/user-attachments/assets/1", "url": "https://private-user-images.githubusercontent.com/1.png?jwt=x"])
        try await ChatTranscriptTests.until { asked.count == 1 && faces.count == 2 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(asked, ["pullRequests.blob a.png abc"])
        XCTAssertEqual(Set(faces.map(\.absoluteString)), ["https://avatars.githubusercontent.com/u/1", "https://private-user-images.githubusercontent.com/1.png?jwt=x"])
    }

    @MainActor func testFilesForACommentArePickedAndUploaded() async throws {
        let backend = Backend(), page = PullRequestPage(Self.pull, url: Self.url, preferences: "")
        defer { page.close() }
        var picks = 0
        page.pick = { _ in picks += 1; return [URL(filePath: "/tmp/a shot.png")] }
        page.ask = { try await backend.rpc($0, params: $1) }
        page.heard(["type": "call", "id": 1, "method": "files.pick", "params": [:]])
        try await ChatTranscriptTests.until { picks == 1 }
        page.heard(["type": "call", "id": 2, "method": "pullRequests.upload", "params": ["path": "/tmp/a shot.png", "name": "a shot.png"]])
        try await ChatTranscriptTests.until { !backend.calls.isEmpty }
        XCTAssertEqual(backend.calls.map(\.method), ["pullRequests.upload"], "the backend is not asked to pick")
        XCTAssertEqual(backend.calls("pullRequests.upload"), [["path": "/tmp/a shot.png", "name": "a shot.png", "projectId": "p", "repository": "o/r", "number": 7]])
    }

    @MainActor func testNothingIsWrittenByAnUnattendedAction() async throws {
        let changes = PullRequestPage(Self.pull, url: Self.url, preferences: "")
        defer { changes.close() }
        var asked: [String] = [], done = 0
        changes.ask = { method, _ in asked.append(method); return [:] }
        changes.changed = { done += 1 }
        let write: JSONValue = ["type": "call", "id": 1, "method": "pullRequests.write", "params": ["op": "submit"]]
        await VoiceGuard.unattended {
            changes.heard(write)
            changes.heard(["type": "call", "id": 2, "method": "pullRequests.contents", "params": [:]])
            try? await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(asked, ["pullRequests.contents"], "it may read")
        VoiceGuard.personActed()
        changes.heard(write)
        try await ChatTranscriptTests.until { done == 1 }
        XCTAssertEqual(asked.last, "pullRequests.write")
        changes.heard(["type": "call", "id": 3, "method": "pullRequests.write", "params": ["op": "viewed"]])
        try await ChatTranscriptTests.until { asked.count == 3 }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(done, 1, "a file viewed is no news to the title and the buttons")
    }

    /// Links go to the browser, those in the pull request turn its tab, one of its stack opens in the page, and how it is shown is kept.
    @MainActor func testWhatTheReaderChoosesReachesTheApp() async throws {
        let preferences = TestDefaults.store("cascade-open-pull-request")
        var opened: [String] = []
        let model = model(Backend(), preferences: preferences)
        model.onAction = { if case .openLink(let url) = $0 { opened.append(url.absoluteString) } }
        go(model, 7, tab: .summary)
        let page = try XCTUnwrap(model.opened?.page)
        for address in ["https://github.invalid/o/r/blob/x/a.swift", "file:///etc/passwd", "javascript:alert(1)"] { page.heard(["type": "open", "url": .string(address)]) }
        XCTAssertEqual(opened, ["https://github.invalid/o/r/blob/x/a.swift"])
        page.heard(["type": "tab", "tab": "changes"]); page.heard(["type": "tab", "tab": "elsewhere"])
        XCTAssertEqual(model.opened?.tab, .changes)
        page.heard(["type": "prefs", "prefs": ["split": true]])
        XCTAssertEqual(preferences.string(forKey: PullRequestsViewModel.changesKey), "{\"split\":true}")
        page.heard(["type": "pull", "number": 6])
        XCTAssertEqual(model.opened?.pull, .init(projectID: "p", repository: "o/r", number: 6))
        XCTAssertEqual(model.opened?.page.url.absoluteString, "https://github.com/o/r/pull/6")
        // One not on screen leads nowhere.
        page.heard(["type": "pull", "number": 9]); page.heard(["type": "open", "url": "https://github.invalid/ann"])
        XCTAssertEqual(model.opened?.pull.number, 6)
        XCTAssertEqual(opened.count, 1)
    }

    /// What is done in it has the title and the buttons read again, once each.
    @MainActor func testTheTitleAndTheButtonsHearOfWhatIsDone() async throws {
        let backend = Backend(), model = model(backend)
        go(model, 7, tab: .summary)
        try await ChatTranscriptTests.until { model.opened?.detail != nil }
        let page = try XCTUnwrap(model.opened?.page), reads = backend.calls("pullRequests.detail").count
        for op in ["say", "merge", "label"] { page.heard(["type": "call", "id": 1, "method": "pullRequests.write", "params": ["op": .string(op)]]) }
        try await ChatTranscriptTests.until { backend.calls("pullRequests.detail").count > reads }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(backend.calls("pullRequests.detail").count, reads + 1)
        XCTAssertEqual(backend.calls("pullRequests.detail").last, ["projectId": "p", "repository": "o/r", "number": 7])
    }

    @MainActor func testComingBackToAPullRequestReadsItsTitleAndButtonsAgain() async throws {
        let backend = Backend(), model = model(backend)
        var told = 0
        func reads(_ number: Double) async throws -> Int {
            try await Task.sleep(for: .milliseconds(60))
            let all = backend.calls("pullRequests.detail")
            defer { told = all.count }
            return all[told...].count { $0["number"] == .number(number) }
        }
        go(model, 7, tab: .summary)
        var read = try await reads(7); XCTAssertEqual(read, 1)
        go(model, 8, tab: .summary)
        read = try await reads(8); XCTAssertEqual(read, 1)
        go(model, 7, tab: .summary)
        read = try await reads(7); XCTAssertEqual(read, 1)
        go(model, 7, tab: .changes)
        read = try await reads(7); XCTAssertEqual(read, 0, "its other tab is no other visit")
        model.shown = false; model.shown = true
        read = try await reads(7); XCTAssertEqual(read, 1, "from another screen of the app")
        model.attend()
        read = try await reads(7); XCTAssertEqual(read, 0, "it is not old yet")
    }

    // MARK: What is kept

    @MainActor func testTheLastTwoAreKeptAndOneBeingWrittenIn() throws {
        let model = model(Backend())
        go(model, 7)
        let first = try XCTUnwrap(model.opened?.page)
        XCTAssertEqual(first.pull, Self.pull)
        first.heard(["type": "writing", "on": true])
        go(model, 8)
        let second = try XCTUnwrap(model.opened?.page)
        XCTAssertFalse(second === first)
        go(model, 9); go(model, 10)
        go(model, 7)
        XCTAssertTrue(model.opened?.page === first, "a comment begun in it is there still")
        go(model, 8)
        XCTAssertFalse(model.opened?.page === second, "one with nothing in it is made anew")
        let eighth = model.opened?.page
        go(model, 8, tab: .summary)
        XCTAssertTrue(model.opened?.page === eighth, "both tabs are one view")
        go(model, nil)
        first.heard(["type": "writing", "on": false])
        go(model, 9); go(model, 10); go(model, 11); go(model, 7)
        XCTAssertFalse(model.opened?.page === first, "sent, it goes in its turn")
        model.retire()
        XCTAssertNil(model.opened?.page)
        go(model, 7)
        XCTAssertNil(model.opened?.page)
    }

    // MARK: On screen

    /// The page in a window, with the pull request in it once it is drawn.
    @MainActor private func open(_ backend: Backend, tab: PullRequestPage.Tab = .changes) async throws -> (model: PullRequestsViewModel, window: NSWindow, pages: PullRequestsController, view: NSView) {
        guard ChatTranscript.available else { throw XCTSkip("The chat view was not built.") }
        _ = NSApplication.shared
        let model = model(backend), pages = PullRequestsController(model: model)
        // Wide enough that the pull request has 900 points.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1205, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.listWidth = 304
        window.contentViewController = pages
        window.setContentSize(NSSize(width: 1205, height: 700))
        window.showAside()
        addTeardownBlock { @MainActor in window.close() }
        go(model, 7, tab: tab)
        try await ChatTranscriptTests.until { model.opened?.page.view?.window === window && !backend.calls(tab == .changes ? "pullRequests.changes" : "pullRequests.conversation").isEmpty }
        try await ChatTranscriptTests.events(for: .milliseconds(500))
        return (model, window, pages, try XCTUnwrap(model.opened?.page.view))
    }
    @MainActor private func press(_ window: NSWindow, _ key: String, code: UInt16 = 0, _ flags: NSEvent.ModifierFlags = []) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        if flags.contains(.command) { _ = window.performKeyEquivalent(with: event) } else { window.sendEvent(event) }
        try await ChatTranscriptTests.events(for: .milliseconds(60))
    }

    @MainActor func testTheChangesFillTheirGapAndAReviewIsWrittenThere() async throws {
        let backend = Backend()
        let (model, window, pages, view) = try await open(backend)
        XCTAssertEqual(view.convert(view.bounds, to: pages.view), NSRect(x: 305, y: 105, width: 900, height: 595), "under the bar and the title")
        XCTAssertEqual(backend.calls("pullRequests.changes").first, ["projectId": "p", "repository": "o/r", "number": 7])
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try ChatTranscriptTests.picture(of: window, to: folder, "pull-request-changes.png") }

        // The pointer there is the changes'.
        let under = pages.view.superview?.convert(NSPoint(x: 700, y: 300), from: pages.view) ?? .zero
        XCTAssertTrue(pages.view.hitTest(under)?.isDescendant(of: pages.detail.surface) == true)
        // A review, written with the keyboard and the Edit menu's Paste, and sent by its key.
        let at = view.convert(NSPoint(x: 600, y: view.isFlipped ? 500 : 40), to: nil)
        try await ChatTranscriptTests.click(window, view, [at])
        try await press(window, "\r", code: 36, .command)
        for letter in ["F", "i", "n", "e"] { try await press(window, letter) }
        let before = NSPasteboard.general.string(forType: .string)
        defer { NSPasteboard.general.clearContents(); if let before { NSPasteboard.general.setString(before, forType: .string) } }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(" by me", forType: .string)
        XCTAssertTrue(pages.detail.surface.responds(to: #selector(ChatSurfaceHost.paste(_:))))
        pages.detail.surface.paste(nil)
        try await ChatTranscriptTests.events(for: .milliseconds(100))
        XCTAssertEqual(model.opened?.page.writing, true)
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try ChatTranscriptTests.picture(of: window, to: folder, "pull-request-review.png") }
        try await press(window, "\r", code: 36, .command)
        try await ChatTranscriptTests.until { !backend.calls("pullRequests.write").isEmpty }
        XCTAssertEqual(backend.calls("pullRequests.write").first, ["op": "submit", "pull": "PR", "review": .null, "head": "bbbbbbb", "event": "COMMENT", "body": "Fine by me",
                                                                   "projectId": "p", "repository": "o/r", "number": 7])
        try await ChatTranscriptTests.until { model.opened?.page.writing == false }
        XCTAssertEqual(model.opened?.page.writing, false)

        // Left, it is out of the window; come back to, it is as it was, and read again.
        let reads = backend.calls("pullRequests.changes").count, open = model.opened?.page
        go(model, nil)
        try await ChatTranscriptTests.events(for: .milliseconds(100))
        XCTAssertNil(view.window)
        go(model, 7)
        try await ChatTranscriptTests.until { view.window === window }
        XCTAssertTrue(model.opened?.page === open && view.window === window)
        try await ChatTranscriptTests.until { backend.calls("pullRequests.changes").count > reads }
        try await ChatTranscriptTests.events(for: .milliseconds(200))
        XCTAssertEqual(backend.calls("pullRequests.changes").count, reads + 1)
        // Refresh, in the list's menu, reads it.
        model.refresh()
        try await ChatTranscriptTests.until { backend.calls("pullRequests.changes").count > reads + 1 }
        XCTAssertEqual(backend.calls("pullRequests.changes").count, reads + 2)
    }

    /// Summary comes first and the changes behind it, in one view, and what the page's own buttons did is read.
    @MainActor func testTheSummaryIsReadFirstAndAgainAfterThePagesOwnButtons() async throws {
        let backend = Backend()
        let (model, window, pages, view) = try await open(backend, tab: .summary)
        XCTAssertEqual(backend.calls("pullRequests.conversation"), [["projectId": "p", "repository": "o/r", "number": 7]])
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try ChatTranscriptTests.picture(of: window, to: folder, "pull-request-summary.png") }
        try await ChatTranscriptTests.until { !backend.calls("pullRequests.changes").isEmpty }
        XCTAssertTrue(pages.detail.surface.transcript === model.opened?.page)
        let reads = backend.calls("pullRequests.conversation").count
        VoiceGuard.personActed()
        model.perform(.draft)
        try await ChatTranscriptTests.until { backend.calls("pullRequests.conversation").count > reads }
        XCTAssertEqual(backend.calls("pullRequests.conversation").count, reads + 1)
        go(model, 7)
        try await ChatTranscriptTests.events(for: .milliseconds(200))
        XCTAssertTrue(model.opened?.page.view === view, "the other tab is the same view")
        // Each time the person comes to it, however lately it was read; a look while they stay asks nothing.
        for visit in 1...2 {
            go(model, nil); go(model, 7, tab: .summary)
            try await ChatTranscriptTests.until { backend.calls("pullRequests.conversation").count > reads + visit }
            model.attend()
            try await ChatTranscriptTests.events(for: .milliseconds(200))
            XCTAssertEqual(backend.calls("pullRequests.conversation").count, reads + 1 + visit)
        }
        XCTAssertEqual(backend.calls("pullRequests.description").count, 1, "what is there stays until all of it comes")
    }

    /// A file dragged from the Finder, as macOS tells a view of one.
    @MainActor private final class Drag: NSObject, @preconcurrency NSDraggingInfo {
        let draggingPasteboard = NSPasteboard.withUniqueName()
        var draggingLocation = NSPoint.zero
        let draggingDestinationWindow: NSWindow?
        init(_ files: [URL], over window: NSWindow) {
            draggingDestinationWindow = window
            super.init()
            draggingPasteboard.clearContents()
            draggingPasteboard.writeObjects(files as [NSURL])
        }
        var draggingSourceOperationMask: NSDragOperation { .copy }
        var draggedImageLocation: NSPoint { draggingLocation }
        var draggedImage: NSImage? { nil }
        var draggingSource: Any? { nil }
        var draggingSequenceNumber: Int { 1 }
        var draggingFormation = NSDraggingFormation.default
        var animatesToDestination = false
        var numberOfValidItemsForDrop = 1
        var springLoadingHighlight: NSSpringLoadingHighlight { .none }
        func slideDraggedImage(to screenPoint: NSPoint) {}
        func enumerateDraggingItems(options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
        func resetSpringLoading() {}
    }
    /// Straight after a key, with the mouse not moved: a drag from another app's window is all that is told.
    @MainActor func testAFileDroppedOnACommentIsUploadedIntoIt() async throws {
        let backend = Backend()
        let (model, window, pages, view) = try await open(backend)
        _ = pages
        XCTAssertFalse(view.registeredDraggedTypes.isEmpty)
        try await ChatTranscriptTests.click(window, view, [view.convert(NSPoint(x: 600, y: view.isFlipped ? 500 : 40), to: nil)])
        try await press(window, "\r", code: 36, .command)
        try await press(window, "x")
        let file = FileManager.default.temporaryDirectory.appending(path: "a shot.png")
        try Data([0x89, 0x50, 0x4e, 0x47]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let drag = Drag([file], over: window)
        // The box hangs from the button at the top right.
        for y in stride(from: 100, through: 260, by: 40) where backend.calls("pullRequests.upload").isEmpty {
            drag.draggingLocation = view.convert(NSPoint(x: 700, y: view.isFlipped ? CGFloat(y) : view.bounds.height - CGFloat(y)), to: nil)
            XCTAssertEqual(view.draggingEntered(drag), .copy)
            XCTAssertTrue(view.performDragOperation(drag))
            view.concludeDragOperation(drag)
            try await ChatTranscriptTests.events(for: .milliseconds(100))
        }
        let sent = try XCTUnwrap(backend.calls("pullRequests.upload").first)
        XCTAssertEqual(sent["name"], "a shot.png")
        XCTAssertEqual(sent["path"]?.string.map { URL(filePath: $0).resolvingSymlinksInPath() }, file.resolvingSymlinksInPath())
        try await ChatTranscriptTests.events(for: .milliseconds(200))
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try ChatTranscriptTests.picture(of: window, to: folder, "pull-request-drop.png") }
        try await press(window, "\r", code: 36, .command)
        try await ChatTranscriptTests.until { !backend.calls("pullRequests.write").isEmpty }
        XCTAssertEqual(backend.calls("pullRequests.write").first?["body"], "x![a shot](https://github.com/user-attachments/assets/1)")
        XCTAssertEqual(model.opened?.page.writing, false)

        let chat = ChatTranscript()
        defer { chat.close() }
        try await ChatTranscriptTests.until { chat.view != nil }
        XCTAssertEqual(chat.view?.registeredDraggedTypes, [], "a chat's files are dropped on the app's message box")
    }

    /// What GitHub refuses is told in the view, and what was written stays.
    @MainActor func testAReviewNotTakenIsKept() async throws {
        let backend = Backend()
        let (model, window, pages, view) = try await open(backend)
        _ = pages
        try await ChatTranscriptTests.click(window, view, [view.convert(NSPoint(x: 600, y: view.isFlipped ? 500 : 40), to: nil)])
        try await press(window, "\r", code: 36, .command)
        try await press(window, "x")
        backend.failure = ChatRPCError(message: "GitHub: No")
        try await press(window, "\r", code: 36, .command)
        try await ChatTranscriptTests.until { !backend.calls("pullRequests.write").isEmpty }
        try await ChatTranscriptTests.events(for: .milliseconds(200))
        XCTAssertEqual(model.opened?.page.writing, true)
    }
}
