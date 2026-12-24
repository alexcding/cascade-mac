import Foundation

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

@MainActor struct UserDefaultsSidebarSelectionStore: SidebarSelectionPersisting {
    let preferences: UserDefaults
    init(preferences: UserDefaults = .standard) { self.preferences = preferences }
    func load() -> SidebarDestination? {
        guard let data = preferences.data(forKey: "sidebar.selection") else { return nil }
        return try? JSONDecoder().decode(SidebarDestination.self, from: data)
    }
    func save(_ destination: SidebarDestination) {
        if let data = try? JSONEncoder().encode(destination) { preferences.set(data, forKey: "sidebar.selection") }
    }
}

/// The order the user dragged the sidebar's projects and sessions into. It is how this window
/// is arranged, not a fact about the projects, so it lives with the app and the backend never
/// hears of it. Ids the lists do not know yet — a new project, a new session — come last.
struct SidebarOrder: Equatable {
    var projects: [String] = []
    var sessions: [String] = []
    /// The headings closed with a click (Tasks, Sessions, a paired Mac's), by heading id:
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
    /// Without the picks of Macs no longer paired, and of projects a Mac no longer has; `projects` are those
    /// read of each Mac, nil for one not read yet.
    func pruned(paired: Set<String>, projects: (String) -> Set<String>?) -> Self {
        var next = self
        for (peer, only) in remoteOnly {
            let known = paired.contains(peer) ? projects(peer).map { only.intersection($0.union([SidebarEntry.chatsID])) } ?? only : []
            next.remoteOnly[peer] = known.isEmpty ? nil : known
        }
        return next
    }

    /// Without a deleted project, so its place is not kept for good.
    func removing(project id: String) -> Self {
        var next = self
        if next.list.only?.contains(id) == true { next.list = next.list.toggling(id) }
        next.projects.removeAll { $0 == id }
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
              hiddenSections: Set(preferences.stringArray(forKey: "sidebar.hiddenSections") ?? []),
              list: preferences.data(forKey: "sidebar.list").flatMap { try? JSONDecoder().decode(SidebarListOptions.self, from: $0) } ?? .init(),
              remoteOnly: (preferences.dictionary(forKey: "sidebar.remoteOnly") as? [String: [String]] ?? [:]).mapValues(Set.init))
    }
    func save(_ order: SidebarOrder) {
        preferences.set(order.projects, forKey: "sidebar.projectOrder")
        preferences.set(order.sessions, forKey: "sidebar.sessionOrder")
        preferences.set(order.hiddenSections.sorted(), forKey: "sidebar.hiddenSections")
        if let list = try? JSONEncoder().encode(order.list) { preferences.set(list, forKey: "sidebar.list") }
        preferences.set(order.remoteOnly.mapValues { $0.sorted() }, forKey: "sidebar.remoteOnly")
    }
}
