import AppKit

@MainActor protocol SidebarSelectionPersisting {
    func load() -> SidebarDestination?
    func save(_ destination: SidebarDestination)
}

@MainActor final class TransientSidebarSelectionStore: SidebarSelectionPersisting {
    private var value: SidebarDestination?
    init(_ value: SidebarDestination? = nil) { self.value = value }
    func load() -> SidebarDestination? { value }
    func save(_ destination: SidebarDestination) { value = destination }
}

/// Written a moment after the last change, not in the way of the screen gone to: a write also calls everything in the app
/// that follows `UserDefaults`. What waits is written as the app quits.
@MainActor final class UserDefaultsSidebarSelectionStore: SidebarSelectionPersisting {
    static let pause: Duration = .milliseconds(500)
    let preferences: UserDefaults
    private var waiting: (destination: SidebarDestination, write: Task<Void, Never>)?
    private var quitting: (any NSObjectProtocol)?

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        quitting = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
    }
    isolated deinit {
        flush()
        quitting.map(NotificationCenter.default.removeObserver)
    }

    func load() -> SidebarDestination? {
        if let waiting { return waiting.destination }
        guard let data = preferences.data(forKey: "sidebar.selection") else { return nil }
        return try? JSONDecoder().decode(SidebarDestination.self, from: data)
    }
    func save(_ destination: SidebarDestination) {
        waiting?.write.cancel()
        waiting = (destination, Task { [weak self] in
            do { try await Task.sleep(for: Self.pause) } catch { return }
            self?.flush()
        })
    }
    func flush() {
        guard let destination = waiting?.destination else { return }
        waiting?.write.cancel()
        waiting = nil
        if let data = try? JSONEncoder().encode(destination) { preferences.set(data, forKey: "sidebar.selection") }
    }
}

/// The order the user dragged the sidebar's projects and sessions into. It is how this window
/// is arranged, not a fact about the projects, so it lives with the app and the backend never
/// hears of it. Ids the lists do not know yet — a new project, a new session — come last.
struct SidebarOrder: Equatable {
    var projects: [String] = []
    var sessions: [String] = []
    /// What is pinned, by row id (`SidebarEntry.pinKey`), in the Pinned section's own order: projects, sessions and
    /// chats together. Pinning appends and unpinning forgets, so one pinned again comes last, not where it used to be.
    /// A paired Mac's rows are pinned on this Mac only, and stand first in that Mac's section.
    var pinned: [String] = []
    /// The headings closed with a click (Pinned, Tasks, Sessions, a paired Mac's), by heading id:
    /// each hides its rows until opened again.
    var hiddenSections: Set<String> = []
    /// How Tasks lists them: grouped, sorted, filtered, in one line or two.
    var list = SidebarListOptions()
    /// The projects listed of each paired Mac, by its id, as `list.only` is for this one; none for all of them.
    var remoteOnly: [String: Set<String>] = [:]

    /// How a paired Mac's section is listed, or Tasks for nil: the same but for the projects picked.
    func list(on peer: String?) -> SidebarListOptions {
        guard let peer else { return list }
        return list.with { $0.only = remoteOnly[peer] }
    }
    mutating func setList(_ next: SidebarListOptions, on peer: String?) {
        guard let peer else { list = next; return }
        remoteOnly[peer] = next.only
        list = next.with { $0.only = list.only }
    }
    /// Whether anything may be missing from the sidebar, which the row shown never is.
    var leavesOut: Bool { list.leavesOut || !remoteOnly.isEmpty }
    /// Without the pins and picks of Macs no longer paired, and of projects a Mac no longer has; `projects` are those
    /// read of each Mac, nil for one not read yet.
    func pruned(paired: Set<String>, projects: (String) -> Set<String>?) -> Self {
        var next = self
        next.pinned.removeAll { key in
            guard key.hasPrefix("remote-") else { return false }
            let parts = key.split(separator: ":", maxSplits: 2)
            return parts.count < 2 || !paired.contains(String(parts[1]))
        }
        for (peer, only) in remoteOnly {
            let known = paired.contains(peer) ? projects(peer).map { only.intersection($0.union([SidebarEntry.chatsID])) } ?? only : []
            next.remoteOnly[peer] = known.isEmpty ? nil : known
        }
        return next
    }

    mutating func togglePin(_ key: String) {
        if pinned.contains(key) { unpin([key]) } else { pinned.append(key) }
    }
    mutating func unpin(_ keys: Set<String>) { pinned.removeAll(where: keys.contains) }
    /// Drops the pinned `key` before `before`, or last when nil.
    mutating func movePinned(_ key: String, before: String?) {
        guard key != before, let from = pinned.firstIndex(of: key) else { return }
        pinned.remove(at: from)
        pinned.insert(key, at: before.flatMap(pinned.firstIndex(of:)) ?? pinned.endIndex)
    }

    /// Without a deleted project, so its pin and place are not kept for good.
    func removing(project id: String) -> Self {
        var next = self
        if next.list.only?.contains(id) == true { next.list = next.list.toggling(id) }
        next.projects.removeAll { $0 == id }
        next.unpin(["project:\(id)"])
        return next
    }
}

@MainActor protocol SidebarOrderPersisting {
    func load() -> SidebarOrder
    func save(_ order: SidebarOrder)
}

@MainActor final class TransientSidebarOrderStore: SidebarOrderPersisting {
    private var value: SidebarOrder
    init(_ value: SidebarOrder = .init()) { self.value = value }
    func load() -> SidebarOrder { value }
    func save(_ order: SidebarOrder) { value = order }
}

@MainActor struct UserDefaultsSidebarOrderStore: SidebarOrderPersisting {
    let preferences: UserDefaults
    init(preferences: UserDefaults = .standard) { self.preferences = preferences }
    func load() -> SidebarOrder {
        .init(projects: preferences.stringArray(forKey: "sidebar.projectOrder") ?? [],
              sessions: preferences.stringArray(forKey: "sidebar.sessionOrder") ?? [],
              pinned: preferences.stringArray(forKey: "sidebar.pinned") ?? [],
              hiddenSections: Set(preferences.stringArray(forKey: "sidebar.hiddenSections") ?? []),
              list: preferences.data(forKey: "sidebar.list").flatMap { try? JSONDecoder().decode(SidebarListOptions.self, from: $0) } ?? .init(),
              remoteOnly: (preferences.dictionary(forKey: "sidebar.remoteOnly") as? [String: [String]] ?? [:]).mapValues(Set.init))
    }
    func save(_ order: SidebarOrder) {
        preferences.set(order.projects, forKey: "sidebar.projectOrder")
        preferences.set(order.sessions, forKey: "sidebar.sessionOrder")
        preferences.set(order.pinned, forKey: "sidebar.pinned")
        preferences.set(order.hiddenSections.sorted(), forKey: "sidebar.hiddenSections")
        if let list = try? JSONEncoder().encode(order.list) { preferences.set(list, forKey: "sidebar.list") }
        preferences.set(order.remoteOnly.mapValues { $0.sorted() }, forKey: "sidebar.remoteOnly")
    }
}
