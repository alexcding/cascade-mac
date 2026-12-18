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
    /// The Pinned section's own order, sessions and projects together. Pinning appends and
    /// unpinning forgets, so a row that is unpinned and pinned again comes back last, not where it used to be.
    var pinned: [String] = []
    /// The projects pinned to the Pinned section. A session's pin is the backend's; a project's
    /// is how this window is arranged, like the order.
    var pinnedProjects: Set<String> = []
    /// The projects put away under Archived, out of Projects and Pinned until unarchived. Like a
    /// project's pin, it is how this window is arranged; the backend is not told.
    var archivedProjects: Set<String> = []
    /// Whether the Archived heading is open, listing its projects.
    var showsArchived = false
    /// The headings closed with a click (Pinned, Projects, Chats, a paired Mac's), by heading id:
    /// each hides its rows until opened again. Archived is `showsArchived`, closed until opened.
    var hiddenSections: Set<String> = []

    /// The Pinned order after `id` was pinned or unpinned, given the ids Pinned showed before. A
    /// project's pin is this order's too, so `project` also adds it to or takes it from `pinnedProjects`.
    func pinning(_ id: String, pinned isPinned: Bool, shown: [String], project: Bool = false) -> Self {
        var next = self
        next.pinned = shown.filter { $0 != id } + (isPinned ? [id] : [])
        if project { if isPinned { next.pinnedProjects.insert(id); next.archivedProjects.remove(id) } else { next.pinnedProjects.remove(id) } }
        return next
    }

    /// After project `id` was archived or unarchived. Archiving unpins it, so it leaves Pinned too.
    func archiving(_ id: String, archived: Bool) -> Self {
        var next = self
        if archived {
            next.archivedProjects.insert(id)
            next.pinnedProjects.remove(id)
            next.pinned.removeAll { $0 == id }
        } else {
            next.archivedProjects.remove(id)
        }
        return next
    }

    /// Without a deleted project, so its pin and place are not kept for good.
    func removing(project id: String) -> Self {
        var next = self
        next.pinnedProjects.remove(id)
        next.archivedProjects.remove(id)
        next.pinned.removeAll { $0 == id }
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
              pinned: preferences.stringArray(forKey: "sidebar.pinnedOrder") ?? [],
              pinnedProjects: Set(preferences.stringArray(forKey: "sidebar.pinnedProjects") ?? []),
              archivedProjects: Set(preferences.stringArray(forKey: "sidebar.archivedProjects") ?? []),
              showsArchived: preferences.bool(forKey: "sidebar.showsArchived"),
              hiddenSections: Set(preferences.stringArray(forKey: "sidebar.hiddenSections") ?? []))
    }
    func save(_ order: SidebarOrder) {
        preferences.set(order.projects, forKey: "sidebar.projectOrder")
        preferences.set(order.sessions, forKey: "sidebar.sessionOrder")
        preferences.set(order.pinned, forKey: "sidebar.pinnedOrder")
        preferences.set(order.pinnedProjects.sorted(), forKey: "sidebar.pinnedProjects")
        preferences.set(order.archivedProjects.sorted(), forKey: "sidebar.archivedProjects")
        preferences.set(order.showsArchived, forKey: "sidebar.showsArchived")
        preferences.set(order.hiddenSections.sorted(), forKey: "sidebar.hiddenSections")
    }
}
