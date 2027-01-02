import AppKit
import Foundation
import Testing

private actor RefreshTransport: BackendTransport {
    var requests: [URLRequest] = []
    var includesProject = true
    private var includesSession = false
    func addSession() { includesSession = true }
    /// The chats the chat engine lists, as JSON; nil while the engine is down.
    var chatThreads: String?
    func chatsUp(_ threads: String) { chatThreads = threads }
    /// The chat commands dispatched, by type.
    var chatCommands: [String] {
        requests.filter { $0.url?.path == Routes.CHAT_RPC }.compactMap { request in
            let body = try? JSONDecoder().decode(JSONValue.self, from: request.httpBody ?? Data())
            return body?["method"]?.string == "orchestration.dispatchCommand" ? body?["params"]?["command"]?["type"]?.string : nil
        }
    }
    func removeProject() { includesProject = false }
    func reset() { requests.removeAll() }
    /// What the app read. Its report of the sessions' states for paired Macs is left out: it reads nothing, and
    /// goes out whenever they were last worked out, which on a busy machine is in the middle of a test.
    var paths: [String] { requests.compactMap { $0.url?.path }.filter { $0 != Routes.REMOTE_SESSION_STATUS } }
    /// The bodies of the ticket searches asked for, as text.
    var searches: [String] {
        requests.filter { [Routes.JIRA_SEARCH, Routes.ISSUES_SEARCH].contains($0.url?.path ?? "") }
            .map { String(decoding: $0.httpBody ?? Data(), as: UTF8.self) }
    }
    /// The reads marked as someone looking (`?look=1`), which the backend may sync behind.
    var looks: [String] { requests.compactMap { $0.url }.filter { $0.query == "look=1" }.map(\.path) }

    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let url = request.url!
        let body: String
        var status = 200
        switch url.path {
        case Routes.PROJECTS:
            body = includesProject ? #"[{"id":"p","name":"Project","repo":"example/repo","workspace":"/fixture","jiraProjectKey":"REC","boardEnabled":true}]"# : "[]"
        case Routes.TASKS:
            body = includesSession ? #"[{"id":"s","projectId":"p","workspace":"/fixture","worktree":"/fixture/work","title":"Session","branch":"feature","url":""}]"# : "[]"
        case Routes.DASHBOARD:
            body = includesProject ? #"[{"id":"p","name":"Project","repo":"example/repo","jiraProjectKey":"REC","prs":[],"lastSynced":null,"syncError":null}]"# : "[]"
        case Routes.PRS_TRAY: body = "[]"
        case Routes.projectBoard("p"): body = #"{"items":[]}"#
        case Routes.JIRA_SITE: body = #"{"baseUrl":"https://jira.example.test"}"#
        // The chat engine is down: every chat listing fails.
        case Routes.CHAT_RPC:
            if let chatThreads {
                let method = (try? JSONDecoder().decode(JSONValue.self, from: request.httpBody ?? Data()))?["method"]?.string
                switch method {
                case "chat.listThreads": body = #"{"result":\#(chatThreads)}"#
                case "orchestration.dispatchCommand": body = #"{"result":{"sequence":1}}"#
                default: body = #"{"result":null}"#
                }
            } else { body = #"{"error":{"message":"chats are not available"}}"#; status = 503 }
        default: body = "{}"
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor private final class RefreshRuntime: BackendRuntimeServing {
    var onEvent: (BackendRuntimeEvent) -> Void = { _ in }
    let transport = RefreshTransport()
    func start() throws -> APIClient {
        try APIClient(baseURL: URL(string: "http://127.0.0.1:43187")!, transport: transport)
    }
    func startEvents() { onEvent(.connected) }
    func stopEvents() {}
    func stop() {}
    func emit(_ type: String, project: String? = nil, id: String? = nil, scope: String? = nil) {
        onEvent(.message(ServerEvent(type: type, projectId: project, id: id, scope: scope)))
    }
}

@MainActor private func refreshApp(_ runtime: RefreshRuntime, preferences: UserDefaults,
                                    desktop: any DesktopActions = NativeDesktopActions()) -> AppViewModel {
    _ = NSApplication.shared
    return AppViewModel(creationFactory: NativeCreationFlowFactory(chooseFolder: { nil }), desktop: desktop, backendRuntime: runtime,
        shellFactory: NativeShellFeatureFactory(preferences: preferences, fileIcons: nil),
        platformFactory: NativeAppPlatformFactory(configuration: { throw BackendError.configuration("No test terminal") }),
        welcomeStore: TransientWelcomeStore(shown: true),
        selectionStore: TransientSidebarSelectionStore(.overview), orderStore: TransientSidebarOrderStore())
}

@MainActor private func refreshEventually(_ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    while !(await condition()) {
        guard ContinuousClock.now < deadline else { throw BackendError.operation("Refresh did not complete") }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor @Test func sidebarFirstLayoutHasNavigationBeforeAsyncLoading() throws {
    let preferences = TestDefaults.store("sidebar-first-layout")
    let model = refreshApp(RefreshRuntime(), preferences: preferences)
    let initial = model.root.entries
    let hosting = SidebarView(viewModel: model.root)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 420),
                          styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = hosting
    defer { window.close() }
    hosting.layoutSubtreeIfNeeded()
    func outlines(in view: NSView) -> [NSOutlineView] {
        (view as? NSOutlineView).map { [$0] } ?? view.subviews.flatMap(outlines)
    }
    // New Task, Projects and Automation in the list that stays put, the rest in the one that scrolls.
    let lists = outlines(in: hosting)
    let list = try #require(lists.first { $0.identifier?.rawValue == "workspace-sidebar-top" })
    let rest = try #require(lists.first { $0.identifier?.rawValue == "workspace-sidebar" })
    // No await or run-loop turn: inspect and render the first layout, before the
    // scheduled sidebar load or backend startup can supply any rows.
    if let bitmap = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) {
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        if let png = bitmap.representation(using: .png, properties: [:]) {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent("cascade-sidebar-first-layout.png")
            try png.write(to: path)
            print("First sidebar layout: \(path.path)")
        }
    }
    // With nothing yet, Projects stands as a heading alone; Chats waits for a chat.
    #expect(initial.map(\.id) == ["overview", "pull-requests", "automation", "label:projects"])
    #expect(model.root.entries == initial)
    #expect(list.numberOfRows == 3 && rest.numberOfRows == 1)
    #expect((list.item(atRow: 0) as? CocoaSidebar.Node)?.entry.id == "overview")
    #expect((rest.item(atRow: 0) as? CocoaSidebar.Node)?.entry.id == "label:projects")
}

/// A session or chat nobody has said anything in says so: its second line is never empty.
@MainActor @Test func aSessionWithNothingSaidYetSaysSo() async throws {
    let preferences = TestDefaults.store("refresh-unheard")
    let runtime = RefreshRuntime()
    await runtime.transport.addSession()
    let model = refreshApp(runtime, preferences: preferences)
    await model.start()
    try await refreshEventually { model.sidebarPreviews["session:s"] != nil }
    #expect(model.sidebarPreviews["session:s"]?.text == "No messages yet")
    await model.stop()
}

@MainActor @Suite struct SidebarProfileEventTests {
    @Test func profileArrivalReadsOnlyTheCachedAccount() async throws {
        let preferences = TestDefaults.store("profile-events")
        let runtime = RefreshRuntime(), transport = runtime.transport
        let model = refreshApp(runtime, preferences: preferences)
        await model.start()
        try await refreshEventually { model.lastUpdate != nil && model.dashboard?.prs.loading == false && !model.shell.trayLoading && !model.shell.usageLoading }
        #expect(await transport.looks.contains(Routes.GITHUB_PROFILE))
        await transport.reset()
        runtime.emit("sync", scope: "github-profile")
        try await refreshEventually { await transport.paths.contains(Routes.GITHUB_PROFILE) }
        #expect(await transport.paths == [Routes.GITHUB_PROFILE])
        #expect(await transport.looks.isEmpty)
        await model.stop()
    }
}

@MainActor @Test func snapshotEventsBatchWithoutReloadingInventoryAndLegacyEventsStillReload() async throws {
    let preferences = TestDefaults.store("refresh-events")
    let runtime = RefreshRuntime(), transport = runtime.transport
    let model = refreshApp(runtime, preferences: preferences)
    await model.start()
    try await refreshEventually { model.lastUpdate != nil && model.dashboard?.prs.loading == false && !model.shell.trayLoading && !model.shell.usageLoading }
    await transport.reset()

    for _ in 0..<20 {
        runtime.emit("sync", project: "p", scope: "prs")
        runtime.emit("sync", project: "q", scope: "prs")
    }
    try await refreshEventually { await transport.paths.count >= 2 }
    #expect(await transport.paths.sorted() == [Routes.DASHBOARD, Routes.PRS_TRAY].sorted())
    // Reads that answer the backend's own report are never looks: one that could start a sync
    // would have each sync's report start the next.
    #expect(await transport.looks.isEmpty)
    await transport.reset()

    runtime.emit("tasks")
    try await refreshEventually { await transport.paths.count >= 1 }
    #expect(await transport.paths == [Routes.TASKS])
    await transport.reset()

    runtime.emit("sync", scope: "usage")
    try await refreshEventually { await transport.paths.count == 1 }
    #expect(await transport.paths == [Routes.USAGE])
    await transport.reset()

    // A service that stopped answering, or answers again, costs one read: which ones are down.
    runtime.emit("upstream")
    try await refreshEventually { await transport.paths.count == 1 }
    #expect(await transport.paths == [Routes.UPSTREAMS])
    await transport.reset()

    // The backend searched My Tickets again behind a look and the answer changed: the tickets
    // are read again, as an echo that starts no search, and nothing else is.
    runtime.emit("sync", scope: "tickets")
    try await refreshEventually { await transport.paths.contains(Routes.ISSUES_SEARCH) && model.dashboard?.tickets.loading == false }
    #expect(await transport.paths.allSatisfy { [Routes.JIRA_SITE, Routes.JIRA_SEARCH, Routes.ISSUES_SEARCH].contains($0) })
    #expect(await transport.searches.allSatisfy { $0.contains(#""kept":true"#) && $0.contains(#""look":false"#) && $0.contains(#""fresh":false"#) })
    await transport.reset()

    // Someone looking at the dashboard reads its snapshot again, and nothing else: the backend
    // syncs behind that read what has gone stale.
    model.attend()
    try await refreshEventually { await transport.paths.count == 1 }
    #expect(await transport.paths == [Routes.DASHBOARD])
    #expect(await transport.looks == [Routes.DASHBOARD])
    await transport.reset()

    // A refresh someone asked for (the tray opened, a reload) looks at both.
    model.refresh()
    try await refreshEventually { await transport.looks.count >= 2 }
    #expect(Set(await transport.looks) == [Routes.DASHBOARD, Routes.PRS_TRAY])
    try await refreshEventually { model.dashboard?.prs.loading == false && !model.shell.trayLoading && !model.shell.usageLoading }
    await transport.reset()

    // A project mutation (or older backend) still refreshes inventory and removes retired screens.
    model.select(.project("p"))
    #expect(model.projectModels["p"] != nil)
    await transport.removeProject()
    runtime.emit("sync", project: "p")
    try await refreshEventually { model.projects.isEmpty && model.projectModels["p"] == nil }
    let paths = await transport.paths
    #expect(paths.contains(Routes.PROJECTS) && paths.contains(Routes.TASKS))
    await model.stop()
}

/// Chat events missed (the backend's `reload`, or a reconnect) have the chat list read again,
/// even when its first listing failed and there is nothing loaded to bring up to date.
@MainActor @Test func missedEventsReadTheChatsAgainEvenAfterAFailedListing() async throws {
    let preferences = TestDefaults.store("refresh-chats")
    let runtime = RefreshRuntime(), transport = runtime.transport
    let model = refreshApp(runtime, preferences: preferences)
    await model.start()
    try await refreshEventually { model.chats.error != nil }
    #expect(!model.chats.loaded)
    await transport.reset()

    runtime.emit("reload")
    try await refreshEventually { await transport.paths.contains(Routes.CHAT_RPC) }
    try await refreshEventually { model.dashboard?.prs.loading == false && !model.shell.trayLoading }
    await transport.reset()

    runtime.onEvent(.connected)
    try await refreshEventually { await transport.paths.contains(Routes.CHAT_RPC) }
    await model.stop()
}

@MainActor @Test func sidebarSnapshotFollowsInventoryDraftsAndLiveAgentState() async throws {
    let preferences = TestDefaults.store("sidebar-snapshot")
    let runtime = RefreshRuntime()
    await runtime.transport.addSession()
    let model = refreshApp(runtime, preferences: preferences)
    await model.start()
    try await refreshEventually { model.lastUpdate != nil && model.root.entries.flatMap(\.descendants).contains { $0.id == "session:s" } }
    let terminal = try #require(model.terminals["task:s"])
    terminal.agentTurns.bind(terminalID: "sidebar-test")
    terminal.agentTurns.setStreamAvailable(true)
    func busy() -> Bool {
        guard let entry = model.root.entries.flatMap(\.descendants).first(where: { $0.id == "session:s" }),
              case .session(let status) = entry.role else { return false }
        return status.busy && status.cli == "claude"
    }
    #expect(!model.hasRunningSessions, "Quit is silent with nothing at work")
    terminal.agentTurns.receive(ServerEvent(type: "agent-turn-start", projectId: nil, id: nil, runId: "sidebar-test", cli: "claude", sessionId: "conversation"))
    try await refreshEventually { busy() }
    #expect(model.hasRunningSessions, "Quit asks while a turn runs")
    terminal.agentTurns.receive(ServerEvent(type: "agent-turn-done", projectId: nil, id: nil, runId: "sidebar-test", cli: "claude", sessionId: "conversation"))
    try await refreshEventually { !busy() }
    #expect(!model.hasRunningSessions)
    // Finished shows until the session is opened, and is not news again once it is left.
    func done() -> Bool {
        guard let entry = model.root.entries.flatMap(\.descendants).first(where: { $0.id == "session:s" }),
              case .session(let status) = entry.role else { return false }
        return status.done
    }
    try await refreshEventually { done() }
    model.select(.session("s"))
    try await refreshEventually { !done() }
    model.select(.overview)
    #expect(!terminal.agentTurns.finishedUnseen && !done())
    terminal.agentTurns.receivePermission(ServerEvent(type: "agent-permission", projectId: nil, id: "ask", runId: "sidebar-test", outcome: nil))
    #expect(model.hasRunningSessions, "Quit asks while the agent waits on a person")
    terminal.agentTurns.receivePermission(ServerEvent(type: "agent-permission-done", projectId: nil, id: "ask", runId: "sidebar-test", outcome: "answered"))
    #expect(!model.hasRunningSessions)
    await model.stop()
}

@MainActor @Test func jiraEventsRefreshOnlyTheMatchingVisibleSnapshotAndStopCancelsQueuedEvents() async throws {
    let preferences = TestDefaults.store("refresh-jira")
    let runtime = RefreshRuntime(), transport = runtime.transport
    let model = refreshApp(runtime, preferences: preferences)
    await model.start()
    try await refreshEventually { model.lastUpdate != nil && model.dashboard?.prs.loading == false && !model.shell.trayLoading && !model.shell.usageLoading }
    // A project page lists no tickets, so its own Jira sync fetches nothing; and Start reads no
    // branch list until it is on screen.
    model.select(.project("p"))
    await transport.reset()
    runtime.emit("jira-sync", id: "p"); runtime.emit("jira-sync", id: "q")
    try await Task.sleep(for: .milliseconds(250))
    #expect(await transport.paths.isEmpty)

    // The sprint board is Projects' Board tab: it loads only while shown, and follows only its
    // own project's syncs.
    model.select(.overview)
    let dashboard = try #require(model.dashboard)
    dashboard.selectProject("p"); dashboard.selectTab(.board)
    let board = try #require(dashboard.board)
    try await refreshEventually { board.snapshot != nil && !board.loading }
    await transport.reset()
    runtime.emit("jira-sync", id: "p"); runtime.emit("jira-sync", id: "board:q")
    try await Task.sleep(for: .milliseconds(250))
    #expect(await transport.paths.isEmpty)
    runtime.emit("jira-sync", id: "board:p")
    try await refreshEventually { await transport.paths.count >= 2 }
    #expect(await transport.paths.sorted() == [Routes.projectBoard("p"), Routes.JIRA_SITE].sorted())
    await transport.reset()
    runtime.emit("sync", project: "p", scope: "prs")
    await model.stop()
    try await Task.sleep(for: .milliseconds(200))
    #expect(await transport.paths.isEmpty)
}

/// Every PR or ticket click — a row, a tray review, a notice — goes to the page's session; a page with
/// none opens its project's Start with the link and its ticket filled in, creating nothing; a page no
/// project claims opens nothing anywhere, the browser included, and says why.
@MainActor @Test func aPageClickGoesToItsSessionOrItsProjectsStartAndNeverElsewhere() async throws {
    enum Surface: CaseIterable { case row, tray, notification }
    for surface in Surface.allCases {
        let preferences = TestDefaults.store("page-click")
        let runtime = RefreshRuntime(), transport = runtime.transport
        await transport.addSession()
        let desktop = ProjectPageActions()
        let model = refreshApp(runtime, preferences: preferences, desktop: desktop)
        var windows = 0
        model.showMainWindow = { windows += 1 }
        await model.start()
        try await refreshEventually { model.sessions.contains { $0.id == "s" } && model.connection == "Connected" }
        func page(_ url: String, branch: String, project: String? = "p") -> OpenPageRequest {
            var request = OpenPageRequest(url: url, kind: "github", title: "PR", repo: "example/repo", branch: branch, category: "review")
            request.projectID = project; request.jiraKeys = ["REC-8"]
            return request
        }
        func open(_ request: OpenPageRequest) async throws {
            switch surface {
            case .row: try await model.openPage(request)
            case .tray: try await model.openTrayReview(request)
            case .notification: _ = try await model.openNotificationPage(request)
            }
        }
        func creates() async -> Int {
            let requests = await transport.requests
            return requests.filter {
                $0.httpMethod == "POST" && [Routes.SESSIONS, Routes.WORKTREE, Routes.TASKS].contains($0.url?.path ?? "")
            }.count
        }
        model.select(.overview)
        await transport.reset()
        try await open(page("https://github.com/example/repo/pull/7", branch: "feature"))
        #expect(model.selection == .session("s"), "\(surface)")

        try await open(page("https://github.com/example/repo/pull/8", branch: "elsewhere"))
        #expect(model.selection == .newSession, "\(surface)")
        let newTask = try #require(model.coordinator.newSession)
        let start = try #require(newTask.composer)
        #expect(newTask.projectID == "p" && start.text == "https://github.com/example/repo/pull/8", "\(surface)")
        #expect(start.linkedKey?.key == "REC-8", "\(surface)")
        let started = await creates()
        #expect(started == 0 && model.sessions.map(\.id) == ["s"], "\(surface)")

        model.select(.overview)
        await #expect(throws: BackendError.self) {
            try await open(page("https://github.com/someone/else/pull/3", branch: "x", project: nil))
        }
        let startedElsewhere = await creates()
        #expect(model.selection == .overview && desktop.browsers.isEmpty && startedElsewhere == 0, "\(surface)")
        if surface != .row {
            // From outside the window, the reason is where the app reports errors.
            #expect(model.error == "No project with a workspace matches this page.", "\(surface)")
        }
        // The tray brings the window up itself for a failure; the notice's coordinator does.
        #expect(windows == (surface == .tray ? 1 : 0), "\(surface)")
        await model.stop()
    }
}

/// A tray review or notice that cannot open, clicked while a session is on screen, takes the window
/// to the Dashboard, where the root error shows, rather than leaving the reason invisible.
@MainActor @Test func aFailedOutsideOpenShowsItsReasonOnTheDashboard() async throws {
    for notice in [false, true] {
        let preferences = TestDefaults.store("outside-failure")
        let runtime = RefreshRuntime(), transport = runtime.transport
        await transport.addSession()
        let model = refreshApp(runtime, preferences: preferences, desktop: ProjectPageActions())
        var windows = 0
        model.showMainWindow = { windows += 1 }
        await model.start()
        try await refreshEventually { model.sessions.contains { $0.id == "s" } && model.connection == "Connected" }
        model.select(.session("s"))
        let elsewhere = OpenPageRequest(url: "https://github.com/someone/else/pull/3", kind: "github", title: "PR #3")
        await #expect(throws: BackendError.self) {
            if notice { _ = try await model.openNotificationPage(elsewhere) } else { try await model.openTrayReview(elsewhere) }
        }
        #expect(model.selection == .overview, "notice: \(notice)")
        #expect(model.root.error == "No project with a workspace matches this page.", "notice: \(notice)")
        // The tray raises the window itself; a notice's coordinator does it for the notice.
        #expect(windows == (notice ? 0 : 1), "notice: \(notice)")
        await model.stop()
    }
}

/// Activity lives in the Settings window: a log row that opened brings the main window up.
@MainActor @Test func anActivityRowThatOpensBringsTheMainWindowUp() async throws {
    let preferences = TestDefaults.store("logs-open")
    let runtime = RefreshRuntime(), transport = runtime.transport
    await transport.addSession()
    let model = refreshApp(runtime, preferences: preferences, desktop: ProjectPageActions())
    var windows = 0
    model.showMainWindow = { windows += 1 }
    await model.start()
    try await refreshEventually { model.sessions.contains { $0.id == "s" } && model.connection == "Connected" }
    let logs = try #require(model.logs)
    var request = OpenPageRequest(url: "https://github.com/example/repo/pull/7", kind: "github", title: "PR #7",
                                  repo: "example/repo", branch: "feature")
    request.projectID = "p"
    logs.navigation.open(request); await logs.navigation.waitForOpen()
    #expect(model.selection == .session("s") && windows == 1)
    // One that fails leaves the window where it is; the row shows why.
    logs.navigation.open(OpenPageRequest(url: "https://github.com/someone/else/pull/3", kind: "github", title: "PR #3"))
    await logs.navigation.waitForOpen()
    #expect(windows == 1 && logs.navigation.error != nil)
    await model.stop()
}

/// A subagent's thread is not a row of the sidebar or of Projects, but the app can go to it from
/// its parent's chat, where it opens read-only: it follows its parent's agent.
@MainActor @Test func aSubagentThreadOpensReadOnlyAndStaysOutOfTheLists() async throws {
    let preferences = TestDefaults.store("refresh-subagent")
    let runtime = RefreshRuntime()
    let model = refreshApp(runtime, preferences: preferences)
    await model.start()
    try await refreshEventually { model.chats.error != nil }
    let selection = ChatThreadShell.ModelSelection(provider: "claudeAgent", model: "haiku")
    model.chats.receive(ChatThreadShell(id: "parent", projectId: ChatProject.standalone, title: "Parent", modelSelection: selection,
                                        workingDirectory: "/work", createdAt: "2026-10-05T10:00:00.000Z"))
    model.chats.receive(ChatThreadShell(id: "subagent:parent:toolu_1", projectId: ChatProject.standalone, title: "List files",
                                        modelSelection: selection, workingDirectory: "/work", createdAt: "2026-10-05T10:00:01.000Z",
                                        parentThreadId: "parent"))
    try await refreshEventually { model.root.entries.contains { $0.chatID == "parent" || $0.children.contains { $0.chatID == "parent" } } }
    let chatIDs = model.root.entries.flatMap { [$0] + $0.children }.compactMap(\.chatID)
    #expect(chatIDs == ["parent"])
    #expect(model.rootState().chats.contains { $0.id == "subagent:parent:toolu_1" })
    #expect(model.makeChatModel(threadID: "parent")?.live.context.readOnly == false)
    let child = try #require(model.makeChatModel(threadID: "subagent:parent:toolu_1"))
    #expect(child.live.context.readOnly && child.live.context.cwd == "/work")
    await model.stop()
}

/// A new chat is titled twice as its first turn runs (the first message, then the generated title),
/// each a `chat-shell` event for the chat on screen: the title changes and nothing else. The screen,
/// its chat and the view that shows it are the ones New Task opened.
@MainActor @Test func aNewChatsTitlesChangeOnlyItsTitleNotItsScreen() async throws {
    let preferences = TestDefaults.store("refresh-chat-titles")
    let runtime = RefreshRuntime()
    await runtime.transport.chatsUp("[]")
    let model = refreshApp(runtime, preferences: preferences)
    await model.start()
    try await refreshEventually { model.chats.loaded }

    // New Task made the chat and sent its first message: the app hears of it, then goes to it.
    let selection = ChatThreadShell.ModelSelection(provider: "claudeAgent", model: "default")
    model.newSessionChatCreated(ChatThreadShell(id: "new", projectId: ChatProject.standalone, title: ChatProject.untitled,
                                                modelSelection: selection, workingDirectory: "/scratch/new"))
    model.coordinator.navigate(to: .chat("new"))
    let screen = try #require(model.coordinator.chatCoordinator)
    let live = screen.model.live
    // The real main window draws it, so a screen made again would put the conversation in a new host.
    let window = MainWindowController(model: model)
    window.window?.moveAside(); window.window?.orderBack(nil)
    defer { window.window?.orderOut(nil) }
    func host(in view: NSView?) -> ChatSurfaceHost? { view.flatMap { $0 as? ChatSurfaceHost ?? $0.subviews.lazy.compactMap(host).first } }
    try await refreshEventually { host(in: window.window?.contentView)?.transcript === live.chat.transcript }
    let shown = try #require(host(in: window.window?.contentView))

    func shellEvent(_ title: String, updated: String) throws -> ServerEvent {
        try JSONDecoder().decode(ServerEvent.self, from: Data(#"""
            {"type":"chat-shell","shell":{"id":"new","projectId":"cascade-standalone","title":"\#(title)",
             "modelSelection":{"provider":"claudeAgent","model":"default"},"workingDirectory":"/scratch/new",
             "createdAt":"2026-10-05T10:00:00.000Z","updatedAt":"\#(updated)"}}
            """#.utf8))
    }
    runtime.onEvent(.message(try shellEvent("Reply with exactly the word PONG", updated: "2026-10-05T10:00:01.000Z")))
    try await refreshEventually { screen.model.title == "Reply with exactly the word PONG" }
    runtime.onEvent(.message(try shellEvent("PONG reply test", updated: "2026-10-05T10:00:05.000Z")))
    try await refreshEventually { screen.model.title == "PONG reply test" }

    #expect(model.selection == .chat("new"))
    #expect(model.coordinator.chatCoordinator === screen && !screen.retired)
    #expect(screen.model.live === live && !live.retired)
    try await Task.sleep(for: .milliseconds(300))
    #expect(host(in: window.window?.contentView) === shown && shown.transcript === live.chat.transcript, "the conversation was put in another host")
    if case .chatCoordinator(let current) = model.coordinator.root { #expect(current === screen) } else { Issue.record("no chat screen") }
    await model.stop()
}

@MainActor @Test func aProjectsNewTaskShowsItsRowSelected() async throws {
    let preferences = TestDefaults.store("project-new-task")
    let runtime = RefreshRuntime()
    await runtime.transport.addSession()
    let model = refreshApp(runtime, preferences: preferences)
    await model.start()
    try await refreshEventually { model.root.entries.contains { $0.id == "project:p" } }
    // The project row's New Task shows that row selected until anything else is chosen,
    // New Task's own row included; its Settings shows it selected too.
    model.newTask(in: "p")
    #expect(model.selection == .newSession && model.root.sidebarSelection == .project("p"))
    model.select(.overview)
    #expect(model.root.sidebarSelection == .overview)
    model.newTask(in: "p")
    model.select(.newSession)
    #expect(model.root.sidebarSelection == .newSession)
    model.openProjectSettings("p")
    #expect(model.root.sidebarSelection == .project("p"))
    // A New Task that did not open on the project leaves the selection where it was.
    model.select(.newSession)
    model.newTask(in: "missing")
    #expect(model.root.sidebarSelection == .newSession)
    await model.stop()
}

/// The pane's divider stops where the screen's column reaches its minimum. Past it AppKit pushed
/// the drag on into the sidebar and then collapsed the screen's column, and the columns jumped
/// between the two as the drag went on. AppKit asks the controller this during a drag.
@MainActor @Test func thePanesDividerStopsAtTheScreensMinimumAndLeavesTheSidebar() async throws {
    let preferences = TestDefaults.store("split-stop")
    let model = refreshApp(RefreshRuntime(), preferences: preferences)
    let window = MainWindowController(model: model)
    window.window?.moveAside(); window.window?.orderBack(nil)
    defer { window.window?.orderOut(nil) }
    let split = try #require(window.window?.contentViewController as? MainSplitViewController)
    // The widths AppKit saved for the real window may have the sidebar shut: open it here.
    split.splitViewItems[0].isCollapsed = false
    split.view.layoutSubtreeIfNeeded()
    let view = split.splitView, sidebar = split.splitViewItems[0].viewController.view
    let screenStart = sidebar.convert(sidebar.bounds, to: view).maxX + view.dividerThickness
    // Dragged far left, past the sidebar: held at the screen's minimum.
    #expect(split.splitView(view, constrainSplitPosition: 40, ofSubviewAt: 1) == screenStart + MainWindowMetrics.contentMin)
    // Anywhere the screen keeps its minimum, and the sidebar's own divider, as asked.
    #expect(split.splitView(view, constrainSplitPosition: screenStart + 600, ofSubviewAt: 1) == screenStart + 600)
    #expect(split.splitView(view, constrainSplitPosition: 200, ofSubviewAt: 0) == 200)
}

/// The whole window as it stands: the sidebar's rows and foot, the toolbar's own items and the Dashboard, at a wide size and at the least one.
@MainActor @Test func theMainWindowStandsAtItsSizes() async throws {
    let model = refreshApp(RefreshRuntime(), preferences: TestDefaults.store("main-window-look"))
    let controller = MainWindowController(model: model)
    let window = try #require(controller.window)
    window.moveAside(); window.orderBack(nil)
    defer { window.orderOut(nil) }
    await model.start()
    try await refreshEventually { model.lastUpdate != nil && model.dashboard?.prs.loading == false }
    func find<V: NSView>(_ type: V.Type, in view: NSView?) -> V? { view.flatMap { $0 as? V ?? $0.subviews.lazy.compactMap { find(type, in: $0) }.first } }
    for (name, size) in [("wide", NSSize(width: 1280, height: 800)), ("least", window.minSize)] {
        window.setContentSize(size)
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(400))
        let sidebar = try #require(find(SidebarView.self, in: window.contentView)), account = try #require(find(SidebarAccountButton.self, in: sidebar))
        #expect(sidebar.frame.height == window.frame.height && account.convert(account.bounds, to: nil).minY < 1, "\(sidebar.frame)")
        window.picture("main-\(name)")
    }
    await model.stop()
}

/// A paired Mac's tabs stand in the window's real pane column as a session's do: the strip in the toolbar's
/// zone, and the picture under it, not behind the toolbar.
@MainActor @Test func aPairedMacsPaneLeavesTheToolbarsZoneToItsStrip() async throws {
    let model = refreshApp(RefreshRuntime(), preferences: TestDefaults.store("remote-pane"))
    let controller = MainWindowController(model: model)
    let window = try #require(controller.window)
    window.moveAside(); window.orderBack(nil)
    defer { window.orderOut(nil) }
    let session = WorkspaceSession(id: "s1", projectId: "p", workspace: "/r", worktree: "/r-s1", title: "Build", branch: "b", url: "", createdAt: nil)
    let remote = RemoteTerminalModel(peer: "ab", session: session, macName: "Mac mini",
                                     terminal: TerminalSession(pairKey: "s1", cwd: "/elsewhere", paired: true))
    defer { remote.retire() }
    remote.browserRead = { _ in throw CancellationError() }
    model.coordinator.root = .remoteTerminal(remote)
    remote.setPaneShown(true)
    func picture(in view: NSView?) -> NSView? {
        guard let view else { return nil }
        return view is RemoteBrowserView.Surface ? view : view.subviews.lazy.compactMap { picture(in: $0) }.first
    }
    func top() -> CGFloat? { picture(in: window.contentView).map { $0.convert($0.bounds, to: nil).maxY } }
    try await refreshEventually {
        window.layoutIfNeeded()
        return (picture(in: window.contentView)?.frame.width ?? 0) >= MainWindowMetrics.paneMin - 1
    }
    #expect(window.contentLayoutRect.maxY < window.frame.height - 30, "there is a toolbar")
    #expect(abs(try #require(top()) - window.contentLayoutRect.maxY) < 1)

    // As it slides shut and open again, the terminal beside it is given its new size once, and its program told of it once.
    window.setContentSize(NSSize(width: 1300, height: 700))
    let terminal = try #require(window.contentView?.first(WorkspaceTerminalView.self))
    var widths: [UInt16] = []
    func slide(open: Bool, until done: () -> Bool) async throws {
        widths = [try #require(terminal.grid).cols]
        remote.setPaneShown(open)
        for _ in 0..<2000 where !done() {
            if let cols = terminal.grid?.cols, cols != widths.last { widths.append(cols) }
            try await Task.sleep(for: .milliseconds(1))
        }
        try await Task.sleep(for: .milliseconds(100))
        if let cols = terminal.grid?.cols, cols != widths.last { widths.append(cols) }
    }
    try await Task.sleep(for: .milliseconds(300))
    let narrow = terminal.bounds.width
    try await slide(open: false) { terminal.bounds.width >= narrow + MainWindowMetrics.paneMin - 1 }
    #expect(widths.count == 2 && widths[1] > widths[0], "\(widths)")
    try await slide(open: true) { terminal.bounds.width <= narrow + 1 && widths.count > 1 }
    #expect(widths.count == 2 && widths[1] < widths[0], "\(widths)")

    // Its session left in the middle of a slide, and gone back to after it: as wide as its view, not as it was held.
    let standing = try #require(terminal.grid).cols, home = try #require(terminal.superview)
    try await slide(open: false) { terminal.bounds.width >= narrow + MainWindowMetrics.paneMin - 1 }
    let wide = terminal.bounds.width
    remote.setPaneShown(true)
    try await refreshEventually { terminal.bounds.width < wide - 2 }
    terminal.removeFromSuperview()
    try await Task.sleep(for: .milliseconds(600))
    terminal.fill(home)
    try await refreshEventually { window.layoutIfNeeded(); return terminal.bounds.width <= narrow + 1 }
    terminal.layoutSubtreeIfNeeded()
    #expect(terminal.grid?.cols == standing, "\(terminal.grid?.cols ?? 0) of \(standing)")
}

/// Going through many sessions' changes keeps the diffs of the last few, the one on screen among them, and a session whose
/// diff went makes it again when it asks.
@MainActor @Test func onlyTheLastSessionsChangesAreKept() async throws {
    let runtime = RefreshRuntime()
    let model = refreshApp(runtime, preferences: TestDefaults.store("changes-kept"))
    await model.start()
    let records = (0...AppViewModel.mostChanges + 2).map { index in
        WorkspaceSession(id: "changes-\(index)", projectId: "p", workspace: "/fixture", worktree: "/fixture/work-\(index)",
                         title: "Session \(index)", branch: "", url: "", createdAt: nil)
    }
    for record in records {
        model.createdSession(record)
        let context = try #require(model.viewer.contexts["task:\(record.id)"])
        model.prepareChanges(for: record, context: context)
    }
    #expect(model.diffModels.count == AppViewModel.mostChanges)
    #expect(model.diffModels["task:\(records[0].id)"] == nil, "the first asked for went")
    #expect(model.diffModels["task:\(records.last!.id)"] != nil, "the one on screen stays")
    let first = try #require(model.viewer.contexts["task:\(records[0].id)"])
    model.prepareChanges(for: records[0], context: first)
    #expect(model.diffModels["task:\(records[0].id)"] != nil, "made again when asked")
    #expect(model.diffModels.count == AppViewModel.mostChanges)
    await model.stop()
}
