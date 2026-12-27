import Foundation
import Observation
import os

/// How long each step of a removal took, one line for each in the system log:
/// `/usr/bin/log show --last 1d --predicate 'category == "session-removal"'`. It names no path or task.
struct RemovalTimes {
    private static let log = Logger(subsystem: "com.cascade.app", category: "session-removal")
    private let clock = ContinuousClock()
    private let began: ContinuousClock.Instant
    private var last: ContinuousClock.Instant
    private var steps: [String] = []

    init() { began = clock.now; last = began }

    /// Ends the step that began at the last one's end; `within` is what the backend says it spent it on.
    mutating func step(_ name: String, within: String? = nil) {
        let now = clock.now
        steps.append("\(name) \(Self.ms(now - last)) ms" + (within.map { " (\($0))" } ?? ""))
        last = now
    }

    /// A step that has not ended by now is the one that failed.
    func line(_ what: String, finished: Bool) -> String {
        "\(what) \(finished ? "took" : "failed after") \(Self.ms(clock.now - began)) ms: \(steps.joined(separator: ", "))"
            + (finished ? "" : "; then \(Self.ms(clock.now - last)) ms in the step that failed")
    }

    func write(_ what: String, finished: Bool) {
        let line = line(what, finished: finished)
        Self.log.notice("\(line, privacy: .public)")
    }

    private static func ms(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }
}

struct SessionRemovalPlan: Sendable {
    let record: WorkspaceSession
    let sessions: [WorkspaceSession]
    let removesWorktree: Bool
    let holders: [String]
    /// The chats started in the pane of a session on the folder, as another Mac counted them for
    /// its own session; nil for this Mac's, which the app counts (`paneChats`).
    var paneChats: Int? = nil
    /// The sessions another Mac's plan names, as it named them: removed as confirmed, even when
    /// this Mac's list of them is behind.
    var remoteIDs: [String]? = nil
    var pairKeys: Set<String> {
        Set(sessions.flatMap { [$0.id, "build:\($0.url)"] })
    }
    static func path(_ value: String) -> String { URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath().path }
}

protocol SessionRemoving: Sendable {
    func prepare(record: WorkspaceSession, projects: [Project], sessions: [WorkspaceSession]) async throws -> SessionRemovalPlan
    func remove(_ plan: SessionRemovalPlan) async throws
}

struct SessionRemovalService: SessionRemoving {
    let api: APIClient
    let stopTerminals: @Sendable (Set<String>) async throws -> Void

    func prepare(record: WorkspaceSession, projects: [Project], sessions: [WorkspaceSession]) async throws -> SessionRemovalPlan {
        struct Worktree: Decodable, Sendable { let path: String }
        struct Holder: Decodable, Sendable { let command: String; let pid: Int }
        struct Holders: Decodable, Sendable { let holders: [Holder] }
        var times = RemovalTimes(), finished = false
        defer { times.write("Before the dialog", finished: finished) }
        let hasProject = projects.contains { $0.id == record.projectId }
        let trees: [Worktree] = hasProject
            ? try await api.get(APIClient.query(Routes.WORKTREES, ["path": record.workspace])) : []
        times.step("list worktrees")
        let linked = trees.contains { SessionRemovalPlan.path($0.path) == SessionRemovalPlan.path(record.worktree) }
        let affected = linked ? sessions.filter { SessionRemovalPlan.path($0.worktree) == SessionRemovalPlan.path(record.worktree) } : [record]
        let holders: Holders = linked
            ? try await api.get(APIClient.query(Routes.WORKTREE_HOLDERS, ["path": record.worktree])) : Holders(holders: [])
        times.step("open files")
        finished = true
        return .init(record: record, sessions: affected, removesWorktree: linked,
                     holders: holders.holders.map { "\($0.command) (PID \($0.pid))" })
    }

    func remove(_ plan: SessionRemovalPlan) async throws {
        struct Removed: Decodable, Sendable { let took: String? }
        var times = RemovalTimes(), finished = false
        defer { times.write("Removal", finished: finished) }
        // A new session may have attached to this checkout while confirmation was
        // open. Require a fresh preview so it is never stopped without disclosure.
        let current: [WorkspaceSession] = try await api.get(Routes.TASKS)
        if plan.removesWorktree {
            let related = current.filter { SessionRemovalPlan.path($0.worktree) == SessionRemovalPlan.path(plan.record.worktree) }
            guard Set(related.map(\.id)) == Set(plan.sessions.map(\.id)) else {
                throw BackendError.operation(String(localized: "Tasks using this worktree changed. Close this dialog and review removal again."))
            }
        }
        times.step("check tasks")
        try await stopTerminals(plan.pairKeys)
        times.step("stop terminals")
        if plan.removesWorktree {
            struct Payload: Encodable, Sendable { let path: String; let worktree: String; let force: Bool }
            // Always forced, as the web app was: a dirty, locked or stale worktree must never
            // leave the session half-removed. The sheet says so before it gets here.
            let removed: Removed = try await api.request(Routes.WORKTREE_REMOVE, method: "POST", body:
                Payload(path: plan.record.workspace, worktree: plan.record.worktree, force: true))
            times.step("worktree", within: removed.took)
        }
        for session in plan.sessions {
            let removed: Removed = try await api.request(APIClient.query(Routes.TASKS, ["id": session.id]),
                                                         method: "DELETE", body: [String: String]())
            times.step("session", within: removed.took)
        }
        finished = true
    }
}

/// Removing a paired Mac's session: that Mac's app prepares the plan as its own Remove does
/// (`removal`), and removes it as planned (`remove`), refusing when the sessions on the folder
/// changed meanwhile. The confirmation shown here is the one shown there.
struct RemoteSessionRemoval: SessionRemoving {
    let perform: @Sendable (RemoteCommand) async throws -> JSONValue

    func prepare(record: WorkspaceSession, projects: [Project], sessions: [WorkspaceSession]) async throws -> SessionRemovalPlan {
        let plan = try await perform(RemoteCommand(op: "removal", task: record.id))
        let ids = plan["sessions"]?.array?.compactMap(\.string) ?? [record.id]
        let listed = sessions.filter { ids.contains($0.id) }
        return .init(record: record, sessions: listed.isEmpty ? [record] : listed,
                     removesWorktree: plan["removesWorktree"]?.bool == true,
                     holders: plan["holders"]?.array?.compactMap(\.string) ?? [],
                     paneChats: plan["paneChats"]?.number.map { Int($0) } ?? 0, remoteIDs: ids)
    }

    func remove(_ plan: SessionRemovalPlan) async throws {
        _ = try await perform(RemoteCommand(op: "remove", task: plan.record.id,
                                            args: ["sessions": .array((plan.remoteIDs ?? plan.sessions.map(\.id)).map { .string($0) })]))
    }
}

@MainActor @Observable final class SessionRemovalViewModel {
    enum Action { case removed([WorkspaceSession]) }
    @ObservationIgnored var onAction: (Action) -> Void = { _ in }
    private(set) var plan: SessionRemovalPlan?
    private(set) var loading = true
    private(set) var removing = false
    private(set) var completed = false
    private(set) var retired = false
    private(set) var error: String?
    /// The chats started in the pane of a session on this worktree, which the backend deletes with
    /// the last session there. Set by the app, from its chat list.
    var paneChats = 0
    private var service: (any SessionRemoving)?
    private var loadGeneration = UUID()
    private var preparing = false
    private let record: WorkspaceSession
    private let projects: [Project]
    private let sessions: [WorkspaceSession]
    private let didRemove: ([WorkspaceSession]) async -> Void
    private let finished: () -> Void
    init(service: any SessionRemoving, record: WorkspaceSession, projects: [Project], sessions: [WorkspaceSession],
         didRemove: @escaping ([WorkspaceSession]) async -> Void, finished: @escaping () -> Void) {
        self.service = service; self.record = record; self.projects = projects; self.sessions = sessions; self.didRemove = didRemove
        self.finished = finished
    }
    var canRemove: Bool { !retired && !completed && !loading && !removing && plan != nil }
    /// The words the system confirmation shows. Plain: what stops, what is deleted, what survives.
    var promptTitle: String { plan?.removesWorktree == true ? String(localized: "Remove this task?") : String(localized: "Forget this task?") }
    var confirmLabel: String { plan?.removesWorktree == true ? String(localized: "Remove Task") : String(localized: "Forget Task") }
    var promptMessage: String {
        guard let plan else { return "" }
        var lines = [plan.record.worktree]
        if plan.removesWorktree {
            lines.append(String(localized: "The terminal stops and this folder is deleted, and anything not committed here is lost. Its local branch is deleted if Cascade made it and it is merged; any other branch is kept."))
            if plan.sessions.count > 1 {
                let names = plan.sessions.map { $0.title.isEmpty ? $0.label : $0.title }
                lines.append(String(localized: "\(plan.sessions.count) tasks use this folder, so all of them go: \(names.joined(separator: ", "))."))
            }
            if !plan.holders.isEmpty {
                lines.append(String(localized: "Still open in \(plan.holders.joined(separator: ", ")). Xcode is asked to close it."))
            }
        } else {
            lines.append(String(localized: "No project here owns this folder. The terminal stops and Cascade forgets the task — the folder itself stays."))
        }
        // The backend deletes them with the last task on the folder: all of a removed worktree's go,
        // and a forgotten task's only when no other works there.
        let last = plan.removesWorktree
            || !sessions.contains { $0.id != plan.record.id && SessionRemovalPlan.path($0.worktree) == SessionRemovalPlan.path(plan.record.worktree) }
        let paneChats = plan.paneChats ?? self.paneChats
        if paneChats > 0, last {
            lines.append(paneChats == 1 ? String(localized: "The chat started in its pane is deleted too.")
                         : String(localized: "The \(paneChats) chats started in its pane are deleted too."))
        }
        return lines.joined(separator: "\n\n")
    }
    func retire() {
        retired = true; service = nil; onAction = { _ in }
        loadGeneration = UUID(); loading = false; plan = nil
    }
    func load() async {
        guard !retired, !completed, !preparing, !removing, !Task.isCancelled, let service else { return }
        let generation = UUID(); loadGeneration = generation
        preparing = true; loading = true; error = nil; plan = nil
        defer { preparing = false; if loadGeneration == generation { loading = false } }
        do {
            let plan = try await service.prepare(record: record, projects: projects, sessions: sessions)
            guard !retired, loadGeneration == generation, !Task.isCancelled else { return }
            self.plan = plan
        } catch { if !retired && loadGeneration == generation && !Task.isCancelled { self.error = error.localizedDescription } }
    }
    func remove() async {
        guard canRemove, !Task.isCancelled, let plan, let service else { return }
        removing = true; error = nil
        // Once removal starts, retain cleanup even if its presentation is retired.
        let action = onAction
        defer { removing = false; finished() }
        do {
            try await service.remove(plan)
            await didRemove(plan.sessions)
            completed = true
            let shouldComplete = !retired
            retire()
            if shouldComplete { action(.removed(plan.sessions)) }
        } catch { if !retired { self.error = error.localizedDescription } }
    }
}
