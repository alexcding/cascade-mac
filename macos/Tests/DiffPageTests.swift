import AppKit
import SwiftUI
import XCTest
@testable import Cascade

/// The changes in a window, drawn by the shared view (`DiffPage`) and worked as a person works them. What it draws and how it
/// splits a patch are the crate's own tests (`crates/cascade-chat-view/src/diff.rs`). Skipped where the app beside the tests has
/// no library; `CASCADE_CHAT_SHOTS=<folder>` keeps pictures.
final class DiffPageTests: XCTestCase {
    /// Before the first shared view of the run, which loads the library.
    @MainActor override func setUp() async throws {
        ChatTranscript.library = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cascade.app/Contents/Frameworks/libCascadeChatView.dylib").path
    }

    private actor Changes: DiffService {
        static let patch = """
        diff --git a/Sources/App.swift b/Sources/App.swift
        index 1111111..2222222 100644
        --- a/Sources/App.swift
        +++ b/Sources/App.swift
        @@ -1,3 +1,3 @@
         import Foundation
        -let name = "old"
        +let name = "new"
         print(name)

        """
        // A binary file's path appears only in the `diff --git` header, C-quoted when not ASCII.
        static let binary = #"""
        diff --git "a/f\303\244.png" "b/f\303\244.png"
        index 1111111..2222222 100644
        Binary files "a/f\303\244.png" and "b/f\303\244.png" differ

        """#
        var value = DiffSnapshot(diff: patch + binary, untracked: ["Notes.md"], branch: "feature", revision: "r1")
        func set(_ value: DiffSnapshot) { self.value = value }
        func load(worktree: String) async throws -> DiffSnapshot { value }
    }

    @MainActor private func open(in worktree: String, _ service: Changes = .init(), prepare: (DiffViewModel) -> Void = { _ in },
                                 openFile: @escaping (DocumentLocation) -> Void = { _ in }) async throws -> (model: DiffViewModel, window: NSWindow, view: NSView) {
        guard ChatTranscript.available else { throw XCTSkip("The chat view was not built.") }
        _ = NSApplication.shared
        let model = DiffViewModel(worktree: worktree, baseURL: URL(string: "http://127.0.0.1:3000")!, service: service, actionsService: GitActionFixture(), openFile: openFile)
        prepare(model)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        model.show()
        let content = NSHostingView(rootView: DiffView(model: model, showsHeader: false))
        content.sizingOptions = []
        window.contentView = content
        window.showAside()
        addTeardownBlock { @MainActor in model.disconnect(); window.close() }
        try await ChatTranscriptTests.until { model.page?.view?.window === window && model.page?.view?.isHidden == false && !model.changedFiles.isEmpty }
        try await ChatTranscriptTests.events(for: .milliseconds(400))
        return (model, window, try XCTUnwrap(model.page?.view))
    }

    /// A click `x` from the view's left and `y` from its top.
    @MainActor private func click(_ window: NSWindow, _ view: NSView, _ x: CGFloat, _ y: CGFloat) async throws {
        let at = view.convert(NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y), to: nil)
        try await ChatTranscriptTests.click(window, view, [at])
        try await ChatTranscriptTests.events(for: .milliseconds(200))
    }
    /// A click where Discard is on the line `y` from the top, once a press on that line has shown it: a move of the pointer made here
    /// would show nothing, as the view asks where the real one is.
    @MainActor private func discard(_ window: NSWindow, _ view: NSView, _ y: CGFloat) async throws {
        try await click(window, view, 300, y)
        try await click(window, view, 556, y)
    }

    @MainActor func testTheChangesAreListedDiscardedAndOpened() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "import Foundation\nlet name = \"new\"\nprint(name)\n".write(to: root.appendingPathComponent("Sources/App.swift"), atomically: true, encoding: .utf8)
        try "notes".write(to: root.appendingPathComponent("Notes.md"), atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        var opened: [DocumentLocation] = []
        let (model, window, view) = try await open(in: root.path, openFile: { opened.append($0) })
        XCTAssertEqual(view.frame.size, CGSize(width: 600, height: 500))
        XCTAssertNil(model.error)
        XCTAssertEqual(model.changedFiles.map(\.path), ["Sources/App.swift", "fä.png", "Notes.md"])
        XCTAssertEqual(model.changedFiles.map(\.status), [.modified, .modified, .untracked])

        // The header, one line, the line taken out: over it the block shows its button.
        try await discard(window, view, 63)
        try await ChatTranscriptTests.until { model.coordinator.discardProposal != nil }
        if let folder = ProcessInfo.processInfo.environment["CASCADE_CHAT_SHOTS"] { try ChatTranscriptTests.picture(of: window, to: folder, "diff.png") }
        XCTAssertEqual(model.coordinator.discardProposal?.selection, [0, 0, 0])
        XCTAssertEqual(model.coordinator.discardProposal?.revision, "r1")
        model.coordinator.dismissDiscard()
        try await ChatTranscriptTests.until { window.attachedSheet == nil }

        // The number of the line put in.
        try await click(window, view, 50, 82)
        try await ChatTranscriptTests.until { !opened.isEmpty }
        XCTAssertEqual(opened.first?.line, 2)
        XCTAssertEqual(opened.count, 1)
        // An untracked file, listed after the diff's.
        try await click(window, view, 60, 229)
        try await ChatTranscriptTests.until { opened.count == 2 }
        XCTAssertEqual(opened.last?.path.hasSuffix("/Notes.md"), true)

        // Hidden, the page stays for the next show; it goes with the model.
        let page = model.page
        model.hide()
        XCTAssertTrue(model.page === page)
        model.disconnect()
        XCTAssertNil(model.page)
        XCTAssertNil(page?.view)
        XCTAssertTrue(model.changedFiles.isEmpty)
    }

    /// A chat's "Edit file" opens the session's Diff at that file (`AppViewModel.performChatAction`): asked for before anything is
    /// drawn, it is gone to once the page lists it; a path outside the worktree is not asked for at all.
    @MainActor func testAFileAskedForBeforeTheDiffIsDrawnIsRevealedWhenItIsListed() async throws {
        let (model, _, _) = try await open(in: "/tmp/diff-test", prepare: { model in
            model.reveal(path: "/elsewhere/fä.png")
            XCTAssertNil(model.pendingReveal)
            model.reveal(path: "/tmp/diff-test/fä.png")
            XCTAssertEqual(model.pendingReveal, "fä.png")
        })
        XCTAssertNil(model.pendingReveal, "the list took the file asked for")
    }

    /// A refresh lists what is there now and keeps what was folded, and a block goes by its place in the patch as it is now.
    @MainActor func testARefreshShowsTheChangesAsTheyAreNow() async throws {
        let service = Changes()
        let (model, window, view) = try await open(in: "/tmp/diff-test", service)
        try await click(window, view, 60, 17)
        await service.set(.init(diff: Changes.binary + Changes.patch, untracked: [], branch: "feature", revision: "r2"))
        model.refresh()
        try await ChatTranscriptTests.until { model.changedFiles.count == 2 }
        XCTAssertEqual(model.changedFiles.map(\.path), ["fä.png", "Sources/App.swift"])
        // Folding the first file brings the second right under it, folded as it was; going to it opens it.
        try await click(window, view, 60, 17)
        try await discard(window, view, 35 + 63)
        try await ChatTranscriptTests.events(for: .milliseconds(300))
        XCTAssertNil(model.coordinator.discardProposal)
        model.reveal(path: "Sources/App.swift")
        try await discard(window, view, 35 + 63)
        try await ChatTranscriptTests.until { model.coordinator.discardProposal != nil }
        XCTAssertEqual(model.coordinator.discardProposal?.selection, [1, 0, 0])
        XCTAssertEqual(model.coordinator.discardProposal?.revision, "r2")
        model.coordinator.dismissDiscard()

        // A commit's patch, which has no revision, has nothing to discard.
        await service.set(.init(diff: Changes.patch, untracked: [], branch: ""))
        model.refresh()
        try await ChatTranscriptTests.until { model.changedFiles.count == 1 }
        try await discard(window, view, 63)
        try await ChatTranscriptTests.events(for: .milliseconds(300))
        XCTAssertNil(model.coordinator.discardProposal)
    }
}
