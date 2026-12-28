import AppKit
import Testing
import WebKit

@MainActor private final class DeckRuntimeFixture: WorkspaceCoordinating {
    var state = SessionWorkspaceState()
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { state }
    func ownsWorkspace(_ context: WorkspaceContext) -> Bool { true }
    func performWorkspaceOperation(_ operation: WorkspaceOperation, in context: WorkspaceContext) {}
    func makeWorkspaceBuild(in context: WorkspaceContext) -> BuildWorkspaceViewModel? { nil }
    func makeWorkspaceRemoval(in context: WorkspaceContext) -> SessionRemovalViewModel? { nil }
    func restartWorkspaceSession(_ id: String, in context: WorkspaceContext) {}
}

@MainActor private func deckCoordinator(id: String, title: String, runtime: DeckRuntimeFixture) -> SessionWorkspaceCoordinator {
    let context = WorkspaceContext(id: id, sourceURL: "", title: title)
    let model = SessionWorkspaceViewModel(context: context, service: runtime)
    return SessionWorkspaceCoordinator(model: model, context: context)
}

@MainActor @Test func deckFirstShowBuildsOneVisiblePage() {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let controller = SessionWorkspaceDeck()
    controller.update(workspaces: [a], shown: a)
    #expect(controller.children.count == 1)
    let page = controller.shownPage
    #expect(page != nil)
    #expect(page?.isHidden == false)
    #expect(page?.superview === controller.view)
}

@MainActor @Test func paneDeckHasOnePageAndLetsTheLastOneGo() async throws {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let b = deckCoordinator(id: "task:b", title: "B", runtime: runtime)
    let controller = SessionWorkspaceDeck(part: .pane)
    controller.update(workspaces: [a, b], shown: a)
    weak var pageA = controller.shownPage
    controller.update(workspaces: [a, b], shown: b)
    #expect(controller.children.count == 1 && controller.view.subviews == [controller.shownPage])
    for _ in 0..<100 where pageA != nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(pageA == nil, "Freed, not hidden")
    controller.update(workspaces: [a, b], shown: a)
    #expect(controller.shownPage != nil && controller.children.count == 1)
}

/// The screen's page is given the next session's model, and keeps nothing of the last one's.
@MainActor @Test func deckShowsTheNextSessionInThePageItHas() async throws {
    let first = DeckRuntimeFixture(), second = DeckRuntimeFixture()
    for (runtime, id) in [(first, "a"), (second, "b")] {
        runtime.state.session = WorkspaceSession(id: id, projectId: "p", workspace: "/tmp", worktree: "/tmp/\(id)", title: id, branch: id, url: "", createdAt: nil)
    }
    var gone: TerminalSession? = TerminalSession()
    let shownTerminal = TerminalSession()
    first.state.terminal = gone
    second.state.terminal = shownTerminal
    var a: SessionWorkspaceCoordinator? = deckCoordinator(id: "task:a", title: "A", runtime: first)
    let b = deckCoordinator(id: "task:b", title: "B", runtime: second)
    let controller = SessionWorkspaceDeck()
    controller.view.frame = NSRect(x: 0, y: 0, width: 600, height: 400)
    controller.update(workspaces: [a!, b], shown: a)
    let page = controller.shownPage
    var pane: TerminalPaneController? { controller.children.first?.children.first as? TerminalPaneController }
    let made = pane.map(ObjectIdentifier.init)
    #expect(made != nil && pane?.session === gone)
    controller.update(workspaces: [a!, b], shown: b)
    #expect(controller.shownPage === page && pane.map(ObjectIdentifier.init) == made && pane?.session === shownTerminal)
    // It follows the session shown, and no longer the last.
    second.state.terminal = nil
    controller.update(workspaces: [a!, b], shown: a)
    controller.update(workspaces: [a!, b], shown: b)
    #expect(controller.children.first?.children.isEmpty == true, "opening its terminal")
    weak let lastModel = a?.model, lastTerminal = gone
    controller.update(workspaces: [b], shown: b)
    a = nil; gone = nil; first.state.terminal = nil
    for _ in 0..<100 where lastModel != nil || lastTerminal != nil { try await Task.sleep(for: .milliseconds(10)) }
    #expect(lastModel == nil && lastTerminal == nil, "the page holds nothing of a session gone")
}

// A pane deck told no pane is open keeps the one it has: switching to a session whose pane is hidden
// leaves the last pane in the column while it shuts, rather than showing the hidden one.
@MainActor @Test func paneDeckWithNoPaneKeepsTheLastOne() {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let b = deckCoordinator(id: "task:b", title: "B", runtime: runtime)
    let controller = SessionWorkspaceDeck(part: .pane)
    controller.update(workspaces: [a, b], shown: a)
    let paneA = controller.shownPage
    controller.update(workspaces: [a, b], shown: nil)
    #expect(controller.shownPage === paneA && paneA?.superview === controller.view)
    controller.update(workspaces: [a, b], shown: b)
    #expect(paneA?.superview == nil && controller.children.count == 1)
    controller.update(workspaces: [b], shown: nil)
    #expect(controller.shownPage != nil, "Still the pane it had")
    controller.update(workspaces: [a], shown: nil)
    #expect(controller.shownPage == nil, "A dropped workspace's pane goes with it")
}

// A dropped workspace's pane is not kept: back in the deck with no pane open, it is not shown.
@MainActor @Test func paneDeckForgetsADroppedWorkspacesPane() {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let controller = SessionWorkspaceDeck(part: .pane)
    controller.update(workspaces: [a], shown: a)
    controller.update(workspaces: [], shown: nil)
    controller.update(workspaces: [a], shown: nil)
    #expect(controller.shownPage == nil && controller.children.isEmpty)
}

// The pane deck sizes as the screen's does: a pane shown again keeps its size until the column has
// settled, then takes the column's.
@MainActor @Test func paneDeckSizesAPaneShownAgainOnceTheColumnSettles() async throws {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let b = deckCoordinator(id: "task:b", title: "B", runtime: runtime)
    let controller = SessionWorkspaceDeck(part: .pane)
    controller.view.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
    controller.update(workspaces: [a, b], shown: a)
    let paneA = try #require(controller.shownPage)
    #expect(paneA.frame.size == NSSize(width: 320, height: 600))
    controller.update(workspaces: [a, b], shown: b)
    controller.view.setFrameSize(NSSize(width: 400, height: 600))
    controller.update(workspaces: [a, b], shown: a)
    let again = try #require(controller.shownPage)
    #expect(again.frame.size == NSSize(width: 320, height: 600), "Not the column's size before it settles")
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    #expect(again.frame.size == NSSize(width: 400, height: 600))
}

@MainActor @Test func deckDroppingAWorkspaceShowsTheNextOneAlone() {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let b = deckCoordinator(id: "task:b", title: "B", runtime: runtime)
    let controller = SessionWorkspaceDeck()
    controller.update(workspaces: [a, b], shown: a)
    let pageA = controller.shownPage
    controller.update(workspaces: [b], shown: b)
    #expect(controller.shownPage === pageA && controller.children.count == 1)
    #expect((controller.children.first as? SessionWorkspaceController)?.model === b.model)
    controller.update(workspaces: [], shown: nil)
    #expect(pageA?.superview == nil && controller.children.isEmpty)
}

@MainActor @Test func deckShownNilTakesThePageDown() {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let controller = SessionWorkspaceDeck()
    controller.update(workspaces: [a], shown: a)
    let page = controller.shownPage
    controller.update(workspaces: [a], shown: nil)
    #expect(controller.shownPage == nil)
    #expect(page?.superview == nil && controller.children.isEmpty)
}

private final class ProbeView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

/// The deck in a real window, which a first responder needs.
@MainActor private func windowed(_ controller: SessionWorkspaceDeck) -> NSWindow {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                          styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = controller
    window.setContentSize(NSSize(width: 400, height: 300))
    window.layoutIfNeeded()
    return window
}

// This and the web view case below pin where the keyboard goes when its page is hidden: back to
// the window. AppKit already does that for a hidden ancestor, so they hold the outcome, not the
// deck's own hand-off.
@MainActor @Test func deckHidingAPageReturnsFirstResponderToTheWindow() throws {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let b = deckCoordinator(id: "task:b", title: "B", runtime: runtime)
    let controller = SessionWorkspaceDeck()
    let window = windowed(controller)
    controller.update(workspaces: [a, b], shown: a)
    let pageA = try #require(controller.shownPage)
    let probe = ProbeView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
    pageA.addSubview(probe)
    window.makeFirstResponder(probe)
    #expect(window.firstResponder === probe)
    controller.update(workspaces: [a, b], shown: b)
    // Where taking the workspace down used to leave it: with the window.
    #expect(window.firstResponder === window)
    window.close()
}

@MainActor @Test func deckWorkspacesListEveryWorkspaceAndShownDeckWorkspaceFollowsRoot() {
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }))
    let runtime = DeckRuntimeFixture()
    let taskContext = WorkspaceContext(id: "task:a", sourceURL: "", title: "A")
    let scratchContext = WorkspaceContext(id: "scratch", sourceURL: "", title: "Terminal")
    let taskModel = SessionWorkspaceViewModel(context: taskContext, service: runtime)
    let scratchModel = SessionWorkspaceViewModel(context: scratchContext, service: runtime)
    let taskChild = coordinator.bindWorkspace(taskModel, context: taskContext, runtime: runtime)
    let scratchChild = coordinator.bindWorkspace(scratchModel, context: scratchContext, runtime: runtime)
    #expect(coordinator.deckWorkspaces.map(ObjectIdentifier.init) == [ObjectIdentifier(taskChild), ObjectIdentifier(scratchChild)])
    #expect(coordinator.shownDeckWorkspace == nil)
    coordinator.root = .sessionWorkspaceCoordinator(taskChild)
    #expect(coordinator.shownDeckWorkspace === taskChild)
    coordinator.root = .sessionWorkspaceCoordinator(scratchChild)
    #expect(coordinator.shownDeckWorkspace === scratchChild)
    coordinator.root = .none
    #expect(coordinator.shownDeckWorkspace == nil)
}

// The browser pane's page holds the keyboard while its session is on screen; switching sessions must
// take it away, or keys typed next reach a page nobody can see.
@MainActor @Test func deckHidingAPageTakesTheKeyboardFromAWebViewInIt() throws {
    let runtime = DeckRuntimeFixture()
    let a = deckCoordinator(id: "task:a", title: "A", runtime: runtime)
    let b = deckCoordinator(id: "task:b", title: "B", runtime: runtime)
    let controller = SessionWorkspaceDeck()
    let window = windowed(controller)
    controller.update(workspaces: [a, b], shown: a)
    let pageA = try #require(controller.shownPage)
    let page = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
    pageA.addSubview(page)
    window.makeFirstResponder(page)
    let focused = window.firstResponder as? NSView
    #expect(focused === page || focused?.isDescendant(of: page) == true)
    controller.update(workspaces: [a, b], shown: b)
    // Where taking the workspace down used to leave it: with the window.
    #expect(window.firstResponder === window)
    window.close()
}

// A system light/dark switch reaches the session on screen, and the next one shown is in it too.
@MainActor @Test func deckPagesFollowTheAppAppearance() async throws {
    _ = NSApplication.shared
    let saved = NSApp.appearance
    defer { NSApp.appearance = saved }
    NSApp.appearance = NSAppearance(named: .darkAqua)
    let runtime = DeckRuntimeFixture()
    // A scratch workspace shows a terminal without a session behind it.
    let a = deckCoordinator(id: "scratch", title: "A", runtime: runtime)
    let b = deckCoordinator(id: "scratch", title: "B", runtime: runtime)
    let deck = SessionWorkspaceDeck()
    let window = windowed(deck)
    defer { window.contentViewController = nil; window.close() }
    func dark() -> Bool? { deck.shownPage.map { $0.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua } }
    deck.update(workspaces: [a, b], shown: a)
    #expect(dark() == true)
    NSApp.appearance = NSAppearance(named: .aqua)
    for _ in 0..<100 where dark() != false { try await Task.sleep(for: .milliseconds(10)) }
    #expect(dark() == false)
    deck.update(workspaces: [a, b], shown: b)
    #expect(dark() == false)
}
