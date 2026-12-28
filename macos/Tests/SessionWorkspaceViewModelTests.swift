import AppKit
import Foundation
import Observation
import Testing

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

/// The chat's glass menu: there only beside the conversation, and what it opens comes in the pane, once.
@MainActor @Test func theQuickMenuOpensChangesInThePane() {
    #expect(!SessionQuickMenu.fits(1200) && SessionQuickMenu.fits(1280))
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
    model.toggleContext(); #expect(context.pane == .term && model.showsPage)
    model.toggleContext(); #expect(context.pane == .off && !model.showsPage)
    _ = try #require(context.open("https://example.test/context"))
    // Opening a page brings the pane back with it.
    #expect(context.pane == .term && model.showsPage && model.canToggleContext)
    model.toggleContext(); #expect(context.pane == .off && !model.showsPage)
    model.toggleContext(); #expect(context.pane == .term && model.showsPage)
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
    #expect(model.workspaceTitle == "Terminal" && model.showsTerminal)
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
    #expect(diff.presentation.active && diff.snapshot != nil && !history.presentation.active)
    context.setPane(.diff); workspace.reviewStateChanged()
    #expect(await diffService.calls == 1)
    context.setReviewSection(.history)
    await history.waitForList(); await history.waitForDetail()
    #expect(!diff.presentation.active && history.presentation.active)
    #expect(history.patch?.presentation.active == true && history.patch?.actions == nil)
    history.loadMore(); await history.waitForList()
    let selection = history.selectedSHA, patch = try #require(history.patch)
    let count = await historyService.calls.count
    runtime.state.appearance = .dark; runtime.state.documentFont = CodeFont(size: 19)
    workspace.documentStateChanged(); workspace.documentStateChanged()
    #expect(history.patch === patch && patch.presentation.appearance == .dark && patch.presentation.font.size == 19)
    #expect(await historyService.calls.count == count && history.selectedSHA == selection)
    #expect(surface.appearances.last == .dark && surface.fonts.last?.size == 19)
    viewer.deactivate()
    #expect(!history.presentation.active && history.patch == nil && !patch.presentation.active)
    #expect(file.loaded && file.surface === surface)
    _ = viewer.select(id: "task:documents", url: "", title: "Documents")
    await history.waitForList(); await history.waitForDetail()
    #expect(history.commits.count == 3 && history.selectedSHA == selection && history.presentation.active)
    context.select(.file(file)); await file.waitForLoad()
    #expect(!history.presentation.active && file.presentation.active && file.surface === surface)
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
    #expect(!old.presentation.active && old.snapshot == nil)
    #expect(fresh.presentation.active && fresh.snapshot?.diff == "diff for /tmp/fresh")
    // Offline, the diff stops refreshing but keeps showing the last changes it loaded.
    runtime.state.connected = false; model.reviewStateChanged()
    #expect(!fresh.presentation.active && fresh.snapshot?.diff == "diff for /tmp/fresh")
    runtime.state.connected = true; model.reviewStateChanged(); await fresh.waitForRefresh()
    #expect(fresh.presentation.active && fresh.snapshot != nil)
    viewer.deactivate(); old.disconnect(); fresh.disconnect()
}

// A page's X lets the page and its web view go. A lone page with content can be closed (the panel then
// shows its empty state, a blank page) but a lone blank one cannot, since it is that empty state.
@MainActor @Test func aPageOffersCloseUnlessItIsTheLoneBlankPageOfAPanel() throws {
    let service = WorkspaceFixture()
    let session = WorkspaceContext(id: "task:close", sourceURL: "", title: "Session")
    let model = SessionWorkspaceViewModel(context: session, service: service)
    let page = try #require(session.open("https://example.test/close"))
    #expect(model.offersClose(page))
    let blank = session.openBlankPage()
    #expect(model.offersClose(page) && model.offersClose(blank))
    session.close(page)
    #expect(session.pages.count == 1 && !model.offersClose(blank))
}

// As Raycast Agents' panel: closing the pane's last tab leaves a New Tab, and closing a last New Tab
// shuts the pane.
@MainActor @Test func theContextPanesLastNewTabShutsThePane() throws {
    let service = WorkspaceFixture()
    let scratch = WorkspaceContext(id: "scratch", sourceURL: "", title: "Terminal")
    scratch.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let model = try #require(scratch.workspaceViewModel)
    model.onAction = { [weak scratch] action in
        if case .closeTab(let id) = action, let scratch, let tab = scratch.tab(id) { scratch.close(tab) }
    }
    model.setContextPresented(true)
    let blank = scratch.openBlankPage()
    #expect(model.showsInspector && scratch.stripTabs.count == 1 && model.offersClose(blank))
    model.closeTab(.page(blank))
    #expect(!model.showsInspector, "the pane shuts")
    #expect(scratch.stripTabs.count == 1, "the New Tab is left, not closed")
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

// A panel's row shows its own blank page as a tab, so cycling there reaches it; only the context
// pane's strip leaves it out.
@MainActor @Test func cyclingReachesThePanelsOwnBlankPage() throws {
    let context = WorkspaceContext(id: "task:panel", sourceURL: "", title: "Panel")
    let filler = context.openBlankPage()
    context.fillerPageID = filler.id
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

// The "+" menu and the New Tab list in a fixed order: Diff, Files, Web Page, Terminal, Chat,
// Simulator last; an open Diff offered again goes as Diff.
@MainActor @Test func newTabChoicesComeInAFixedOrder() {
    let items = ["files", "terminal", "changes", "chat", "simulator", "page"].map { CompactTabNewItem(id: $0, title: $0, symbol: "circle") {} }
    #expect(SessionWorkspaceViewModel.newTabOrder(items).map(\.id) == ["changes", "files", "page", "terminal", "chat", "simulator"])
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
    #expect(SessionWorkspaceToolbar(context: context, model: model).toolbar.leading.map(\.id) == ["build-title"])
    service.state.project?.ide = "vscode"
    #expect(SessionWorkspaceToolbar(context: context, model: model).toolbar.leading.map(\.id) == ["title"])
    // Its project's name goes before its own, but never twice, nor where there is no session.
    service.state.title = "Title"
    #expect(model.projectName == "Project")
    service.state.title = "Project"
    #expect(model.projectName == nil)
    service.state.title = "Title"; service.state.session = nil
    #expect(model.projectName == nil)
}
