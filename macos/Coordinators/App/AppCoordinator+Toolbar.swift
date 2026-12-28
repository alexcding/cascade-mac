import Foundation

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
            // Search in one capsule with the sidebar's toggle, New Task alone against the divider. Short of room,
            // Search goes to the toolbar's overflow before New Task.
            let search = WindowToolbarItem.button("search-threads", label: String(localized: "Search"), symbol: "magnifyingglass",
                                                   help: String(localized: "Search Sessions and Chats"), priority: .low) { [weak model] _ in
                model?.searchThreads()
            }
            toolbar.sidebarLeading = [search]
            toolbar.sidebar = [newTask]
        }
        return toolbar
    }

    /// The deck workspace whose context pane the window shows as its inspector column, if any.
    var inspectorWorkspace: SessionWorkspaceCoordinator? {
        shownDeckWorkspace.flatMap { $0.model.showsInspector ? $0 : nil }
    }

    /// The paired Mac's session on screen, when its tabs can be shown: the pane column is then its own.
    var shownRemoteSession: RemoteTerminalModel? {
        guard case .remoteTerminal(let model) = root, model.browserRead != nil else { return nil }
        return model
    }

    /// Whether the window's pane column is open.
    var showsPaneColumn: Bool { inspectorWorkspace != nil || shownRemoteSession?.showsPane == true }

    /// Whose pane the column is, to tell its opening from a switch to another's.
    var paneOwner: ObjectIdentifier? {
        shownDeckWorkspace.map(ObjectIdentifier.init) ?? shownRemoteSession.map(ObjectIdentifier.init)
    }
}
