import AppKit
import XCTest
@testable import Cascade

@MainActor private final class SwitchRuntime: WorkspaceCoordinating {
    var state = SessionWorkspaceState()
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { state }
    func ownsWorkspace(_ context: WorkspaceContext) -> Bool { true }
    func performWorkspaceOperation(_ operation: WorkspaceOperation, in context: WorkspaceContext) {}
    func makeWorkspaceBuild(in context: WorkspaceContext) -> BuildWorkspaceViewModel? { nil }
    func makeWorkspaceRemoval(in context: WorkspaceContext) -> SessionRemovalViewModel? { nil }
    func restartWorkspaceSession(_ id: String, in context: WorkspaceContext) {}
}

/// Two real shells in the one page, gone between fast. XCTest, run apart from the others: it hands the app's events out while it waits.
@MainActor final class SessionSwitchTests: XCTestCase {
    func testOnePageShowsEachSessionsOwnTerminal() async throws {
        let fixture = try DaemonFixture()
        defer { fixture.remove() }
        let control = PtydClient(onEvent: { _ in })
        let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
        defer { control.close(); _ = kill(daemon, SIGTERM) }
        let runtimes = [SwitchRuntime(), SwitchRuntime()]
        let terminals = ["one", "two"].map { TerminalSession(pairKey: $0, cwd: fixture.directory.path, configuration: fixture.config, shellPath: fixture.shell) }
        let sessions = zip(runtimes, terminals).map { runtime, terminal in
            runtime.state.terminal = terminal
            runtime.state.session = WorkspaceSession(id: terminal.pairKey, projectId: "p", workspace: "/tmp", worktree: "/tmp", title: terminal.pairKey, branch: "b", url: "", createdAt: nil)
            let context = WorkspaceContext(id: "task:\(terminal.pairKey)", sourceURL: "", title: terminal.pairKey)
            return SessionWorkspaceCoordinator(model: SessionWorkspaceViewModel(context: context, service: runtime), context: context)
        }
        let deck = SessionWorkspaceDeck()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 400), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = deck
        window.setContentSize(NSSize(width: 700, height: 400))
        window.showInSight()
        defer { terminals.forEach { $0.disconnect() }; window.contentViewController = nil; window.close() }
        for (session, terminal) in zip(sessions, terminals) {
            deck.update(workspaces: sessions, shown: session)
            try await wait(20)
            await terminal.start()
            try await terminal.waitUntilReady()
            try await terminal.submit("printf 'SHELL_%s\\n' \(terminal.pairKey)")
            try await until("\(terminal.pairKey) answers") { await terminal.viewportText()?.contains("SHELL_\(terminal.pairKey)") == true }
        }
        let page = deck.shownPage
        for step in 0..<12 {
            deck.update(workspaces: sessions, shown: sessions[step % 2])
            let metal = try XCTUnwrap(Self.views(WorkspaceTerminalView.self, in: try XCTUnwrap(page)).first?.metal)
            XCTAssertTrue(metal.presentsWithTransaction, "its picture goes up with the page, never on its own time")
            try await wait(step % 3 == 0 ? 60 : 10)
        }
        for index in [0, 1] {
            deck.update(workspaces: sessions, shown: sessions[index])
            terminals[index].surface.requestFocus()
            try await wait(500)
            XCTAssertTrue(deck.shownPage === page)
            let views = Self.views(WorkspaceTerminalView.self, in: try XCTUnwrap(page))
            XCTAssertEqual(views.count, 1, "its own terminal alone")
            XCTAssertEqual(views.first?.bounds.size, deck.view.bounds.size)
            XCTAssertTrue((window.firstResponder as? NSView)?.isDescendant(of: try XCTUnwrap(views.first)) == true, "the keyboard goes to it")
            let text = await terminals[index].viewportText() ?? ""
            XCTAssertTrue(text.contains("SHELL_\(terminals[index].pairKey)"))
        }
    }

    /// With nothing to draw a terminal holds the one frame on the screen, and draws again as something is written.
    func testAQuietTerminalHoldsOneFrame() async throws {
        let fixture = try DaemonFixture()
        defer { fixture.remove() }
        let control = PtydClient(onEvent: { _ in })
        let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
        defer { control.close(); _ = kill(daemon, SIGTERM) }
        let runtime = SwitchRuntime()
        let terminal = TerminalSession(pairKey: "quiet", cwd: fixture.directory.path, configuration: fixture.config, shellPath: fixture.shell)
        runtime.state.terminal = terminal
        runtime.state.session = WorkspaceSession(id: "quiet", projectId: "p", workspace: "/tmp", worktree: "/tmp", title: "quiet", branch: "b", url: "", createdAt: nil)
        let context = WorkspaceContext(id: "task:quiet", sourceURL: "", title: "quiet")
        let session = SessionWorkspaceCoordinator(model: SessionWorkspaceViewModel(context: context, service: runtime), context: context)
        let deck = SessionWorkspaceDeck()
        // A size no other test draws at, as frames are told apart by it.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 734, height: 418), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = deck
        window.setContentSize(NSSize(width: 734, height: 418))
        window.showInSight()
        defer { terminal.disconnect(); window.contentViewController = nil; window.close() }
        deck.update(workspaces: [session], shown: session)
        try await wait(20)
        await terminal.start()
        try await terminal.waitUntilReady()
        // A steady cursor: a blinking one draws for a minute more.
        try await terminal.submit("printf '\\033[2 qFIRST_%s\\n' quiet")
        try await until("it answers") { await terminal.viewportText()?.contains("FIRST_quiet") == true }
        let view = try XCTUnwrap(Self.views(WorkspaceTerminalView.self, in: try XCTUnwrap(deck.shownPage)).first)
        let size = try XCTUnwrap(view.metal).drawableSize
        try await wait(4000)
        XCTAssertEqual(ChatTranscriptTests.frames(of: size), 1, "only the frame on the screen")
        let drawn = view.submittedFrameCount
        try await terminal.submit("printf 'SECOND_%s\\n' quiet")
        try await until("it answers again") { await terminal.viewportText()?.contains("SECOND_quiet") == true }
        try await until("it is drawn again") { view.submittedFrameCount > drawn }
        XCTAssertEqual(view.metal?.drawableSize, size)
    }

    private static func views<V: NSView>(_ type: V.Type, in view: NSView) -> [V] {
        (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }
    private func wait(_ milliseconds: Int) async throws {
        for _ in 0..<max(1, milliseconds / 10) {
            while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func until(_ what: String, _ done: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await done() { return }
            try await wait(10)
        }
        XCTFail(what)
    }
}
