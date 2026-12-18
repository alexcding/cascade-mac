import Foundation
import Observation
import Testing

@MainActor @Observable private final class RootRuntimeFixture: RootCoordinating, WorkspaceCoordinating {
    var state = RootState()
    var commands: [ShellCommand] = []
    var pins: [String] = []
    var selections: [SidebarDestination] = []
    var terminals = 0
    var reconnects = 0
    var removalRequests: [String] = []
    var renames: [String] = []
    var focuses: [String] = []
    weak var coordinator: AppCoordinator?
    func rootState() -> RootState { state }
    var suggestions: [String] = []
    func suggestSessionName(_ id: String) async throws -> String {
        suggestions.append(id)
        guard id != "remote-session:peer:s" else { throw SessionNameUnavailable() }
        return "Checkout fix"
    }
    func workspaceState(in context: WorkspaceContext) -> SessionWorkspaceState { SessionWorkspaceState() }
    /// Stands in for `AppViewModel.showSelectedContext`: activates the viewer context for the selection.
    var onActivate: (SidebarDestination) -> Void = { _ in }
    func activateRootDestination() {
        if let coordinator { state.selection = coordinator.selection; selections.append(coordinator.selection) }
        if let coordinator { onActivate(coordinator.selection) }
    }
    func ownsWorkspace(_ context: WorkspaceContext) -> Bool { true }
    func performWorkspaceOperation(_ operation: WorkspaceOperation, in context: WorkspaceContext) {}
    func makeWorkspaceBuild(in context: WorkspaceContext) -> BuildWorkspaceViewModel? { nil }
    func makeWorkspaceRemoval(in context: WorkspaceContext) -> SessionRemovalViewModel? { nil }
    func restartWorkspaceSession(_ id: String, in context: WorkspaceContext) {}
    func performRootCommand(_ command: ShellCommand) { commands.append(command) }
    func reconnect() async { reconnects += 1 }
    func togglePin(_ id: String) { pins.append(id) }
    func renameSession(_ id: String, to name: String) { renames.append("\(id)=\(name)") }
    func focusSession(_ id: String) { focuses.append(id) }
    func openTerminal() { terminals += 1 }
    func makeSessionRemoval(_ id: String) -> SessionRemovalViewModel? {
        removalRequests.append(id)
        guard let session = state.sessions.first(where: { $0.id == id }) else { return nil }
        return SessionRemovalViewModel(service: InertRemovalService(), record: session, projects: state.projects,
                                       sessions: state.sessions, didRemove: { _ in }, finished: {})
    }
}

private struct InertRemovalService: SessionRemoving {
    func prepare(record: WorkspaceSession, projects: [Project], sessions: [WorkspaceSession]) async throws -> SessionRemovalPlan {
        .init(record: record, sessions: [record], removesWorktree: false, holders: [])
    }
    func remove(_ plan: SessionRemovalPlan) async throws {}
}

@MainActor private final class RecordingRootFactory: RootFeatureFactory {
    var creations = 0
    func root(service: any RootServing, shell: ShellStore, viewer: ViewerStore) -> RootViewModel {
        creations += 1
        return RootViewModel(service: service, shell: shell, viewer: viewer)
    }
}

@MainActor @Test func rootActionsReachCoordinatorAndObsoleteRootCannotNavigate() async throws {
    let preferences = try #require(UserDefaults(suiteName: "CascadeRootTests-\(UUID().uuidString)"))
    let shell = ShellStore(preferences: preferences), viewer = ViewerStore(), factory = RecordingRootFactory()
    let store = TransientSidebarSelectionStore(.terminal)
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }), selectionStore: store)
    let runtime = RootRuntimeFixture(); runtime.coordinator = coordinator
    let model = coordinator.makeRoot(factory: factory, runtime: runtime, shell: shell, viewer: viewer)
    #expect(coordinator.selection == .terminal && factory.creations == 1)
    model.newSession(); model.refresh()
    #expect(runtime.commands.isEmpty)
    runtime.state.canCreateProject = true; runtime.state.canCreateSession = true; runtime.state.canRefresh = true
    model.newSession(); model.refresh()
    #expect(runtime.commands == [.newSession, .refresh])
    model.select(.session("session"))
    #expect(coordinator.selection == .session("session") && store.load() == .session("session"))
    #expect(runtime.selections == [.session("session")])
    model.togglePin("session"); model.openTerminal(); model.reconnect()
    await Task.yield()
    #expect(runtime.pins == ["session"] && runtime.terminals == 1 && runtime.reconnects == 1)
    let replacement = coordinator.makeRoot(factory: factory, runtime: runtime, shell: shell, viewer: viewer)
    model.select(.overview)
    #expect(coordinator.selection == .session("session") && factory.creations == 2)
    replacement.select(.terminal)
    #expect(coordinator.selection == .terminal && store.load() == .terminal)
}

@MainActor @Test func rootIsTheActiveWorkspaceCoordinatorAndDeselectedContextsAreRetained() throws {
    let preferences = try #require(UserDefaults(suiteName: "CascadeRootTests-\(UUID().uuidString)"))
    let shell = ShellStore(preferences: preferences), viewer = ViewerStore(), factory = RecordingRootFactory()
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }),
                                     selectionStore: TransientSidebarSelectionStore(.session("first")))
    let runtime = RootRuntimeFixture(); runtime.coordinator = coordinator
    viewer.prepareContext = { [runtime] context in
        context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: runtime)
        if let model = context.workspaceViewModel { coordinator.bindWorkspace(model, context: context, runtime: runtime) }
    }
    runtime.onActivate = { destination in
        if case .session(let id) = destination { _ = viewer.select(id: "task:\(id)", url: "", title: id) } else { viewer.deactivate() }
    }
    func placeholder(_ id: String) -> Bool { if case .session(id, _) = coordinator.root { true } else { false } }
    func workspace(_ context: WorkspaceContext) -> Bool {
        coordinator.root == coordinator.workspaceCoordinator(for: context).map(Destination.sessionWorkspaceCoordinator)
    }
    let model = coordinator.makeRoot(factory: factory, runtime: runtime, shell: shell, viewer: viewer)
    // Selected before its context exists: the placeholder, until the viewer activates it.
    #expect(placeholder("first"))
    let first = viewer.select(id: "task:first", url: "", title: "First")
    let document = try #require(first.openFile("/tmp/Retained.swift"))
    #expect(workspace(first))
    model.select(.session("second"))
    let second = try #require(viewer.contexts["task:second"])
    #expect(workspace(second) && viewer.contexts.count == 2)
    // Away from every workspace: the selection's own destination, and nothing is dropped.
    model.select(.overview)
    #expect(coordinator.root == .unavailable(title: "Dashboard", message: "Connect to load the dashboard."))
    #expect(viewer.contexts["task:first"] === first && first.activeDocument === document && viewer.contexts["task:second"] === second)
    // Back: the same coordinator, not a new one.
    let retained = coordinator.workspaceCoordinator(for: first)
    model.select(.session("first"))
    #expect(workspace(first) && coordinator.workspaceCoordinator(for: first) === retained)
    viewer.deactivate()
    runtime.state.projects = [Project(id: "p", name: "Native Project", repo: "", color: nil, workspace: "/tmp")]
    runtime.state.selection = .project("p")
    #expect(model.title == "Native Project")
    runtime.state.sessions = [WorkspaceSession(id: "s", projectId: "p", workspace: "/tmp", worktree: "/tmp/worktree", title: "Title",
        branch: "feature", url: "", createdAt: nil, pinned: true)]
    runtime.state.selection = .session("s")
    runtime.state.pinnedIDs = ["s"]
    #expect(model.title == "worktree" && model.pinnedIDs == ["s"])
    #expect(model.session("s")?.id == "s")
    runtime.state.sessions = []
    #expect(model.session("s") == nil)
}

@MainActor @Test func sidebarSelectionPreservesExistingJSONFormatAndIgnoresCorruption() throws {
    let suite = "CascadeSelectionTests-\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let selection = SidebarDestination.session("https://example.test/a?q=one%20two")
    preferences.set(try JSONEncoder().encode(selection), forKey: "sidebar.selection")
    let storage = UserDefaultsSidebarSelectionStore(preferences: preferences)
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }), selectionStore: storage)
    #expect(coordinator.selection == selection)
    coordinator.navigate(to: .project("p"))
    #expect(storage.load() == .project("p"))
    preferences.set(Data("corrupt".utf8), forKey: "sidebar.selection")
    let restored = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }), selectionStore: storage)
    #expect(restored.selection == .overview)
}


/// A session row's right-click Remove Session asks with the same system confirmation the
/// workspace toolbar does, without the session having to be open. An unknown id asks nothing.
@MainActor @Test(.timeLimit(.minutes(1))) func sidebarRemoveSessionAsksForConfirmation() async throws {
    let preferences = try #require(UserDefaults(suiteName: "CascadeRootTests-\(UUID().uuidString)"))
    let shell = ShellStore(preferences: preferences), viewer = ViewerStore()
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }),
                                     selectionStore: TransientSidebarSelectionStore(.overview))
    let runtime = RootRuntimeFixture(); runtime.coordinator = coordinator
    runtime.state.sessions = [WorkspaceSession(id: "s", projectId: "p", workspace: "/tmp", worktree: "/tmp/worktree",
        title: "Title", branch: "feature", url: "", createdAt: nil, pinned: false)]
    let model = coordinator.makeRoot(factory: RecordingRootFactory(), runtime: runtime, shell: shell, viewer: viewer)
    model.removeSession("missing")
    #expect(runtime.removalRequests == ["missing"] && coordinator.removal == nil)
    model.removeSession("s")
    let request = try #require(coordinator.removal)
    #expect(runtime.removalRequests == ["missing", "s"])
    // Nothing is asked until the worktree has been checked, and nothing else may present meanwhile.
    #expect(request.phase == .preparing && !coordinator.canPresent)
    for _ in 0..<500 where coordinator.removal?.phase == .preparing { await Task.yield() }
    #expect(coordinator.removal?.phase == .confirming && coordinator.removal?.id == request.id)
    #expect(coordinator.removal?.model.promptTitle == "Forget this task?")
    // Modal: a second request while the dialog is up is refused.
    model.removeSession("s")
    #expect(coordinator.removal?.id == request.id && runtime.removalRequests == ["missing", "s"])
    coordinator.cancelRemoval(id: request.id)
    #expect(coordinator.removal == nil && coordinator.removalFailure == nil && coordinator.canPresent)
}

/// A session row's right-click Rename Session hands the typed name to the runtime as is;
/// trimming and "did it change" are the app model's.
@MainActor @Test func sidebarRenameSessionReachesTheRuntime() throws {
    let preferences = try #require(UserDefaults(suiteName: "CascadeRootTests-\(UUID().uuidString)"))
    let shell = ShellStore(preferences: preferences), viewer = ViewerStore()
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }),
                                     selectionStore: TransientSidebarSelectionStore(.overview))
    let runtime = RootRuntimeFixture(); runtime.coordinator = coordinator
    let model = coordinator.makeRoot(factory: RecordingRootFactory(), runtime: runtime, shell: shell, viewer: viewer)
    model.renameSession("s", to: "Checkout fix")
    model.renameSession("s", to: "")
    #expect(runtime.renames == ["s=Checkout fix", "s="])
}

/// The Rename prompt's Generate asks the runtime for a name and hands it back unsaved: a rename is
/// only ever what Rename sends.
@MainActor @Test func renamePromptGenerateAsksTheRuntimeAndSavesNothing() async throws {
    let preferences = try #require(UserDefaults(suiteName: "CascadeRootTests-\(UUID().uuidString)"))
    let shell = ShellStore(preferences: preferences), viewer = ViewerStore()
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }),
                                     selectionStore: TransientSidebarSelectionStore(.overview))
    let runtime = RootRuntimeFixture(); runtime.coordinator = coordinator
    let model = coordinator.makeRoot(factory: RecordingRootFactory(), runtime: runtime, shell: shell, viewer: viewer)
    #expect(try await model.suggestSessionName("s") == "Checkout fix")
    await #expect(throws: SessionNameUnavailable.self) { try await model.suggestSessionName("remote-session:peer:s") }
    #expect(runtime.suggestions == ["s", "remote-session:peer:s"] && runtime.renames.isEmpty)
}

/// A session clicked in the sidebar asks the runtime to hand the keyboard to its agent.
@MainActor @Test func sidebarFocusSessionReachesTheRuntime() throws {
    let preferences = try #require(UserDefaults(suiteName: "CascadeRootTests-\(UUID().uuidString)"))
    let shell = ShellStore(preferences: preferences), viewer = ViewerStore()
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }),
                                     selectionStore: TransientSidebarSelectionStore(.overview))
    let runtime = RootRuntimeFixture(); runtime.coordinator = coordinator
    let model = coordinator.makeRoot(factory: RecordingRootFactory(), runtime: runtime, shell: shell, viewer: viewer)
    model.focusSession("s")
    #expect(runtime.focuses == ["s"])
}

/// A given name is what the sidebar, toolbar and window title show; without one, or with only
/// whitespace, the session is still shown by its worktree folder, never by its page title.
@Test func aSessionIsLabelledByItsGivenNameOrElseItsFolder() {
    var session = WorkspaceSession(id: "s", projectId: "p", workspace: "/tmp", worktree: "/tmp/feature-x",
        title: "Page title", branch: "feature", url: "", createdAt: nil, pinned: false)
    #expect(session.label == "feature-x")
    session.name = "  "
    #expect(session.label == "feature-x")
    session.name = "Checkout fix"
    #expect(session.label == "Checkout fix")
    #expect(session.worktree == "/tmp/feature-x" && session.title == "Page title")
}

/// Switching back to a session that is already open is what the sidebar does all day. It must
/// not write anything the workspace views read — each write redraws the whole workspace, its
/// toolbar and the menus — while a context the viewer really let go of is still pruned.
@MainActor @Test func reselectingAnOpenSessionWritesNothingItsViewsRead() async throws {
    let preferences = try #require(UserDefaults(suiteName: "CascadeRootTests-\(UUID().uuidString)"))
    let shell = ShellStore(preferences: preferences), viewer = ViewerStore()
    let coordinator = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil }),
                                     selectionStore: TransientSidebarSelectionStore(.overview))
    let runtime = RootRuntimeFixture(); runtime.coordinator = coordinator
    _ = coordinator.makeRoot(factory: RecordingRootFactory(), runtime: runtime, shell: shell, viewer: viewer)
    // The same wiring as AppViewModel: every context gets a workspace model bound to a coordinator.
    viewer.prepareContext = { [weak coordinator] context in
        context.configureWorkspace(factory: NativeWorkspaceFeatureFactory(), service: runtime)
        if let model = context.workspaceViewModel { coordinator?.bindWorkspace(model, context: context, runtime: runtime) }
    }
    let one = viewer.select(id: "task:one", url: "", title: "One")
    let two = viewer.select(id: "task:two", url: "", title: "Two")
    let bound = try #require(coordinator.workspaceCoordinator(for: one))
    #expect(coordinator.workspaceCoordinator(for: two) != nil && coordinator.workspaceCoordinators.count == 2)
    var again: WorkspaceContext?
    #expect(!invalidates({ _ = viewer.contexts; _ = one.pane; _ = coordinator.workspaceCoordinators },
                         by: { again = viewer.select(id: "task:one", url: "", title: "One") }))
    #expect(again === one && viewer.active === one && coordinator.workspaceCoordinator(for: one) === bound)
    // Letting a context go prunes its coordinator on the way out (contextRemoved -> refreshRoot).
    await viewer.remove(id: "task:two")
    #expect(coordinator.workspaceCoordinator(for: two) == nil && coordinator.workspaceCoordinators.count == 1)
}
