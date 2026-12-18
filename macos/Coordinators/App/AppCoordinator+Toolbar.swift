import SwiftUI

extension AppCoordinator {
    /// The main window's toolbar: the shown deck workspace's, or else the root destination's. Read
    /// under observation by `MainToolbarController`, so whatever it reads redraws the toolbar.
    var windowToolbar: WindowToolbar {
        var toolbar = shownDeckWorkspace.map { SessionWorkspaceToolbar(context: $0.context, model: $0.model).toolbar }
            ?? root.windowToolbar
        // At the sidebar's trailing edge on every screen, while the sidebar is open.
        // It goes the way ⌘N does, and is dimmed when ⌘N is.
        if let model = rootModel, !sidebarCollapsed {
            var newTask = WindowToolbarItem.button("new-task", label: String(localized: "New Task"), symbol: "square.and.pencil",
                                                    help: String(localized: "New Task"), priority: .high) { [weak model] _ in
                model?.newSession()
            }
            newTask.enabled = model.canCreateSession
            // Search before it, in one capsule, as Raycast Agents' Search Threads and New Thread are.
            let search = WindowToolbarItem.button("search-threads", label: String(localized: "Search"), symbol: "magnifyingglass",
                                                   help: String(localized: "Search Sessions and Chats"), priority: .high) { [weak model] _ in
                model?.searchThreads()
            }
            newTask.joinsPrevious = true
            toolbar.sidebar = [search, newTask]
        }
        return toolbar
    }

    /// The deck workspace whose context pane the window shows as its inspector column, if any.
    var inspectorWorkspace: SessionWorkspaceCoordinator? {
        shownDeckWorkspace.flatMap { $0.model.showsInspector ? $0 : nil }
    }
}
