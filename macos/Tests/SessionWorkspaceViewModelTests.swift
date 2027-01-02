import AppKit
import Foundation
import Observation
import Testing
import XCTest
import WebKit

@MainActor @Observable private final class WorkspaceFixture: WorkspaceServing {
    var state = SessionWorkspaceState()
    var tabShell: TerminalSession?
    func workspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) -> TerminalSession? { tabShell }
    var pins: [String] = []
    var renames: [String] = []
    var suggestion: () async throws -> String = { throw SessionNameUnavailable() }
    func toggleWorkspacePin(_ session: String) { pins.append(session) }
    func renameWorkspaceSession(_ session: String, to name: String) { renames.append("\(session)=\(name)") }
    func suggestWorkspaceName(_ session: String) async throws -> String { try await suggestion() }
    var actions: [SessionWorkspaceViewModel.Action] = []
    var contextIDs: [String] = []
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { state }
    var chatReads = 0
    var thread: JSONValue = .null
    func sessionChat(_ session: String, since: String?, older: Bool) async throws -> JSONValue {
        chatReads += 1
        guard thread != .null else { return ["revision": "", "agent": ["asking": .bool(false)], "snapshot": nil] }
        return ["revision": "t1", "agent": ["asking": .bool(false)], "snapshot": ["snapshotSequence": 1, "thread": thread]]
    }
    func agentTranscript(cli: String, worktree: String, since: String?, conversation: String?) async throws -> AgentTranscript {
        return AgentTranscript(revision: "", turns: [], hooks: nil)
    }
    func record(_ action: SessionWorkspaceViewModel.Action, in context: WorkspaceContext) {
        actions.append(action); contextIDs.append(context.id)
    }
}

@MainActor private final class CountingWorkspaceFactory: WorkspaceFeatureFactory {
    let native = NativeWorkspaceFeatureFactory()
    var creations = 0
    func workspace(context: WorkspaceContext, service: any WorkspaceServing) -> SessionWorkspaceViewModel {
        creations += 1; return native.workspace(context: context, service: service)
    }
    func removal(service: any SessionRemoving, record: WorkspaceSession, projects: [Project], sessions: [WorkspaceSession],
                 didRemove: @escaping ([WorkspaceSession]) async -> Void, finished: @escaping () -> Void) -> SessionRemovalViewModel {
        native.removal(service: service, record: record, projects: projects, sessions: sessions, didRemove: didRemove, finished: finished)
    }
    func build(api: APIClient, project: Project, session: WorkspaceSession,
               terminalFactory: @escaping () throws -> any BuildTerminal) -> BuildWorkspaceViewModel {
        native.build(api: api, project: project, session: session, terminalFactory: terminalFactory)
    }
    func buildDestination(runtime: BuildWorkspaceViewModel) -> BuildDestinationViewModel {
        native.buildDestination(runtime: runtime)
    }
}

/// The title menu's Pin and Auto Rename: the agent's name is saved, but never over one typed meanwhile.
@MainActor @Test func theTitleMenuPinsAndNamesItsSession() async {
    let context = WorkspaceContext(id: "task:s", sourceURL: "", title: "")
    let service = WorkspaceFixture(), model = SessionWorkspaceViewModel(context: context, service: service)
    model.togglePin(); await model.autoRename()
    #expect(service.pins.isEmpty && service.renames.isEmpty && model.namingError == nil, "no session, nothing to name")
    service.state.session = WorkspaceSession(id: "s", projectId: "p", workspace: "/tmp", worktree: "/tmp/s", title: "",
                                             branch: "s", url: "", createdAt: nil)
    model.togglePin()
    #expect(service.pins == ["s"])
    await model.autoRename()
    #expect(service.renames.isEmpty && model.namingError != nil && !model.naming)
    model.run()
    #expect(model.namingError == nil, "a Run has the title to itself")
    service.suggestion = { "Better name" }
    await model.autoRename()
    #expect(service.renames == ["s=Better name"] && model.namingError == nil && !model.naming)
    service.suggestion = { service.state.session?.name = "Typed"; return "Late name" }
    await model.autoRename()
    #expect(service.renames == ["s=Better name"], "a name typed while the agent thought stays")
}

/// The chat's quick menu: there only beside the conversation, and what it opens comes in the pane, once.
@MainActor @Test func theQuickMenuOpensChangesInThePane() {
    #expect(!SessionQuickMenu.fits(930) && SessionQuickMenu.fits(934))
    let context = WorkspaceContext(id: "task:s", sourceURL: "", title: "")
    let service = WorkspaceFixture(), model = SessionWorkspaceViewModel(context: context, service: service)
    model.onAction = { [weak service, weak context] action in if let context { service?.record(action, in: context) } }
    func session(_ url: String) -> WorkspaceSession {
        WorkspaceSession(id: "s", projectId: "p", workspace: "/tmp", worktree: "/tmp/s", title: "", branch: "s", url: url, createdAt: nil)
    }
    service.state.session = session("session:s")
    service.state.connected = true; service.state.canPresent = true
    model.setActive(true)
    #expect(model.pullRequestNumber == nil)
    context.setPane(.off)
    model.openChanges()
    #expect(service.actions.last == .operation(.changes))
    let asked = service.actions.count
    context.setPane(.diff)
    model.openChanges()
    #expect(service.actions.count == asked && context.pane == .diff, "Changes on screen stays")
    service.state.session = session("https://github.com/o/r/pull/482")
    #expect(model.pullRequestNumber == "#482")
    service.state.session = session("https://x.atlassian.net/browse/PROJ-1")
    #expect(model.pullRequestNumber == nil, "a ticket is no pull request")
}

/// The toolbar's toggle shows and hides the pane as it was; Diff's tab opens through the app,
/// which loads the changes first.
@MainActor @Test func thePaneTogglesAndDiffOpensThroughTheApp() throws {
    let context = WorkspaceContext(id: "task:picker", sourceURL: "", title: "")
    let service = WorkspaceFixture(), model = SessionWorkspaceViewModel(context: context, service: service)
    model.onAction = { [weak service, weak context] action in
        if let context { service?.record(action, in: context) }
    }
    service.state.session = WorkspaceSession(id: "picker", projectId: "p", workspace: "/tmp", worktree: "/tmp/picker", title: "Picker",
                                             branch: "picker", url: "", createdAt: nil)
    model.setActive(true)
    let page = try #require(context.open("https://example.test/picker"))
    model.setContextPresented(false)
    #expect(!model.showsPage, "the toggle hides the pane")
    model.setContextPresented(true)
    #expect(model.showsPage && context.activePage === page, "and brings it back on the same page")
    service.state.connected = true
    context.openTool(.changes)
    context.select(.page(page))
    model.selectTab(.tool(.changes))
    #expect(service.actions.last == .operation(.changes), "Diff's tab goes through the app")
    #expect(model.startPageTools().map(\.id) == ["files", "terminal", "chat"], "Diff is open: it is not offered again")
    context.close(.tool(.changes))
    #expect(model.startPageTools().map(\.id) == ["files", "terminal", "diff", "chat"])
    context.openTool(.files)
    context.openTool(.terminal)
    #expect(model.startPageTools().map(\.id) == ["files", "terminal", "diff", "chat"],
            "Files and Terminal are offered again: they may have many tabs")
    #expect(model.shellTitle(.terminal) == "picker" && model.shellTitle(WorkspaceToolTab(.terminal, number: 2)) == "picker 2",
            "a Terminal tab goes by its worktree's folder, numbered past the first")
}

@MainActor @Test func workspaceModelComputesPaneVisibilityAndGatesOperationsAgainstCurrentState() throws {
    let context = WorkspaceContext(id: "task:one", sourceURL: "", title: "")
    let service = WorkspaceFixture(), model = SessionWorkspaceViewModel(context: context, service: service)
    model.onAction = { [weak service, weak context] action in
        if let context { service?.record(action, in: context) }
    }
    #expect(!model.showsTerminal && model.showsPage && !model.canRemove)
    service.state.session = WorkspaceSession(id: "one", projectId: "p", workspace: "/tmp", worktree: "/tmp/one", title: "One",
                                             branch: "one", url: "", createdAt: nil)
    service.state.project = Project(id: "p", name: "Project", repo: "", color: nil, workspace: "/tmp", ide: "xcode")
    // A session with no page of its own opens on its terminal alone; the pane is one toggle away.
    #expect(model.showsTerminal && !model.showsPage && model.canToggleContext && !model.canRun)
    model.setContextPresented(!model.showsPage); #expect(context.pane == .term && model.showsPage)
    model.setContextPresented(!model.showsPage); #expect(context.pane == .off && !model.showsPage)
    _ = try #require(context.open("https://example.test/context"))
    // Opening a page brings the pane back with it.
    #expect(context.pane == .term && model.showsPage && model.canToggleContext)
    model.setContextPresented(!model.showsPage); #expect(context.pane == .off && !model.showsPage)
    model.setContextPresented(!model.showsPage); #expect(context.pane == .term && model.showsPage)
    context.setPane(.diff)
    #expect(model.showsTerminal && model.showsChanges && model.showsPage)
    service.state.connected = true; service.state.canPresent = true
    service.state.editorLabel = "Open Xcode"
    #expect(model.canRun && model.canRemove && model.canRestart && model.canOpenExternal)
    model.openEditor(); model.run(); model.remove(); model.restart()
    #expect(service.actions == [.operation(.openEditor), .run, .remove, .restart])
    service.state.changingSession = true
    model.openEditor(); model.run(); model.remove(); model.restart()
    #expect(service.actions.count == 4 && !model.canRun && !model.canRemove)
    service.state.changingSession = false; service.state.canPresent = false
    model.run(); model.remove(); model.restart()
    #expect(service.actions.count == 4)
    service.state.connected = false
    #expect(!model.canShowChanges)
}

@MainActor @Test func workspaceModelRefreshesOnlyVisibleReviewsAndRetainsIdentity() throws {
    let service = WorkspaceFixture(), factory = CountingWorkspaceFactory(), viewer = ViewerStore()
    viewer.prepareContext = { [service] context in
        context.configureWorkspace(factory: factory, service: service)
        context.workspaceViewModel?.onAction = { [weak service, weak context] action in
            if let context { service?.record(action, in: context) }
        }
    }
    let context = viewer.select(id: "task:prepared", url: "", title: "Prepared")
    let model = try #require(context.workspaceViewModel)
    let document = try #require(context.openFile("/tmp/Workspace.swift"))
    _ = viewer.select(id: "task:prepared", url: "", title: "Prepared")
    #expect(viewer.active === context && context.workspaceViewModel === model && factory.creations == 1)
    #expect(context.activeDocument === document)
    service.state.session = WorkspaceSession(id: "prepared", projectId: "p", workspace: "/tmp", worktree: "/tmp/prepared",
                                             title: "Prepared", branch: "prepared", url: "", createdAt: nil)
    context.setPane(.diff)
    #expect(model.active && service.actions == [.operation(.prepareChanges)] && service.contextIDs == ["task:prepared"])
    context.setReviewSection(.history)
    #expect(service.actions.count == 2)
    context.setReviewSection(.history); model.setActive(true)
    #expect(service.actions.count == 2)
    let inputs = model.reviewInputs
    service.state.reviewBase = "main"
    #expect(model.reviewInputs != inputs)
    model.reviewStateChanged(); #expect(service.actions.count == 3)
    model.reviewStateChanged(); #expect(service.actions.count == 3)
    viewer.deactivate(); model.prepareChanges(); #expect(!model.active && service.actions.count == 3)
    context.setPane(.term)
    _ = viewer.select(id: "task:prepared", url: "", title: "Prepared")
    #expect(model.active && service.actions.count == 3)
}

@MainActor @Test func workspaceModelDoesNotRetainItsContextOrRuntime() {
    var context: WorkspaceContext? = WorkspaceContext(id: "scratch", sourceURL: "", title: "")
    var service: WorkspaceFixture? = WorkspaceFixture()
    let model = SessionWorkspaceViewModel(context: context!, service: service!)
    #expect(model.showsTerminal)
    context = nil; service = nil
    #expect(!model.showsTerminal && !model.canRestart)
    model.openTerminal(); model.setActive(true)
}

@MainActor @Test func workspaceKeepsEveryTerminalStyleCurrentAcrossReplacementAndFontChanges() throws {
    let runtime = WorkspaceFixture(), viewer = ViewerStore()
    let terminal = TerminalSession(), build = TerminalSession(), replacement = TerminalSession()
    defer { terminal.disconnect(); build.disconnect(); replacement.disconnect() }
    runtime.state.session = WorkspaceSession(id: "terminals", projectId: "p", workspace: "/tmp", worktree: "/tmp/terminals",
        title: "Terminals", branch: "terminals", url: "", createdAt: nil)
    runtime.state.terminal = terminal; runtime.state.buildTerminal = build
    viewer.prepareContext = { $0.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: runtime) }
    let context = viewer.select(id: "task:terminals", url: "", title: "Terminals")
    let model = try #require(context.workspaceViewModel)
    // Which pane is on screen is the view's `if`; the model only carries the style, and to
    // every terminal it holds, shown or not, so a pane draws correctly the moment it appears.
    runtime.state.terminalStyle = TerminalStyle(font: CodeFont(size: 19)); model.terminalStateChanged()
    #expect(terminal.presentation.style.font.size == 19 && build.presentation.style.font.size == 19)
    viewer.deactivate()
    runtime.state.terminalStyle = TerminalStyle(font: CodeFont(size: 20)); model.terminalStateChanged()
    #expect(terminal.presentation.style.font.size == 20 && build.presentation.style.font.size == 20)
    _ = viewer.select(id: "task:terminals", url: "", title: "Terminals")
    runtime.state.terminal = replacement; model.terminalStateChanged()
    #expect(replacement.presentation.style.font.size == 20)
    #expect(terminal.termID == nil && build.termID == nil && replacement.termID == nil)
    viewer.deactivate()
}

@MainActor @Test(.timeLimit(.minutes(1))) func workspaceOwnsDocumentActivationAndStyleWithoutRenderingViews() async throws {
    let runtime = WorkspaceFixture(), viewer = ViewerStore()
    let diffService = DiffFixture(), historyService = HistoryFixture(), fileService = FileFixture()
    let base = URL(string: "http://127.0.0.1:9")!
    runtime.state.session = WorkspaceSession(id: "documents", projectId: "p", workspace: "/tmp", worktree: "/tmp/documents",
        title: "Documents", branch: "documents", url: "", createdAt: nil)
    runtime.state.connected = true
    let diff = DiffViewModel(worktree: "/tmp/documents", baseURL: base, service: diffService)
    let history = GitHistoryViewModel(worktree: "/tmp/documents", baseURL: base, service: historyService, pageSize: 2)
    runtime.state.diff = diff; runtime.state.history = history
    viewer.prepareContext = { context in context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: runtime) }
    let context = viewer.select(id: "task:documents", url: "", title: "Documents")
    let workspace = try #require(context.workspaceViewModel)
    let file = try #require(context.openFile("/tmp/documents/File.swift")), surface = BufferFixture()
    file.connect(service: fileService, makeSurface: { surface })
    await file.waitForLoad()
    #expect(file.loaded && file.presentation.active && !diff.presentation.active && !history.presentation.active)
    surface.edit("keep this unsaved buffer")
    context.setPane(.diff)
    await diff.waitForRefresh()
    #expect(!file.presentation.active && file.dirty && file.surface === surface && !surface.disposed)
    // Code's one view reads the changes and the commits itself: neither has a page of its own here.
    #expect(diff.peeking && !diff.presentation.active && diff.snapshot != nil && !history.reading)
    context.setPane(.diff); workspace.reviewStateChanged()
    #expect(await diffService.calls == 1)
    context.setReviewSection(.history)
    await history.waitForList(); await history.waitForDetail()
    #expect(history.reading && !history.presentation.active)
    #expect(history.patch != nil && history.patch?.actions == nil)
    history.loadMore(); await history.waitForList()
    let selection = history.selectedSHA, patch = try #require(history.patch)
    let count = await historyService.calls.count
    runtime.state.appearance = .dark; runtime.state.documentFont = CodeFont(size: 19)
    workspace.documentStateChanged(); workspace.documentStateChanged()
    #expect(history.patch === patch && patch.presentation.appearance == .dark && patch.presentation.font.size == 19)
    #expect(await historyService.calls.count == count && history.selectedSHA == selection)
    #expect(surface.appearances.last == .dark && surface.fonts.last?.size == 19)
    viewer.deactivate()
    #expect(!history.reading && history.patch == nil && !patch.presentation.active)
    #expect(file.loaded && file.surface === surface)
    _ = viewer.select(id: "task:documents", url: "", title: "Documents")
    await history.waitForList(); await history.waitForDetail()
    #expect(history.commits.count == 3 && history.selectedSHA == selection && history.reading)
    context.select(.file(file)); await file.waitForLoad()
    #expect(!history.reading && file.presentation.active && file.surface === surface)
    #expect(surface.content == "keep this unsaved buffer")
    #expect(await fileService.reads == 1)
    #expect(file.presentation.active && file.surface === surface)
    viewer.deactivate(); diff.disconnect(); history.hide(); file.dispose()
}

@MainActor @Test(.timeLimit(.minutes(1))) func workspaceReplacementAndReconnectDeactivateObsoleteDocumentModels() async throws {
    let runtime = WorkspaceFixture(), viewer = ViewerStore(), base = URL(string: "http://127.0.0.1:9")!
    let service = DiffFixture()
    let old = DiffViewModel(worktree: "/tmp/old", baseURL: base, service: service)
    runtime.state.session = WorkspaceSession(id: "p", projectId: "p", workspace: "/tmp", worktree: "/tmp/p",
        title: "P", branch: "p", url: "", createdAt: nil)
    runtime.state.connected = true; runtime.state.diff = old
    viewer.prepareContext = { $0.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: runtime) }
    let context = viewer.select(id: "task:p", url: "", title: "P")
    let model = try #require(context.workspaceViewModel)
    context.setPane(.diff)
    let fresh = DiffViewModel(worktree: "/tmp/fresh", baseURL: base, service: service)
    runtime.state.diff = fresh; model.documentStateChanged()
    await fresh.waitForRefresh()
    #expect(!old.peeking && !old.presentation.active)
    #expect(fresh.peeking && fresh.snapshot?.diff == "diff for /tmp/fresh")
    // Offline, the diff stops refreshing but keeps showing the last changes it loaded.
    runtime.state.connected = false; model.reviewStateChanged()
    #expect(!fresh.peeking && fresh.snapshot?.diff == "diff for /tmp/fresh")
    runtime.state.connected = true; model.reviewStateChanged(); await fresh.waitForRefresh()
    #expect(fresh.peeking && fresh.snapshot != nil)
    viewer.deactivate(); old.disconnect(); fresh.disconnect()
}

// A page's X lets the page and its web view go. A lone page can be closed, a New Tab too: the panel then shows its
// empty state, which has nothing to close.
@MainActor @Test func aPageOffersCloseUnlessItIsTheLoneBlankPageOfAPanel() throws {
    let service = WorkspaceFixture()
    let session = WorkspaceContext(id: "task:close", sourceURL: "", title: "Session")
    let model = SessionWorkspaceViewModel(context: session, service: service)
    let page = try #require(session.open("https://example.test/close"))
    #expect(model.offersClose(.page(page)))
    let blank = session.openBlankPage()
    #expect(model.offersClose(.page(page)) && model.offersClose(.page(blank)))
    session.close(page)
    #expect(session.pages.count == 1 && model.offersClose(.page(blank)))
    session.closeByHand(.page(blank))
    #expect(session.emptyPage === blank && !model.offersClose(.page(blank)))
}

// The blank page the pane opens for itself is a New Tab in its strip, as Raycast's is; New Tab takes
// it rather than opening a second.
@MainActor @Test func thePanesOwnBlankPageIsItsNewTab() throws {
    let scratch = WorkspaceContext(id: "scratch", sourceURL: "", title: "Terminal")
    scratch.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: WorkspaceFixture())
    scratch.workspaceViewModel?.setContextPresented(true)
    let filler = scratch.openBlankPage()
    scratch.fillerPageID = filler.id
    #expect(scratch.stripTabs.map(\.id) == [filler.id])
    let files = WorkspaceToolTab(.files, number: 1)
    scratch.openTool(.files)
    #expect(scratch.stripTabs.map(\.id).contains(files.id))
    #expect(scratch.openBlankPage() === filler && scratch.fillerPageID == nil && scratch.stripTabs.count == 2)
}

// A New Tab is a tab, so cycling reaches it.
@MainActor @Test func cyclingReachesANewTab() throws {
    let context = WorkspaceContext(id: "task:panel", sourceURL: "", title: "Panel")
    let filler = context.openBlankPage()
    let page = try #require(context.open("https://example.test/cycle"))
    #expect(context.activeID == page.id)
    context.cycle(1)
    #expect(context.activeID == filler.id)
}

// A pick from a blank tab swaps in place only when it opens a new tab there; selecting a tab already
// open closes the blank as any tab closes, which the strip animates.
@MainActor @Test func aBlankTabSwapsInPlaceOnlyForANewTab() throws {
    let context = WorkspaceContext(id: "task:swap", sourceURL: "", title: "Swap")
    context.openTool(.changes)
    _ = context.openBlankPage()
    var edits = context.tabEdits
    context.openTool(.simulator, replacingBlank: true)
    #expect(context.tabEdits == edits && context.activeTool == .simulator && context.pages.isEmpty)
    _ = context.openBlankPage()
    edits = context.tabEdits
    context.openTool(.changes, replacingBlank: true)
    #expect(context.tabEdits > edits && context.activeTool == .changes && context.pages.isEmpty)

    let path = NSTemporaryDirectory() + "blank-swap-\(UUID().uuidString).txt"
    try "text".write(toFile: path, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(atPath: path) }
    _ = context.openBlankPage()
    edits = context.tabEdits
    let file = try #require(context.openFile(path))
    #expect(context.tabEdits == edits && context.activeID == file.id && context.pages.isEmpty)
    _ = context.openBlankPage()
    edits = context.tabEdits
    #expect(context.openFile(path) === file)
    #expect(context.tabEdits > edits && context.activeID == file.id && context.pages.isEmpty)
}



// Live Monitor was a tool once: a pane saved with its tab opens on what is left.
@MainActor @Test func aSavedTabOfAToolThatIsGoneIsLeftOut() {
    let saved = ContextSnapshot(activeID: "tool:live", tabOrder: ["tool:files", "tool:live"], tools: ["files", "live"])
    let context = WorkspaceContext(id: "task:gone", sourceURL: "", title: "Gone", snapshot: saved)
    #expect(context.tools == [.files] && context.activeTool == .files && context.pane == .term)
    let alone = WorkspaceContext(id: "task:alone", sourceURL: "", title: "Alone",
                                 snapshot: ContextSnapshot(activeID: "tool:live", tabOrder: ["tool:live"], tools: ["live"]))
    #expect(alone.tools.isEmpty && alone.activeID == nil && alone.pane == .term)
}

// The strip's icons: one a kind, in a fixed order, Simulator and Output only where there is one. An icon goes back to its kind's
// tab, or opens the first, and a tab closed gives way to another of its kind.
@MainActor @Test func theStripListsTheKindsThereAreAndGoesBackToEachsTab() async throws {
    let context = WorkspaceContext(id: "task:kinds", sourceURL: "", title: "")
    let service = WorkspaceFixture(), model = SessionWorkspaceViewModel(context: context, service: service)
    model.onAction = { [weak service, weak context] action in
        guard let context else { return }
        switch action {
        case .selectTab(let id): context.tab(id).map(context.select)
        case .newTab: context.openBlankPage()
        default: service?.record(action, in: context)
        }
    }
    #expect(model.paneKinds == [.web], "no worktree")
    service.state.session = WorkspaceSession(id: "kinds", projectId: "p", workspace: "/tmp", worktree: "/tmp/kinds", title: "", branch: "kinds", url: "", createdAt: nil)
    service.state.connected = true; service.state.canPresent = true
    model.setActive(true)
    #expect(model.paneKinds == [.code, .terminal, .web, .chat])
    service.state.buildTerminal = TerminalSession()
    #expect(model.paneKinds.last == .output)

    model.showKind(.terminal)
    model.addTab(.terminal)
    let second = WorkspaceToolTab(.terminal, number: 2)
    #expect(context.activeID == second.id && PaneTabRow.shows(context))
    context.select(.tool(.terminal))
    model.addTab(.code)
    #expect(context.kind == .code && !PaneTabRow.shows(context), "Code draws its own row, in its view")
    context.openTool(.changes)
    #expect(context.tabs(of: .code).first?.isChanges == true && !model.offersClose(.tool(.changes)), "pinned first, with no Close")
    context.close(.tool(.changes))
    model.showKind(.terminal)
    #expect(context.activeID == WorkspaceToolTab.terminal.id && context.tabs(of: .terminal).count == 2, "the one shown last")
    context.close(.tool(.terminal))
    #expect(context.activeID == second.id, "another of its kind")

    model.showKind(.output)
    #expect(context.kind == .output && !context.snapshot.tools!.contains("output"), "never saved")
    service.state.buildTerminal = nil
    model.leaveEnded(.output)
    #expect(context.kind != .output && !model.paneKinds.contains(.output))

    context.tabs.forEach(context.close)
    #expect(context.openFile("/tmp/kinds/a.swift", line: 1) != nil)
    #expect(!PaneTabRow.shows(context), "a file's tab is in Code's own row, over the file")
    context.tabs.forEach(context.close)
    try await settle { context.tabs.isEmpty }
    context.fillerPageID = context.openBlankPage().id
    model.addTab(.web)
    model.addTab(.web)
    #expect(context.tabs(of: .web).count == 2 && context.pages.allSatisfy(\.controls.isBlank), "as many empty web tabs as are asked for")
    context.tabs.forEach(context.close)
    let blank = context.openBlankPage()
    context.closeByHand(.page(blank))
    #expect(!model.offersClose(.page(blank)) && context.activePage === blank && model.showsInspector, "the empty page has nothing to close")
}

// Maximize Panel lasts only while the pane is open: shut by any route, the pane comes back at its
// own width.
@MainActor @Test func aShutPaneComesBackUnmaximizedWhateverShutIt() throws {
    let scratch = WorkspaceContext(id: "scratch", sourceURL: "", title: "Terminal")
    let service = WorkspaceFixture()
    service.state.canPresent = true
    scratch.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let model = try #require(scratch.workspaceViewModel)
    model.setActive(true)
    model.setContextPresented(true)
    model.toggleMaximizedPane()
    #expect(model.paneMaximized)
    scratch.setPane(.off)
    #expect(!model.paneMaximized)
    model.setContextPresented(true)
    #expect(model.showsInspector && !model.paneMaximized)
}

@MainActor @Test func aNativeTabStreamsAtTheReceiversSizeWithoutAcceptingClicks() async throws {
    let context = WorkspaceContext(id: "task:panel", sourceURL: "", title: "Panel")
    let service = WorkspaceFixture()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    context.openTool(.files)
    let files = try #require(context.activeID)
    context.openTool(.files, another: true)
    let other = try #require(context.activeID)
    defer { context.remotePanel?.end() }
    var request = RemoteBrowserRequest(task: "panel", tab: files, width: 360, height: 720)
    let frame = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(context.activeID == files)
    #expect(frame.tabs.map(\.id).contains(other))
    #expect(!frame.acceptsInput)
    #expect(context.remotePanel?.surface.bounds.size == CGSize(width: 360, height: 720))
    #expect(try frame.sample().numSamples == 1)
    let surface = try #require(context.remotePanel?.surface)
    let image = try await PanelSnapshot.capture(surface, scale: 1)
    let bitmap = NSBitmapImageRep(cgImage: image)
    let background = bitmap.colorAt(x: 0, y: 0)
    let visible = stride(from: 0, to: image.height, by: 4).contains { y in
        stride(from: 0, to: image.width, by: 4).contains { x in bitmap.colorAt(x: x, y: y) != background }
    }
    #expect(visible, "The captured Files pane contains more than its window background.")
    context.select(try #require(context.tab(other)))
    request.cursor = frame.cursor
    let pinned = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(pinned.tab == files && context.activeID == other)
    request.cursor = pinned.cursor
    request.input = .init(x: 0.25, y: 0.25)
    await #expect(throws: BackendError.self) {
        _ = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    }
    request = .init(task: "panel", tab: other, width: 720, height: 360)
    let next = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    #expect(next.tab == other && next.cursor != frame.cursor)
    #expect(context.remotePanel?.surface.bounds.size == CGSize(width: 720, height: 360))
}

@MainActor @Test(.timeLimit(.minutes(1))) func aCapturedTerminalKeepsDrawingOffscreen() async throws {
    _ = NSApplication.shared
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let control = PtydClient(onEvent: { _ in })
    let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
    defer { control.close(); _ = kill(daemon, SIGTERM) }
    let context = WorkspaceContext(id: "task:term", sourceURL: "", title: "Terminal")
    let service = WorkspaceFixture()
    let shell = TerminalSession(pairKey: "panel", cwd: fixture.directory.path, paired: true,
                                configuration: fixture.config, shellPath: fixture.shell)
    service.tabShell = shell
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    context.openTool(.terminal)
    defer { context.remotePanel?.end(); shell.disconnect() }
    let request = RemoteBrowserRequest(task: "term", tab: context.activeID, width: 600, height: 400, lowData: false)
    _ = try await BrowserViewport.frame(in: context, viewer: "phone", request: request)
    let viewport = try #require(context.remotePanel)
    #expect(viewport.surface.window?.alphaValue == 0 && viewport.surface.window?.ignoresMouseEvents == true)
    await shell.start()
    try await shell.waitUntilReady()
    shell.applyPresentation(focus: false)
    #expect(shell.surface.isSurfaceVisible)
    let initial = try await PanelSnapshot.capture(viewport.surface, scale: 1)
    let before = try #require(shell.surface.attachedPlatformView?.submittedFrameCount)
    try await shell.writeAgentInput("echo UPDATED_$((40+2))\r")
    for _ in 0..<100 {
        if let text = await shell.liveGridText(), text.contains("UPDATED_42"),
           (shell.surface.attachedPlatformView?.submittedFrameCount ?? 0) > before { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(await shell.liveGridText()?.contains("UPDATED_42") == true)
    #expect(try #require(shell.surface.attachedPlatformView?.submittedFrameCount) > before)
    let updated = try await PanelSnapshot.capture(viewport.surface, scale: 1)
    #expect(!CFEqual(initial.dataProvider?.data, updated.dataProvider?.data))
    // Shown here too, and then no longer: whoever watches it from elsewhere goes on seeing what it writes.
    let host = NSScrollView(), window = NSWindow.aside(host, width: 600, height: 400)
    defer { window.close() }
    var last = updated
    for shown in [true, false, true, false] {
        if shown { viewport.attach(to: host) } else { viewport.detach(from: host) }
        shell.applyPresentation(focus: false)
        let view = try #require(shell.surface.attachedPlatformView)
        #expect(view.window === (shown ? window : viewport.surface.window) && shell.surface.isSurfaceVisible)
        #expect((view.layer === view.metal) == shown, "drawn on the screen only where it can be seen")
        try await shell.writeAgentInput("clear; echo SHOWN_\(shown)_$RANDOM$RANDOM\r")
        var next = last
        for _ in 0..<150 where CFEqual(next.dataProvider?.data, last.dataProvider?.data) {
            try await Task.sleep(for: .milliseconds(20))
            next = try await PanelSnapshot.capture(viewport.surface, scale: 1)
        }
        #expect(!CFEqual(next.dataProvider?.data, last.dataProvider?.data), "shown here: \(shown)")
        last = next
    }
    viewport.end()
    #expect(shell.captureViewport == nil)
    #expect(!shell.surface.isSurfaceVisible)
}

/// An Xcode session's toolbar leads with its title alone: the IDE, Run and the run destination are in the title's menu.
@MainActor @Test func aBuildableSessionLeadsWithItsTitleAlone() {
    let context = WorkspaceContext(id: "task:title", sourceURL: "", title: "")
    let service = WorkspaceFixture(), model = SessionWorkspaceViewModel(context: context, service: service)
    service.state.session = WorkspaceSession(id: "title", projectId: "p", workspace: "/tmp", worktree: "/tmp/title", title: "Title",
                                             branch: "title", url: "", createdAt: nil)
    service.state.project = Project(id: "p", name: "Project", repo: "", color: nil, workspace: "/tmp", ide: "xcode")
    var leading: [WindowToolbarItem] { SessionWorkspaceToolbar(context: context, model: model).toolbar.leading }
    #expect(leading.map(\.id) == ["title"])
    let shown = leading[0].content?.make() as? SessionWorkspaceBuildTitle
    #expect(shown != nil)
    // Another session's title is told to the view that is there.
    let other = SessionWorkspaceViewModel(context: context, service: service)
    if let shown, let content = SessionWorkspaceToolbar(context: context, model: other).toolbar.leading.first?.content {
        #expect(content.key == leading[0].content?.key)
        content.update(shown)
        #expect(shown.model === other)
    }
    service.state.project?.ide = "vscode"
    #expect(leading.map(\.id) == ["title"] && leading[0].content?.make() is PageTitle)
    // Its project's name goes before its own, but never twice, nor where there is no session.
    service.state.title = "Title"
    #expect(model.projectName == "Project")
    service.state.title = "Project"
    #expect(model.projectName == nil)
    service.state.title = "Title"; service.state.session = nil
    #expect(model.projectName == nil)
}

@MainActor private func views<V: NSView>(_ type: V.Type, in root: NSView) -> [V] {
    ((root as? V).map { [$0] } ?? []) + root.subviews.flatMap { views(type, in: $0) }
}

/// The pane's body shows one tab at a time: a new tab's cards, then what one of them opens. The web pages' view stays, hidden, for coming back.
@MainActor @Test func aNewTabsCardOpensInThePaneInItsPlace() async throws {
    _ = NSApplication.shared
    let context = WorkspaceContext(id: "task:cards", sourceURL: "", title: "Cards")
    let service = WorkspaceFixture()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let model = try #require(context.workspaceViewModel)
    service.state.session = WorkspaceSession(id: "cards", projectId: "p", workspace: "/tmp", worktree: "/tmp/cards", title: "Cards",
                                             branch: "cards", url: "", createdAt: nil)
    model.setActive(true)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let body = WorkspaceBodyController(context: context, model: model)
    window.contentViewController = body
    window.setContentSize(NSSize(width: 420, height: 640))
    defer { window.contentViewController = nil; window.close() }
    window.showAside()
    func settle(_ done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { body.view.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
    }

    context.openBlankPage()
    try await settle { !views(BrowserWebStart.self, in: body.view).isEmpty }
    #expect(views(BrowserWebStart.self, in: body.view).count == 1)

    context.findVisible = true
    try await settle { window.firstResponder is NSTextView }
    #expect((window.firstResponder as? NSTextView)?.isFieldEditor == true, "Find takes the keyboard as it is asked for")

    context.worktreeFiles.treeShown = true
    context.openTool(.files)
    try await settle { body.children.count == 2 }
    let pages = try #require(views(BrowserSurfaceHost.self, in: body.view).first)
    #expect(pages.isHiddenOrHasHiddenAncestor && body.view.subviews.filter { !$0.isHidden }.count == 1, "one tab's view on show")
    #expect(!((window.firstResponder as? NSView)?.isDescendant(of: pages) ?? false) && (window.firstResponder as? NSTextView)?.isFieldEditor != true,
            "a hidden view keeps no keyboard")

    let tree = try #require(views(FileTreePanel.self, in: body.view).first)
    context.pages.first.map { context.select(.page($0)) }
    try await settle { !pages.isHiddenOrHasHiddenAncestor }
    #expect(views(BrowserSurfaceHost.self, in: body.view).first === pages && tree.isHiddenOrHasHiddenAncestor)
    context.select(.tool(.files))
    try await settle { !tree.isHiddenOrHasHiddenAncestor }
    #expect(views(FileTreePanel.self, in: body.view).first === tree, "gone back to, not made again")
    // Closed, its view goes too.
    context.close(.tool(.files))
    try await settle { views(FileTreePanel.self, in: body.view).isEmpty }
    #expect(body.children.count == 1)

    // A page in full screen is in a window of WebKit's, and stays on show there whatever tab the pane goes to.
    let page = try #require(context.open("about:blank", configuration: WKWebViewConfiguration())), web = try #require(page.webView)
    try await settle { web.superview === pages }
    let full = NSWindow.aside(NSView(), width: 200, height: 100)
    defer { full.close() }
    full.contentView?.addSubview(web)
    web.isHidden = false
    context.openTool(.files)
    try await settle { pages.isHiddenOrHasHiddenAncestor }
    try await Task.sleep(for: .milliseconds(50))
    #expect(web.window === full && !web.isHidden)
}

/// Coming to a Terminal tab starts no shell: it is asked for in the tab, or by "+".
@MainActor @Test func aTerminalTabStartsItsShellWhenAsked() async throws {
    _ = NSApplication.shared
    let context = WorkspaceContext(id: "task:shells", sourceURL: "", title: "Shells"), service = ShellsAsked()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let model = try #require(context.workspaceViewModel)
    service.state.session = WorkspaceSession(id: "shells", projectId: "p", workspace: "/tmp", worktree: "/tmp/shells", title: "Shells",
                                             branch: "shells", url: "", createdAt: nil)
    service.state.canPresent = true
    model.setActive(true)
    let body = WorkspaceBodyController(context: context, model: model), window = NSWindow.aside(body.view, width: 420, height: 400)
    defer { window.close() }
    func prompt() -> PaneNote? { body.view.first(PaneNote.self) { $0.button("new-terminal") != nil } }
    model.showKind(.terminal)
    try await settle { prompt() != nil }
    #expect(context.kind == .terminal && service.asked.isEmpty)
    let button = try #require(prompt()?.button("new-terminal"))
    #expect(prompt()?.first(NSTextField.self) { $0.stringValue == "Opens a shell in shells." } != nil, "its worktree's folder")
    prompt()?.window?.picture("empty-terminal")
    button.performClick(nil)
    try await settle { !service.asked.isEmpty }
    #expect(service.asked == [.terminal] && prompt() == nil)
    model.addTab(.terminal)
    let second = WorkspaceToolTab(.terminal, number: 2)
    try await settle { service.asked.contains(second) }
    #expect(service.asked == [.terminal, second], "one asked for by + starts at once")
    // Closed, the number's next tab waits to be asked again.
    context.close(.tool(.terminal)); context.close(.tool(second))
    model.showKind(.terminal)
    try await settle { prompt() != nil }
    #expect(service.asked.count == 2)
}
@MainActor private final class ShellsAsked: WorkspaceServing {
    var state = SessionWorkspaceState()
    var asked: [WorkspaceToolTab] = []
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { state }
    func prepareWorkspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) async { asked.append(tab) }
}

/// A session's chat goes on while another session is on screen, resting, and ends when it is left for the terminal, its page there to end it or not.
@MainActor @Test func aChatLeftOffScreenEndsAndARestartedSessionsTerminalIsCovered() async throws {
    _ = NSApplication.shared
    let context = WorkspaceContext(id: "task:chat-off", sourceURL: "", title: "Chat")
    let service = WorkspaceFixture(), model = SessionWorkspaceViewModel(context: context, service: service), terminal = TerminalSession()
    service.state.session = WorkspaceSession(id: "chat-off", projectId: "p", workspace: "/tmp", worktree: "/tmp/chat-off", title: "Chat",
                                             branch: "chat-off", url: "", createdAt: nil, cli: "claude")
    service.state.terminal = terminal
    defer { UserDefaults.standard.removeObject(forKey: "workspace.chatMode.chat-off"); withExtendedLifetime(context) {} }
    model.setChatShown(true)
    let chat = try #require(model.chat)
    let page = TranscriptChatOverlay(chat: chat, workspace: model, agent: .claude) { model.chatAgentState }
    #expect(model.chatCoversTerminal && terminal.coveredByChat)
    try await settle { service.chatReads > 0 }
    page.leave()
    let left = service.chatReads
    try await Task.sleep(for: .milliseconds(1500))
    #expect(model.chat === chat && chat.native != nil, "another session on screen does not end it")
    #expect(service.chatReads == left, "it rests: nothing reads for it off the screen")

    // Its terminal is another once restarted, and is covered too.
    let next = TerminalSession()
    service.state.terminal = next
    model.restoreChatMode()
    #expect(next.coveredByChat && model.chat === chat)

    model.setChatShown(false)
    #expect(!next.coveredByChat)
    try await Task.sleep(for: .milliseconds(300))
    let ended = service.chatReads
    try await Task.sleep(for: .milliseconds(2500))
    #expect(service.chatReads == ended, "nothing reads for a chat nobody shows")
}

/// From one session in Chat to another the chat's page stays, the last one's chat goes on resting, and it is gone over a session in Terminal.
@MainActor @Test func oneChatPageShowsEachSessionsChat() async throws {
    _ = NSApplication.shared
    let names = ["chat-a", "chat-b", "chat-c"]
    let contexts = names.map { WorkspaceContext(id: "task:\($0)", sourceURL: "", title: $0) }, services = names.map { _ in WorkspaceFixture() }
    let models = zip(contexts, services).map { SessionWorkspaceViewModel(context: $0, service: $1) }
    defer { names.forEach { UserDefaults.standard.removeObject(forKey: "workspace.chatMode.\($0)") } }
    for (name, service) in zip(names, services) {
        service.state.session = WorkspaceSession(id: name, projectId: "p", workspace: "/tmp", worktree: "/tmp/\(name)", title: name, branch: name, url: "", createdAt: nil, cli: "claude")
        service.state.terminal = TerminalSession()
    }
    models[0].setChatShown(true)
    models[1].setChatShown(true)
    let screen = SessionWorkspaceController(context: contexts[0], model: models[0])
    screen.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
    var pages: [TranscriptChatOverlay] { views(TranscriptChatOverlay.self, in: screen.view) }
    let page = try #require(pages.first)
    let box = try #require(views(ChatBox.self, in: page).first)
    #expect(page.chat === models[0].chat)
    screen.show(context: contexts[1], model: models[1])
    #expect(pages == [page] && page.chat === models[1].chat && views(ChatBox.self, in: page) == [box])
    #expect(views(TerminalChatPage.self, in: page).first?.chat === models[1].chat?.native)
    let left = services[0].chatReads
    try await Task.sleep(for: .milliseconds(1500))
    #expect(models[0].chat?.native != nil, "the one before goes on")
    #expect(services[0].chatReads == left, "resting, reading nothing")
    screen.show(context: contexts[2], model: models[2])
    #expect(pages.isEmpty)
    screen.show(context: contexts[0], model: models[0])
    #expect(pages.count == 1 && pages.first?.chat === models[0].chat)
    try await settle { services[0].chatReads > left }
    #expect(services[0].chatReads > left, "shown again, it reads what changed")
    models.forEach { $0.setChatShown(false) }
    try await settle { pages.isEmpty }
    #expect(pages.isEmpty)
}

/// The quick menu over a session's chat: beside the conversation where there is room, gone where there is none, and its rows do what they say.
/// Not beside other tests, as those of Swift Testing run: it handles the app's events, theirs among them.
@MainActor final class SessionQuickMenuTests: XCTestCase {
    func testTheQuickMenuStandsBesideTheChat() async throws {
        _ = NSApplication.shared
        let library = Bundle(for: SessionQuickMenu.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Cascade.app/Contents/Frameworks/libCascadeChatView.dylib")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: library.path), "The chat view was not built.")
        ChatTranscript.library = library.path
        let context = WorkspaceContext(id: "task:glass", sourceURL: "", title: "Glass")
        let service = WorkspaceFixture(), model = SessionWorkspaceViewModel(context: context, service: service)
        service.state.session = WorkspaceSession(id: "glass", projectId: "p", workspace: "/tmp", worktree: "/tmp/glass", title: "Fix login",
                                                 branch: "glass", url: "https://github.com/o/r/pull/482", createdAt: nil, cli: "claude")
        service.state.project = Project(id: "p", name: "cascade-mac", repo: "", color: nil, workspace: "/tmp", ide: "xcode")
        service.state.title = "Fix login"
        service.state.editorLabel = "Open in Xcode"
        service.state.terminal = TerminalSession()
        service.state.connected = true; service.state.canPresent = true
        // Changes are offered only once the worktree is read to have some.
        service.state.diff = DiffViewModel(worktree: "/tmp/glass", baseURL: URL(string: "http://127.0.0.1:3000")!, service: DiffFixture())
        let file = TestPaths.macos.appendingPathComponent("web/chat/test/fixtures/claude-turn-with-approval.json")
        service.thread = try XCTUnwrap(try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))["done"]?["thread"])
        model.onAction = { [weak service, weak context] action in if let context { service?.record(action, in: context) } }
        defer { UserDefaults.standard.removeObject(forKey: "workspace.chatMode.glass"); withExtendedLifetime(context) {} }
        model.setActive(true)
        model.setChatShown(true)
        let page = TranscriptChatOverlay(chat: try XCTUnwrap(model.chat), workspace: model, agent: .claude) { model.chatAgentState }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page
        let title = SessionWorkspaceBuildTitle(model: model)
        title.frame = NSRect(x: 20, y: 20, width: 420, height: 30)
        page.addSubview(title)
        window.showInSight()
        defer { page.leave(); window.contentView = nil; window.close() }
        func settle(_ done: () -> Bool) async throws {
            for _ in 0..<1000 where !done() {
                // The chat is drawn only once its window hears it is seen.
                while let event = NSApp.nextEvent(matching: .any, until: nil, inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
                page.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        var menu: SessionQuickMenu? { views(SessionQuickMenu.self, in: page).first }
        try await settle { menu.map { !$0.isHidden && views(HoverTile.self, in: $0).count == 4 } ?? false }
        let shown = try XCTUnwrap(menu)
        XCTAssertTrue(service.state.diff?.peeking == true, "read behind the strip while it is up")
        XCTAssertTrue(!shown.isHidden && shown.frame.maxX == page.bounds.width - SessionQuickMenu.trailing && shown.frame.minY == SessionQuickMenu.top, "\(shown.frame)")
        var rows: [HoverTile] { views(HoverTile.self, in: shown) }
        XCTAssertTrue(rows.map { $0.accessibilityIdentifier() } == ["session-quick-editor", "session-quick-run", "session-quick-changes", "session-quick-pull-request"])
        XCTAssertTrue(rows.allSatisfy { shown.bounds.contains($0.convert($0.bounds, to: shown)) })
        context.setPane(.off)
        try XCTUnwrap(rows.first { $0.accessibilityIdentifier() == "session-quick-changes" }).performClick(nil)
        XCTAssertTrue(service.actions.last == .operation(.changes))
        window.setContentSize(NSSize(width: 900, height: 700))
        page.layoutSubtreeIfNeeded()
        XCTAssertTrue(shown.isHidden, "no room beside the conversation")
        // Over again once there is.
        window.setContentSize(NSSize(width: 1400, height: 700))
        page.layoutSubtreeIfNeeded()
        XCTAssertTrue(!shown.isHidden)
        service.state.session = WorkspaceSession(id: "glass", projectId: "p", workspace: "/tmp", worktree: "/tmp/glass", title: "Fix login",
                                                 branch: "glass", url: "", createdAt: nil, cli: "claude")
        try await settle { rows.count == 3 }
        XCTAssertTrue(rows.count == 3)

        // What the pane has open has an icon each, and an empty tab none.
        func names() -> [String] { rows.dropFirst(3).compactMap { $0.accessibilityIdentifier() } }
        context.openBlankPage(); context.openTool(.files); context.openTool(.terminal); context.openChat()
        context.setPane(.off)
        page.layoutSubtreeIfNeeded()
        XCTAssertTrue(names().isEmpty, "\(names())")
        let web = try XCTUnwrap(context.open("https://example.test/"))
        XCTAssertNotNil(context.openFile("/tmp/glass/a.swift", line: 1))
        context.openTool(.files)
        context.setPane(.off)
        try await settle { names().count == 2 }
        XCTAssertTrue(names() == ["session-quick-code", "session-quick-web"], "\(names())")
        page.layoutSubtreeIfNeeded()
        XCTAssertTrue(rows.allSatisfy { shown.bounds.contains($0.convert($0.bounds, to: shown)) }, "the strip is as tall as its icons")
        model.onAction = { [weak context] in if case .selectTab(let id) = $0, let tab = context?.tab(id) { context?.select(tab) } }
        window.picture("quick-menu-tabs")
        rows.last?.performClick(nil)
        XCTAssertTrue(context.activeID == web.id && context.pane == .term, "in the pane, brought in")
        rows.first { $0.accessibilityIdentifier() == "session-quick-code" }?.performClick(nil)
        XCTAssertTrue(context.activeDocument != nil, "the file, not the empty Files tab shown last")

        // The title's menu has the session's own items, and presses on the project's name drop it too.
        let items = SessionBuildMenu(model: model) {}.items.compactMap { $0.identifier?.rawValue }
        XCTAssertTrue(items.suffix(3) == ["session-pin", "session-rename", "session-auto-rename"])
    }
}
