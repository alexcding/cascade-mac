import AppKit
import Foundation
import Testing

// MARK: - Fixtures

/// The backend's chat route, answering by method; every request it gets is kept.
private actor ChatTransport: BackendTransport {
    private(set) var bodies: [JSONValue] = []
    var paths: [String] = []

    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        paths.append(url.path)
        let body = try JSONDecoder().decode(JSONValue.self, from: request.httpBody ?? Data("{}".utf8))
        bodies.append(body)
        let (status, reply): (Int, String) = switch body["method"]?.string {
        case "chat.listThreads":
            (200, #"{"result":[{"id":"t1","projectId":"p","title":"Fix the build","modelSelection":{"provider":"claudeAgent","model":"opus"},"runtimeMode":"approval-required","workingDirectory":"/work","createdAt":"2026-10-01T00:00:00.000Z","updatedAt":"2026-10-02T00:00:00.000Z","archivedAt":null,"latestTurn":{"turnId":"u","state":"running","requestedAt":"x","startedAt":null,"completedAt":null,"assistantMessageId":null},"session":null,"hasPendingApprovals":true,"branch":null,"worktreePath":null,"interactionMode":"default"},{"id":42},{"id":"t2","projectId":"cascade-standalone","title":"","modelSelection":{"provider":"codex","model":"gpt-5"},"worktreePath":"/elsewhere","createdAt":"2026-10-03T00:00:00.000Z","archivedAt":"2026-10-04T00:00:00.000Z"}]}"#)
        case "orchestration.dispatchCommand": (200, #"{"result":{"sequence":7}}"#)
        case "chat.providerStatuses": (200, #"{"result":[{"provider":"claudeAgent","status":"ready","available":true,"authStatus":"authenticated","checkedAt":"x"}]}"#)
        case "provider.listModels": (200, #"{"result":{"models":[{"slug":"sonnet","name":"Sonnet"},{"slug":"opus","name":"Opus","isDefault":true}]}}"#)
        case "unknown.method": (400, #"{"error":{"message":"No such method","code":"unavailable"}}"#)
        default: (500, #"{"error":"exploded"}"#)
        }
        return (Data(reply.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@MainActor private func chatService(_ transport: ChatTransport) throws -> any ChatServing {
    // Through the app's own factory, as `AppViewModel` makes it.
    NativeBackendFeatureFactory().chat(api: try APIClient(baseURL: URL(string: "http://127.0.0.1:1")!, transport: transport))
}

/// A chat service whose every call is answered by a closure, for the store and the new-chat sheet.
private struct ScriptedChat: ChatServing {
    let answer: @Sendable (String, JSONValue) async throws -> JSONValue
    func rpc(_ method: String, params: JSONValue) async throws -> JSONValue { try await answer(method, params) }
}

/// Waits, a turn at a time, for what a task under test is about to do.
@MainActor private func until(_ condition: () -> Bool) async {
    for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
}

private func shell(_ id: String, project: String, created: String) -> ChatThreadShell {
    ChatThreadShell(id: id, projectId: project, title: id, modelSelection: .init(provider: "claudeAgent", model: "opus"),
                    workingDirectory: "/work/\(id)", createdAt: created)
}

private struct NoBackend: ChatPageBackend {
    func call(_ method: String, params: JSONValue) async throws -> JSONValue { throw ChatRPCError(message: "none") }
    func providers() async throws -> JSONValue { [] }
    func snapshot(threadID: String) async throws -> JSONValue { throw ChatRPCError(message: "none") }
}

private func pageContext(_ id: String = "t1") -> ChatPageContext {
    ChatPageContext(threadId: id, projectId: "p", cwd: "/work", projectName: "Project")
}

// MARK: - Subagent threads

@MainActor @Test func subagentThreadsAreKeptButNotListed() async throws {
    var child = shell("subagent:parent:toolu_1", project: "p", created: "2026-02-02")
    child.parentThreadId = "parent"
    let listing: JSONValue = try .from([shell("parent", project: "p", created: "2026-02-01"), child,
                                        shell("loose", project: ChatProject.standalone, created: "2026-01-15")].map(Encoded.init))
    let store = ChatListStore()
    store.connect(ScriptedChat { _, _ in listing })
    await store.settle()

    // The backend's shell names the parent; the store keeps the child so its parent's page can open it.
    let decoded = try JSONValue.from(["id": "c", "projectId": "p", "title": "List files [general-purpose]", "parentThreadId": "parent"])
        .decode(ChatThreadShell.self)
    #expect(decoded.subagent && decoded.parentThreadId == "parent")
    #expect(store.shell(child.id)?.subagent == true && store.shell("parent")?.subagent == false)
    // Lists (sidebar, Projects) leave it out; routing, which takes the app to it, does not.
    #expect(store.visible().map(\.id) == ["parent", "loose"])
    #expect(store.grouped(projectIDs: ["p"]).byProject["p"]?.map(\.id) == ["parent"])
    #expect(store.visible(includeSubagents: true).map(\.id) == [child.id, "parent", "loose"])
}

// MARK: - ChatService

@MainActor @Test func chatServiceSendsMethodsAndDecodesShells() async throws {
    let transport = ChatTransport()
    let service = try chatService(transport)

    let shells = try await service.listThreads()
    // The unreadable row is left out rather than losing the list.
    #expect(shells.map(\.id) == ["t1", "t2"])
    let first = try #require(shells.first)
    #expect(first.cwd == "/work" && first.cli == "claude" && first.working && first.needsInput)
    #expect(shells[1].cwd == "/elsewhere" && shells[1].cli == "codex" && shells[1].standalone)
    #expect(shells[1].label == String(localized: "New Chat"))

    _ = try await service.listThreads(projectID: "p")
    let created = try await service.createThread(projectID: "p", cwd: "/work", provider: "claudeAgent", model: "opus", id: "new-thread",
                                                 now: Date(timeIntervalSince1970: 0))
    #expect(created == ChatCreated(id: "new-thread", workingDirectory: "/work"))
    try await service.renameThread("t1", to: "Renamed")
    try await service.deleteThread("t1")
    let models = try await service.listModels(provider: "claudeAgent", cwd: "/work")
    #expect(models.map(\.slug) == ["sonnet", "opus"] && models[1].isDefault == true)

    let bodies = await transport.bodies
    #expect(await transport.paths.allSatisfy { $0 == Routes.CHAT_RPC })
    #expect(bodies[0] == ["method": "chat.listThreads", "params": [:]])
    #expect(bodies[1]["params"] == ["projectId": "p"])
    let create = try #require(bodies[2]["params"]?["command"])
    #expect(bodies[2]["method"] == "orchestration.dispatchCommand")
    #expect(create["type"] == "thread.create" && create["threadId"] == "new-thread" && create["projectId"] == "p")
    #expect(create["modelSelection"] == ["provider": "claudeAgent", "model": "opus"])
    #expect(create["runtimeMode"] == "approval-required" && create["workingDirectory"] == "/work")
    #expect(create["title"] == .string(ChatProject.untitled) && create["createdAt"] == "1970-01-01T00:00:00.000Z")
    #expect(create["commandId"]?.string?.isEmpty == false && create["branch"] == .null)
    let rename = try #require(bodies[3]["params"]?["command"])
    #expect(rename["type"] == "thread.meta.update" && rename["threadId"] == "t1" && rename["title"] == "Renamed")
    #expect(bodies[4]["params"]?["command"]?["type"] == "thread.delete")
    #expect(bodies[5]["params"] == ["provider": "claudeAgent", "cwd": "/work"])

    // A refusal keeps its message and code; a bare router error its text.
    await #expect(throws: ChatRPCError(message: "No such method", code: "unavailable")) {
        try await service.rpc("unknown.method", params: [:])
    }
    await #expect(throws: ChatRPCError(message: "exploded")) { try await service.rpc("other", params: [:]) }
}

@Test func chatEventsDecodeFromTheBackendStream() throws {
    let thread = try JSONDecoder().decode(ServerEvent.self, from: Data(#"{"type":"chat-thread","threadId":"t1","events":[{"sequence":3,"type":"thread.message-sent","payload":{"ok":true}}]}"#.utf8))
    #expect(thread.threadId == "t1" && thread.events?.first?["sequence"] == 3 && thread.events?.first?["payload"]?["ok"] == true)
    let shellEvent = try JSONDecoder().decode(ServerEvent.self, from: Data(#"{"type":"chat-shell","shell":{"id":"t1","projectId":"p","title":"Named"}}"#.utf8))
    #expect(try shellEvent.shell?.decode(ChatThreadShell.self).title == "Named")
    let removed = try JSONDecoder().decode(ServerEvent.self, from: Data(#"{"type":"chat-removed","threadId":"t9"}"#.utf8))
    #expect(removed.threadId == "t9" && removed.events == nil)
}

// MARK: - ChatListStore

@MainActor @Test func chatListGroupsByProjectAndFollowsEvents() async throws {
    let listing: JSONValue = try .from([shell("old", project: "p", created: "2026-01-01"), shell("new", project: "p", created: "2026-02-01"),
                                        shell("loose", project: ChatProject.standalone, created: "2026-01-15"),
                                        shell("orphan", project: "gone", created: "2026-01-10")].map(Encoded.init))
    let store = ChatListStore()
    var loads = 0
    store.onLoad = { loads += 1 }
    store.connect(ScriptedChat { method, _ in
        #expect(method == "chat.listThreads")
        return listing
    })
    await store.settle()
    #expect(store.loaded && loads == 1)

    let grouped = store.grouped(projectIDs: ["p"])
    // Newest first; a chat of a project that is gone goes with the standalone ones.
    #expect(grouped.byProject["p"]?.map(\.id) == ["new", "old"])
    #expect(grouped.standalone.map(\.id) == ["loose", "orphan"])

    // `chat-shell` updates or adds; `chat-removed` takes it out.
    var renamed = shell("old", project: "p", created: "2026-01-01")
    renamed.title = "Renamed"
    store.receive(shell: try .from(Encoded(renamed)))
    #expect(store.shell("old")?.title == "Renamed")
    store.receive(shell: ["id": 3])
    #expect(store.shells.count == 4)
    store.remove("loose")
    #expect(store.grouped(projectIDs: ["p"]).standalone.map(\.id) == ["orphan"])

    // What an event said while a listing was on its way outlives the older listing.
    let gate = AsyncStream<Void>.makeStream()
    store.connect(ScriptedChat { _, _ in
        for await _ in gate.stream { break }
        return listing
    })
    store.remove("new")
    store.receive(shell("fresh", project: "p", created: "2026-04-01"))
    gate.continuation.yield()
    await store.settle()
    #expect(store.shell("new") == nil && store.shell("fresh") != nil && store.shell("loose") != nil)
    #expect(loads == 2)
}

/// `ChatThreadShell` is only decoded by the app; the fixtures encode the fields it reads.
private struct Encoded: Encodable {
    let shell: ChatThreadShell
    init(_ shell: ChatThreadShell) { self.shell = shell }
    func encode(to encoder: any Encoder) throws {
        var object: [String: JSONValue] = ["id": .string(shell.id), "projectId": .string(shell.projectId), "title": .string(shell.title)]
        if let selection = shell.modelSelection { object["modelSelection"] = ["provider": .string(selection.provider), "model": .string(selection.model)] }
        if let folder = shell.workingDirectory { object["workingDirectory"] = .string(folder) }
        if let created = shell.createdAt { object["createdAt"] = .string(created) }
        if let parent = shell.parentThreadId { object["parentThreadId"] = .string(parent) }
        try JSONValue.object(object).encode(to: encoder)
    }
}

// MARK: - Files

/// A folder with a file in it, a file beside it and a link out of it, for the confinement tests.
private struct ChatFolder {
    let root: URL
    let folder: String
    let inside: String
    let outside: String

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("chat-files-\(UUID().uuidString)")
        let work = root.appendingPathComponent("work/src")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        try Data("main".utf8).write(to: work.appendingPathComponent("main.swift"))
        try Data("secret".utf8).write(to: root.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("work/escape").path,
                                                   withDestinationPath: root.appendingPathComponent("secret.txt").path)
        // The temporary folder is itself behind a link (/var → /private/var): the real paths are compared.
        folder = root.appendingPathComponent("work").path
        inside = ChatFileAccess.real(work.appendingPathComponent("main.swift").path)!
        outside = ChatFileAccess.real(root.appendingPathComponent("secret.txt").path)!
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
}

/// The conversation is what the agent wrote: a file it links to is followed only inside the chat's folder, after `..` and links
/// are resolved.
@MainActor @Test func aChatOpensOnlyFilesInsideItsFolder() async throws {
    let files = try ChatFolder()
    defer { files.remove() }
    let file = { TerminalChat.file($0, in: files.folder) }
    #expect(file("src/main.swift:12")?.path == files.inside && file("src/main.swift:12")?.line == 12)
    #expect(file(files.folder + "/src/../src/main.swift")?.path == files.inside)
    for path in ["../secret.txt", files.outside, "escape", "/etc/hosts", "~/.ssh/id_rsa", "src/missing.swift"] { #expect(file(path) == nil, "\(path)") }

    #expect(ChatFileAccess.confined(files.folder, to: files.folder) == ChatFileAccess.real(files.folder))
    #expect(ChatFileAccess.confined("src/main.swift", to: "") == nil, "A chat with no folder opens nothing")
    // A sibling whose name starts with the folder's is not inside it.
    let sibling = files.root.appendingPathComponent("work-other")
    try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
    #expect(ChatFileAccess.confined(sibling.path, to: files.folder) == nil)
}

/// What would run something when opened is shown in Finder instead.
@Test func chatFilesThatWouldRunAreNotOpened() throws {
    let files = try ChatFolder()
    defer { files.remove() }
    #expect(!ChatFileAccess.runsWhenOpened(files.inside))
    #expect(!ChatFileAccess.runsWhenOpened(files.folder), "A plain folder opens in Finder")
    let work = URL(fileURLWithPath: files.folder)
    for name in ["Run.command", "Shell.terminal", "Tool.tool", "install.pkg", "go.sh", "Link.webloc"] {
        let file = work.appendingPathComponent(name)
        try Data("x".utf8).write(to: file)
        #expect(ChatFileAccess.runsWhenOpened(file.path), "\(name)")
    }
    let app = work.appendingPathComponent("Thing.app/Contents")
    try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
    #expect(ChatFileAccess.runsWhenOpened(work.appendingPathComponent("Thing.app").path))
    let binary = work.appendingPathComponent("build-it")
    try Data("#!/bin/sh\n".utf8).write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    #expect(ChatFileAccess.runsWhenOpened(binary.path))
}

// MARK: - New Chat

@MainActor @Test func newChatOffersInstalledAgentsAndCreatesOnTheChosenModel() async throws {
    let commands = CommandLog()
    let model = NewChatViewModel(projectID: "p", projectName: "Project", folder: "/work", service: ScriptedChat { method, params in
        switch method {
        case "chat.providerStatuses":
            return [["provider": "claudeAgent", "available": true, "status": "ready"],
                    ["provider": "codex", "available": false, "status": "error", "message": "codex not found"]]
        case "provider.listModels": return ["models": [["slug": "sonnet"], ["slug": "opus", "isDefault": true]]]
        case "orchestration.dispatchCommand":
            await commands.add(params["command"] ?? .null)
            return ["sequence": 1]
        default: throw ChatRPCError(message: "unexpected \(method)")
        }
    })
    var created: [ChatThreadShell] = []
    model.onAction = { if case .created(let shell) = $0 { created.append(shell) } }
    await model.load()
    await until { model.model != nil }
    #expect(model.agents.map(\.cli) == ["claude", "codex"])
    #expect(model.agents.map(\.usable) == [true, false] && model.agents[1].note == "codex not found")
    #expect(model.agent == "claude" && model.model == "opus" && model.canCreate)

    await model.create()
    let command = try #require(await commands.values.first)
    #expect(command["projectId"] == "p" && command["workingDirectory"] == "/work" && command["modelSelection"]?["model"] == "opus")
    #expect(created.first?.id == command["threadId"]?.string && created.first?.projectId == "p" && created.first?.cli == "claude")

    model.retire()
    await model.create()
    #expect(await commands.values.count == 1)
}

/// New Task's chat needs no folder (the backend makes one) and asks for models with none; a project
/// chat with no folder says so rather than offering a chat that cannot start.
@MainActor @Test func aNewTaskChatNeedsNoFolder() async throws {
    let asked = CommandLog()
    let service = ScriptedChat { method, params in
        switch method {
        case "chat.providerStatuses": return [["provider": "claudeAgent", "available": true, "status": "ready"]]
        case "provider.listModels":
            await asked.add(params["cwd"] ?? .null)
            return ["models": [["slug": "opus"]]]
        default: throw ChatRPCError(message: "unexpected \(method)")
        }
    }
    let model = NativeChatFeatureFactory().newChat(agent: nil, service: service)
    await model.load()
    await until { model.model != nil }
    #expect(model.standalone && model.folder.isEmpty && model.canCreate && !model.missingFolder)
    #expect(await asked.values.last == .null, "no cwd")

    let project = NewChatViewModel(projectID: "p", projectName: "Project", folder: "", service: service)
    #expect(project.missingFolder && !project.canCreate)
}

private actor CommandLog {
    private(set) var values: [JSONValue] = []
    func add(_ value: JSONValue) { values.append(value) }
}

// MARK: - Routing

@MainActor private final class ChatRuntimeFixture: ChatCoordinating {
    var made: [String] = []
    var performed: [ChatViewModel.Action] = []
    var available: Set<String> = ["t1", "t2"]
    func makeChatModel(threadID: String) -> ChatViewModel? {
        guard available.contains(threadID) else { return nil }
        made.append(threadID)
        return ChatViewModel(threadID: threadID, shell: nil, projectName: "Project",
                             live: LiveChat(context: pageContext(threadID), backend: NoBackend()))
    }
    func performChatAction(_ action: ChatViewModel.Action, threadID: String) { performed.append(action) }
    var shownAgain: [String] = []
    var moved: Set<String> = []
    func chatShownAgain(_ model: ChatViewModel, at destination: SidebarDestination) -> Bool {
        shownAgain.append(model.threadID)
        return !moved.contains(model.threadID)
    }
}

@Test func chatDeepLinksRoundTrip() throws {
    let router = CascadeRouter()
    let link = DeepLink(.destination(.chat("3f2a-thread")))
    let url = try #require(router.url(for: link))
    #expect(url.absoluteString == "cascade://app/chats/3f2a-thread")
    #expect(router.deepLink(for: url) == link)
    #expect(router.deepLink(for: URL(string: "cascade://app/chats/a/b")!) == nil)
    #expect(router.deepLink(for: URL(string: "cascade://app/chats")!) == nil)
}

@MainActor @Test func chatSelectionMakesItsScreenAndKeepsItOnLeaving() throws {
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }))
    let runtime = ChatRuntimeFixture()
    coordinator.chatRuntime = runtime

    coordinator.navigate(to: .chat("t1"))
    guard case .chatCoordinator(let first) = coordinator.root else { Issue.record("no chat screen: \(coordinator.root)"); return }
    #expect(first.threadID == "t1" && runtime.made == ["t1"])
    #expect(first.canPresent())
    // Rebuilding the root keeps the same screen.
    coordinator.refreshRoot()
    #expect(coordinator.chatCoordinator === first && runtime.made == ["t1"])

    // What the chat asks for goes to the app while it is the one on screen.
    let link = URL(string: "https://example.com")!
    first.model.live.onEvent(.openLink(link))
    #expect(runtime.performed == [.openLink(link)])

    coordinator.navigate(to: .chat("t2"))
    #expect(coordinator.chatCoordinator?.threadID == "t2")
    // Left, it is kept as it was, and asks for nothing.
    #expect(!first.retired && coordinator.openChats.map(\.threadID) == ["t2", "t1"])
    first.model.live.onEvent(.openLink(link))
    #expect(runtime.performed.count == 1 && !first.canPresent())
    let second = try #require(coordinator.chatCoordinator)

    // A chat the app cannot show yet is a placeholder, not a screen.
    coordinator.navigate(to: .chat("missing"))
    #expect(!second.retired && coordinator.chatCoordinator == nil)
    if case .unavailable = coordinator.root {} else { Issue.record("expected a placeholder") }

    // A deleted chat on screen sends the window back to Projects.
    coordinator.navigate(to: .chat("t1"))
    let third = try #require(coordinator.chatCoordinator)
    coordinator.chatRemoved("t1")
    #expect(third === first && runtime.made == ["t1", "t2"], "the same screen, not another")
    #expect(coordinator.selection == .overview && third.retired && third.model.live.retired && coordinator.chatCoordinator == nil)
    third.model.live.onEvent(.openLink(link))
    #expect(runtime.performed.count == 1)
    // One deleted while another is shown goes too.
    coordinator.chatRemoved("t2")
    #expect(second.retired && coordinator.openChats.isEmpty)
}

@MainActor @Test func onlyTheChatsLeftLastAreKept() throws {
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }))
    let runtime = ChatRuntimeFixture()
    coordinator.chatRuntime = runtime
    let ids = (0...AppCoordinator.mostChats + 1).map { "c\($0)" }
    runtime.available.formUnion(ids)
    var first: ChatCoordinator?
    for id in ids { coordinator.navigate(to: .chat(id)); if first == nil { first = coordinator.chatCoordinator } }
    #expect(first?.retired == true && coordinator.openChats.count == AppCoordinator.mostChats + 1)
    #expect(coordinator.openChats.allSatisfy { !$0.retired })
    // The one on screen deleted takes no kept one with it.
    let kept = coordinator.keptChats
    coordinator.chatRemoved(try #require(ids.last))
    #expect(coordinator.keptChats.count == AppCoordinator.mostChats && zip(kept, coordinator.keptChats).allSatisfy { $0 === $1 && !$0.retired })
    // One gone back to is told what changed about it, and made anew when it cannot take that.
    coordinator.navigate(to: .chat(ids[5]))
    #expect(runtime.shownAgain == [ids[5]] && coordinator.chatCoordinator === kept.first { $0.threadID == ids[5] })
    runtime.moved = [ids[6]]
    coordinator.navigate(to: .chat(ids[6]))
    #expect(coordinator.chatCoordinator?.threadID == ids[6] && kept.first { $0.threadID == ids[6] }?.retired == true)
    for id in ids { coordinator.chatRemoved(id) }
    #expect(coordinator.openChats.isEmpty)
}

@MainActor @Test func sidebarListsEveryChatInItsFolderNewestFirstByTitle() {
    let project = Project(id: "p", name: "Project", repo: "o/r", color: nil, workspace: "/tmp")
    // No chat: no Chats folder, and the project holds no chat rows.
    let none = SidebarEntry.make(projects: [project], sessions: [workspaceSessionForChats("s")])
    #expect(!none.map(\.id).contains(SidebarEntry.chatsID))
    #expect(none.first { $0.id == "project:p" }?.children.map(\.id) == ["session:s"])

    // The first chat brings the folder and its row.
    var working = shell("busy", project: "p", created: "2026-02-01")
    working.latestTurn = .init(state: "running")
    let first = SidebarEntry.make(projects: [project], sessions: [workspaceSessionForChats("s")], chats: [working])
    #expect(Array(first.map(\.id).suffix(2)) == ["project:p", SidebarEntry.chatsID])
    #expect(first.last?.children.map(\.id) == ["chat:busy"])
    #expect(first.first { $0.id == SidebarEntry.chatsID }?.title == "Chats")
    #expect(first.first { $0.id == "project:p" }?.children.map(\.id) == ["session:s"], "project rows show only their sessions")

    // Every chat, a project's or not, in the order given (the store's, newest first), named by its title alone.
    let loose = shell("loose", project: ChatProject.standalone, created: "2026-01-01")
    let gone = shell("gone", project: "deleted", created: "2025-12-01")
    let entries = SidebarEntry.make(projects: [project], sessions: [], chats: [working, loose, gone])
    let chats = entries.flatMap(\.descendants).filter { $0.chatID != nil }
    #expect(chats.map(\.id) == ["chat:busy", "chat:loose", "chat:gone"])
    #expect(chats.map(\.subtitle) == ["", "", ""], "the Chats folder names no project or folder")
    // A New Task chat works in the folder the backend made for it.
    var scratch = shell("scratch", project: ChatProject.standalone, created: "2026-01-02")
    scratch.workingDirectory = "/Users/me/Library/Application Support/Cascade/chat/workspaces/scratch"
    #expect(scratch.inScratchFolder && !loose.inScratchFolder)
    // A fork of it works in its source's folder, which is no place either.
    var fork = shell("fork", project: ChatProject.standalone, created: "2026-01-03")
    fork.workingDirectory = scratch.workingDirectory
    #expect(fork.inScratchFolder)
    #expect(chats.first?.destination == .chat("busy"))
    if case .chat(let status) = chats.first?.role { #expect(status.working && status.cli == "claude") }
    else { Issue.record("not a chat row") }
    #expect(!entries.contains { $0.id == "label:other-chats" })
}

private func workspaceSessionForChats(_ id: String) -> WorkspaceSession {
    WorkspaceSession(id: id, projectId: "p", workspace: "/tmp", worktree: "/tmp/wt/\(id)", title: id, branch: id, url: "",
                     createdAt: "2026-01-01")
}

/// A project's menu starts a task, never a chat, and the Chats heading has no menu.
@MainActor @Test func sidebarMenusStartNoChatFromAProject() throws {
    _ = NSApplication.shared
    let preferences = TestDefaults.store("cascade-sidebar-test")
    let project = Project(id: "p", name: "Project", repo: "o/r", color: nil, workspace: "/tmp")
    let live = shell("live", project: "p", created: "2026-02-01")
    let value = CocoaSidebar(entries: SidebarEntry.make(projects: [project], sessions: [], chats: [live]),
                             selection: .overview, onSelect: { _ in })
    let coordinator = CocoaSidebar.Coordinator(parent: value, preferences: preferences)
    let outline = NSOutlineView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
    let column = NSTableColumn(identifier: .init("name"))
    outline.addTableColumn(column); outline.outlineTableColumn = column
    outline.dataSource = coordinator; outline.delegate = coordinator
    coordinator.outline = outline
    coordinator.update(value)
    func node(_ id: String) throws -> CocoaSidebar.Node {
        try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? CocoaSidebar.Node }.first { $0.entry.id == id })
    }
    let projectMenu = try #require(coordinator.menu(for: try node("project:p")))
    #expect(!projectMenu.items.contains { $0.title == "New Chat" })
    #expect(projectMenu.items.contains { $0.title == "New Task" })
    #expect(coordinator.menu(for: try node(SidebarEntry.chatsID)) == nil)
    let chatMenu = try #require(coordinator.menu(for: try node("chat:live")))
    let titles = chatMenu.items.map(\.title)
    #expect(titles.contains("Rename…") && titles.contains("Delete…"))
    #expect(!titles.contains("Archive") && !titles.contains("Unarchive"))
}

/// The chat asks for another (a fork it made): the window goes to it, and the app hears of it
/// first so it can read the list again. Its own is no ask.
@MainActor @Test func aForkIsShownInPlaceOfItsChat() throws {
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }))
    let runtime = ChatRuntimeFixture()
    coordinator.chatRuntime = runtime
    coordinator.navigate(to: .chat("t1"))
    let first = try #require(coordinator.chatCoordinator)

    first.model.live.onEvent(.openThread("t1"))
    #expect(runtime.performed.isEmpty && coordinator.chatCoordinator === first)

    first.model.live.onEvent(.openThread("t2"))
    #expect(runtime.performed == [.openThread("t2")])
    #expect(coordinator.selection == .chat("t2") && coordinator.chatCoordinator?.threadID == "t2")
    #expect(!first.retired && coordinator.openChats.count == 2)
}

extension PageAssets {
    /// Serves the page built in the repository (`macos/Resources/ChatPage`), which the test bundle
    /// does not carry. Set once and left: tests run together, and one clearing it when done would
    /// stop another's page from loading.
    static func useBuiltPage() {
        directoryOverride = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/ChatPage")
    }
}

/// The app's two copies of the images a message carries are the engine's own limit, Synara's.
@Test func aMessageCarriesAsManyImagesAsTheEngineTakes() throws {
    let contract = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("web/chat/vendor/synara/packages/contracts/src/orchestration.ts")
    let source = try String(contentsOf: contract, encoding: .utf8)
    let limit = try #require(source.firstMatch(of: /PROVIDER_SEND_TURN_MAX_ATTACHMENTS = (\d+);/).flatMap { Int($0.1) })
    #expect(ChatPagePick.maxImages == limit)
    #expect(ChatFirstMessage.maxImages == limit)

    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chat-pick-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let urls = try (0..<limit + 5).map { index in
        let url = folder.appendingPathComponent("shot-\(index).png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: url)
        return url
    }
    #expect(ChatPagePick.read(Array(urls.prefix(limit))).images.count == limit)
    // One over the limit goes to the box, which refuses it and says so.
    #expect(ChatPagePick.read(urls).images.count == limit + 1)
}

// MARK: - Sidebar row layout

/// A chat row's title has the row first: the subtitle takes only what the title leaves, truncating,
/// and is dropped before the title is cut.
@MainActor @Test func aChatRowsTitleWinsOverItsSubtitle() {
    let layout = SidebarCellView.titleAndSubtitle
    let gap = SidebarCellView.subtitleGap
    // Room for both: each at its own width.
    #expect(layout(200, 80, 60) == (80, 60))
    // Room for the title and part of the subtitle: the subtitle truncates, the title stays whole.
    #expect(layout(150, 80, 100) == (80, 150 - 80 - gap))
    // Too little left for a subtitle worth reading: it goes, and the title keeps its full width.
    #expect(layout(100, 80, 100) == (80, 0))
    // A title wider than the row is cut only to the row, with nothing left for the subtitle.
    #expect(layout(120, 300, 50) == (120, 0))
    #expect(layout(0, 80, 50) == (0, 0))
    // A subtitle shorter than the minimum shows whole when it fits.
    #expect(layout(110, 80, 20) == (80, 20))
}

