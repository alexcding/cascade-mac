import AppKit
import Observation
import Testing

@MainActor @Observable private final class EmptyFixture: WorkspaceServing {
    var state = SessionWorkspaceState()
    @ObservationIgnored var asked: [WorkspaceToolTab] = []
    @ObservationIgnored var forms = 0
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { state }
    func prepareWorkspaceShell(_ tab: WorkspaceToolTab, in context: WorkspaceContext) async { asked.append(tab) }
    var paneChatsConnected: Bool { true }
    var paneChatsLoaded: Bool { true }
    func makePaneNewChat(in context: WorkspaceContext) -> NewChatViewModel? {
        forms += 1
        return NativeChatFeatureFactory().paneChat(projectID: "p", projectName: "P", worktree: "/tmp/empty", agent: "claude", knowledge: { nil }, service: NoChats())
    }
}
private struct NoDevices: DevicePageBackend {
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue { .null }
    func frameSocket() async throws -> DeviceFrameSocket { DeviceFrameSocket(origin: "ws://127.0.0.1:1", token: "t") }
}
private struct NoChats: ChatServing { func rpc(_ method: String, params: JSONValue) async throws -> JSONValue { .null } }
/// The working changes, of which there are none until `diff` is set.
private final class Changes: DiffService, @unchecked Sendable {
    private let lock = NSLock()
    private var _diff = ""
    var diff: String { get { lock.withLock { _diff } } set { lock.withLock { _diff = newValue } } }
    func load(worktree: String) async throws -> DiffSnapshot { .init(diff: diff, untracked: [], branch: "empty", revision: "r\(diff.count)") }
}

/// Every kind of tab with nothing in it is the same page: what it is, a line on it, and one quiet button that does the next thing.
@MainActor @Test func everyEmptyTabSaysSoTheSameWayAndOffersTheNextThing() async throws {
    _ = NSApplication.shared
    let context = WorkspaceContext(id: "task:empty", sourceURL: "", title: "Empty"), service = EmptyFixture(), changes = Changes()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let model = try #require(context.workspaceViewModel)
    let diff = DiffViewModel(worktree: "/tmp/empty", baseURL: URL(string: "http://127.0.0.1:9")!, service: changes)
    service.state.session = WorkspaceSession(id: "empty", projectId: "p", workspace: "/tmp", worktree: "/tmp/empty", title: "Empty",
                                             branch: "empty", url: "", createdAt: nil, cli: "claude")
    service.state.canPresent = true
    service.state.connected = true
    service.state.diff = diff
    model.setActive(true)
    model.onAction = { if case .newTab = $0 { context.openBlankPage() } }
    let body = WorkspaceBodyController(context: context, model: model), window = NSWindow.aside(body.view, width: 420, height: 520)
    defer { diff.disconnect(); window.close() }
    func note() -> PaneNote? { body.view.first(PaneNote.self) { !$0.isHiddenOrHasHiddenAncestor } }
    func words() -> [String] {
        func all(_ view: NSView) -> [String] { ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(all) }
        return note().map(all) ?? []
    }

    context.openTool(.files)
    try await settle { words().first == "No file open" }
    let files = context.worktreeFiles
    #expect(!files.treeShown, "the tree is not there until it is asked for")
    #expect(words() == ["No file open", "Pick one from the worktree.", "Browse Files"])
    try await Task.sleep(for: .milliseconds(300))
    window.picture("empty-files")
    // Shown and hidden again, the page has the whole of its room back.
    files.treeShown = true
    try await settle { note()?.button("browse-files") == nil }
    files.treeShown = false
    try await settle { note()?.button("browse-files") != nil }
    body.view.layoutSubtreeIfNeeded()
    let standing = try #require(note())
    #expect(abs(standing.convert(standing.bounds, to: body.view).midX - body.view.bounds.midX) < 1, "in the middle, not where the tree left it")
    note()?.button("browse-files")?.performClick(nil)
    try await settle { note()?.button("browse-files") == nil }
    #expect(files.treeShown && words() == ["No file open", "Pick one from the worktree."], "nothing left to press beside the tree")

    // Coming to Chat makes no form; its button does, and so does "+".
    model.showKind(.chat)
    try await settle { words().first == "No chat yet" }
    #expect(words() == ["No chat yet", "It knows what this session has done.", "New Chat"] && service.forms == 0)
    try await Task.sleep(for: .milliseconds(300))
    window.picture("empty-chat")
    note()?.button("new-pane-chat")?.performClick(nil)
    try await settle { body.view.first(PaneStartPage.self) != nil }
    #expect(service.forms == 1 && note() == nil)
    model.addTab(.chat)
    try await settle { service.forms == 2 }
    #expect(context.activeID == WorkspaceToolTab(.chat, number: 2).id && model.paneChat(for: .init(.chat, number: 2))?.form != nil)

    model.showKind(.web)
    try await settle { words().first == "No page open" }
    #expect(words() == ["No page open", "Open one to see it here.", "New Tab"])
    try await Task.sleep(for: .milliseconds(300))
    window.picture("empty-web-first")
    note()?.button("new-web-page")?.performClick(nil)
    try await settle { body.view.first(BrowserWebStart.self) != nil }
    #expect(body.view.first(BrowserWebStart.self) != nil && context.pages.count == 1)

    let device = DevicePageModel(owner: "/tmp/empty", backend: NoDevices(), output: { _ in })
    service.state.simulator = device
    context.openTool(.simulator)
    try await settle { words().first == "No simulator open" }
    #expect(words() == ["No simulator open", "Choose one to see it here.", "Choose Simulator"])
    try await Task.sleep(for: .milliseconds(300))
    window.picture("empty-simulator")
    note()?.button("choose-simulator")?.performClick(nil)
    try await settle { note() == nil }
    #expect(note() == nil && !device.isEmpty, "Synara's panel, to choose in")

    context.openTool(.changes)
    diff.show()
    try await settle { words().first == "No changes" }
    #expect(words() == ["No changes", "Edits in this worktree show here.", "Show History"])
    try await Task.sleep(for: .milliseconds(300))
    window.picture("empty-diff")
    changes.diff = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-a\n+b\n"
    diff.reload()
    try await settle { body.view.first(DiffPane.self) != nil }
    #expect(note() == nil && !diff.hasNoChanges, "the changes as they come")
    changes.diff = ""
    diff.reload()
    try await settle { note()?.button("show-history") != nil }
    note()?.button("show-history")?.performClick(nil)
    #expect(context.reviewSection == .history)
}

/// A new web page says it is empty, or lists the favorites and this session's pages a quiet row each.
@MainActor @Test func aNewWebPageListsFavoritesAndHistoryInRows() async throws {
    _ = NSApplication.shared
    let seen = WebPageRecord(id: "seen", url: "https://seen.test/", title: "Seen, with a title too long for the width that a narrow pane has for it")
    let marks = BrowserBookmarkStore()
    var context = WorkspaceContext(id: "task:web", sourceURL: "", title: "Web")
    context.bookmarks = marks
    var start = BrowserWebStart(context: context, controls: context.openBlankPage().controls), window = NSWindow.aside(start, width: 420, height: 520)
    defer { window.close() }
    func rows() -> [NSButton] {
        func all(_ view: NSView) -> [NSButton] { view.isHidden ? [] : ((view as? HoverTile).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return all(start)
    }
    window.layoutIfNeeded()
    #expect(start.first(PaneNote.self)?.isHidden == false && rows().isEmpty)
    try await Task.sleep(for: .milliseconds(300))
    window.picture("empty-web")

    window.close()
    context = WorkspaceContext(id: "task:web", sourceURL: "", title: "Web", snapshot: ContextSnapshot(pages: [], history: [seen]))
    context.bookmarks = marks
    start = BrowserWebStart(context: context, controls: context.openBlankPage().controls)
    window = NSWindow.aside(start, width: 420, height: 520)
    window.appearance = NSAppearance(named: .darkAqua)
    for number in 1...10 { marks.toggle(url: "https://www.site\(number).test/a", title: "Site \(number)") }
    marks.toggle(url: "http://localhost:3000/", title: "")
    start.needsLayout = true
    window.layoutIfNeeded()
    #expect(start.first(PaneNote.self)?.isHidden == true)
    #expect(rows().count == BrowserWebStart.rows + 1, "the rest behind Show More")
    #expect(rows().allSatisfy { $0.frame.height == 34 && $0.frame.width == 396 })
    try await Task.sleep(for: .milliseconds(300))
    window.picture("web-rows")
    start.button("toggle-all-bookmarks")?.performClick(nil)
    window.layoutIfNeeded()
    #expect(rows().count == 12)
}

/// A phone is told which tabs have nothing in them, a chat not started is not told at all, and of a task not opened yet the same.
@MainActor @Test func theTabsWithNothingInThemAreToldSo() throws {
    let context = WorkspaceContext(id: "task:told", sourceURL: "", title: "Told"), service = EmptyFixture()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let chat = context.openChat(), second = context.openChat(), device = DevicePageModel(owner: "/tmp/told", backend: NoDevices(), output: { _ in })
    service.state.simulator = device
    context.openTool(.simulator)
    context.openTool(.files)
    context.openTool(.changes)
    func told() -> [String: Bool] { Dictionary(uniqueKeysWithValues: BrowserViewport.shared(context).map { BrowserViewport.named($0, in: context) }.map { ($0.id, $0.empty == true) }) }
    #expect(told() == [WorkspaceToolTab.files.id: true, WorkspaceToolTab.changes.id: false], "whether there are changes is not known until they are read")
    context.bindChat(chat, thread: "t1")
    #expect(told()[chat.id] == false && told()[second.id] == nil)
    let simulator = WorkspaceToolTab.simulator.id
    #expect(told()[simulator] == nil, "no device")
    device.choose()
    #expect(told()[simulator] == true, "a paired Mac may choose one, a phone has nothing to look at")
    device.receive(state: ["version": 1, "attachedDeviceUdid": "u"])
    #expect(told()[simulator] == false)
    device.receive(state: ["version": 2, "attachedDeviceUdid": .null])
    #expect(told()[simulator] == nil && device.isEmpty, "let go")
    device.receive(state: ["version": 3, "attachedDeviceUdid": "u"])
    context.openTool(.simulator)
    context.closeByHand(.tool(.simulator))
    #expect(context.kind == .simulator && device.isEmpty && device.attachedDeviceUdid == "u", "closed, its empty page is there and its device left alone")
    device.choose()
    #expect(!device.isEmpty)
    device.putAway()

    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appending(path: "page-tabs.json"), saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(context.snapshot))
    try JSONSerialization.data(withJSONObject: ["snapshots": ["task:told": saved], "pending": []]).write(to: file)
    let unopened = try #require(ViewerStore(cacheURL: file).sharedTabs(id: "task:told", url: ""))
    #expect(Dictionary(uniqueKeysWithValues: unopened.map { ($0.id, $0.empty == true) }) == told())
}

/// The last tab of a kind leaves the kind's empty page: never another kind's tab, and never a shut pane.
@MainActor @Test func theLastTabOfAKindLeavesItsEmptyPage() async throws {
    _ = NSApplication.shared
    let context = WorkspaceContext(id: "task:close", sourceURL: "", title: "Close"), service = EmptyFixture()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let model = try #require(context.workspaceViewModel)
    service.state.session = WorkspaceSession(id: "close", projectId: "p", workspace: "/tmp", worktree: "/tmp/close", title: "Close",
                                             branch: "close", url: "", createdAt: nil, cli: "claude")
    service.state.canPresent = true
    model.setActive(true)
    model.onAction = { action in
        switch action {
        case .newTab: context.openBlankPage()
        case .closeTab(let id): context.tab(id).map(context.closeByHand)
        default: break
        }
    }
    // Something of another kind, which closing went to before.
    context.openTool(.simulator)
    let row = PaneTabRow(context: context, model: model), window = NSWindow.aside(row, width: 420, height: TabRow.height)
    defer { window.close() }
    // The one tab's: another kind's may still be folding away, its Close hidden.
    func closer() -> NSButton? { row.first(NSButton.self) { $0.toolTip == String(localized: "Close Tab") && !$0.isHiddenOrHasHiddenAncestor } }
    func empty(_ kind: PaneKind) -> Bool {
        let open = context.tabs(of: kind)
        return context.kind == kind && open.count == 1 && context.isBlank(open[0]) && !model.offersClose(open[0]) && !PaneTabRow.shows(context) && model.showsInspector
    }

    // At first, with nothing opened yet, and after the last one is closed.
    model.showKind(.web)
    #expect(empty(.web) && context.emptyPage != nil)
    model.addTab(.web)
    #expect(context.pages.count == 1 && context.emptyPage == nil && context.activePage?.controls.editingAddress == true, "the first New Tab")
    try #expect(model.offersClose(#require(context.tabs(of: .web).first)))
    try model.closeTab(#require(context.tabs(of: .web).first))
    #expect(empty(.web) && context.activePage?.controls.editingAddress == false)
    _ = context.open("https://example.test/")
    #expect(context.pages.map(\.url) == ["https://example.test/"], "it takes the empty page's place")
    try model.closeTab(#require(context.activeID.flatMap(context.tab)))
    #expect(empty(.web) && context.emptyPage != nil)
    context.closeByHand(try #require(context.tabs(of: .web).first))
    #expect(empty(.web), "nothing left to close")

    // A new chat has its form, whose tab closes; so does a chat's own.
    model.addTab(.chat)
    #expect(PaneTabRow.shows(context))
    try await settle { closer() != nil }
    closer()?.performClick(nil)
    #expect(empty(.chat) && model.paneChat(for: .chat)?.form == nil)
    context.bindChat(.chat, thread: "t")
    try model.closeTab(#require(context.tabs(of: .chat).first))
    #expect(empty(.chat) && context.chatThread(for: .chat) == nil)

    model.showKind(.terminal)
    #expect(empty(.terminal))
    model.addTab(.terminal)
    #expect(context.tabs(of: .terminal).count == 2 && PaneTabRow.shows(context))
    try model.closeTab(#require(context.tabs(of: .terminal).last))
    #expect(empty(.terminal))
    model.startShell(.terminal)
    #expect(PaneTabRow.shows(context))
    try model.closeTab(#require(context.tabs(of: .terminal).first))
    #expect(empty(.terminal))

    #expect(context.openFile("/tmp/close/a.swift", line: 1) != nil)
    #expect(PaneTabRow.shows(context))
    try model.closeTab(#require(context.activeID.flatMap(context.tab)))
    try await settle { empty(.files) }
    #expect(empty(.files))

    // One closed while another kind is on show leaves that on show.
    context.bindChat(.chat, thread: "t")
    context.closeByHand(.tool(.chat))
    #expect(context.kind == .files && context.tabs(of: .chat).isEmpty)
}

/// Closing the last of a kind goes through no other tab: the page seen last is still the one gone back to.
@MainActor @Test func closingTheLastShellLeavesTheOtherKindsAlone() throws {
    let context = WorkspaceContext(id: "task:detour", sourceURL: "", title: "Detour"), service = EmptyFixture()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let model = try #require(context.workspaceViewModel)
    let first = try #require(context.open("https://example.test/a")), second = try #require(context.open("https://example.test/b"))
    context.select(first)
    var shown: [String] = []
    context.activatePage = { shown.append($0.id) }
    context.openTool(.terminal)
    context.moveTab(second.id, before: nil)
    model.startShell(.terminal)
    context.closeByHand(.tool(.terminal))
    #expect(context.kind == .terminal && context.isBlank(.tool(.terminal)) && shown.isEmpty, "\(shown)")
    #expect(context.lastTab(of: .web)?.id == first.id)
}

/// Asked for by name, as voice control and `cascade-control` do, an empty tab does what its button does.
@MainActor @Test func aToolAskedForByNameIsBegun() throws {
    let context = WorkspaceContext(id: "task:begin", sourceURL: "", title: "Begin"), service = EmptyFixture()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let model = try #require(context.workspaceViewModel), device = DevicePageModel(owner: "/tmp/begin", backend: NoDevices(), output: { _ in })
    service.state.session = WorkspaceSession(id: "begin", projectId: "p", workspace: "/tmp", worktree: "/tmp/begin", title: "Begin",
                                             branch: "begin", url: "", createdAt: nil, cli: "claude")
    service.state.canPresent = true
    service.state.simulator = device
    model.setActive(true)
    for tab in [WorkspaceToolTab.terminal, .chat, .simulator] {
        context.openTool(tab.tool)
        #expect(context.isBlank(.tool(tab)))
        model.begin(tab)
        #expect(!context.isBlank(.tool(tab)), "\(tab.rawValue)")
    }
    context.openTool(.files)
    model.begin(.files)
    #expect(context.worktreeFiles.treeShown)
}

/// The Simulator's page is a web process of its own, let go with its tab at the empty page and made again once a device is chosen.
@MainActor @Test func theSimulatorsPageGoesWithItsDevice() {
    let device = DevicePageModel(owner: "/tmp/page", backend: NoDevices())
    defer { device.retire() }
    device.choose()
    device.shown = true
    let first = device.webView
    #expect(first != nil)
    device.shown = false
    #expect(device.webView === first, "another tab is on show")
    device.shown = true
    device.putAway()
    #expect(device.webView === first, "until it is off the screen")
    device.shown = false
    #expect(device.webView == nil)
    device.choose()
    device.shown = true
    #expect(device.webView != nil && device.webView !== first)
}

/// Closed while a paired device watches it, the Simulator is this Mac's again at once.
@MainActor @Test func aWatchedSimulatorClosedIsLeftByTheOneWatching() async throws {
    _ = NSApplication.shared
    let context = WorkspaceContext(id: "task:watched", sourceURL: "", title: "Watched"), service = EmptyFixture()
    context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: service)
    let device = DevicePageModel(owner: "/tmp/watched", backend: NoDevices(), output: { _ in })
    service.state.simulator = device
    context.openTool(.simulator)
    device.choose()
    _ = try? await BrowserViewport.frame(in: context, viewer: "mac", request: .init(task: "watched", tab: WorkspaceToolTab.simulator.id, width: 400, height: 400))
    #expect(context.remotePanel?.tab == WorkspaceToolTab.simulator.id)
    context.closeByHand(.tool(.simulator))
    #expect(context.remotePanel == nil && device.isEmpty && context.kind == .simulator)
}
