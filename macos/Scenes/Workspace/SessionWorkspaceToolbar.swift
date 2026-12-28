import AppKit

/// The toolbar of a workspace, a session's or the scratch terminal's: the IDE icon and title, or
/// the build title, whose menu has the IDE, Run and the run destination, flat at the leading edge; Terminal / Chat at the trailing edge, and
/// nothing in the middle: the agent shows its model and context itself. Beside a terminal the
/// pane's own section is New Tab, Maximize Panel and the pane's toggle in one capsule, at the window's
/// edge; the pane draws its tabs itself, under the toolbar (`SessionWorkspacePane`). Maximized, the screen's
/// items go with its folded column.
@MainActor struct SessionWorkspaceToolbar {
    let context: WorkspaceContext
    let model: SessionWorkspaceViewModel

    var toolbar: WindowToolbar {
        var toolbar = WindowToolbar(leading: leading)
        // Only a session that runs an agent has a conversation to show; a shell has none.
        if model.canShowChat, model.agentDriver != nil {
            toolbar.trailing = [.agentMode(showsChat: model.showsChat) { model.setChatShown($0) }]
        }
        if model.showsTerminal {
            // The pane draws its tabs in its own title-bar zone (`SessionWorkspacePane`), so the
            // toolbar's items keep pace with the divider as it slides. New Tab, Maximize Panel and the
            // pane's toggle share one capsule at the window's edge.
            let shown = model.showsInspector
            var toggle = WindowToolbarItem.button(
                "pane-visibility", label: shown ? String(localized: "Hide Context Pane") : String(localized: "Show Context Pane"),
                symbol: "sidebar.right",
                help: shown ? String(localized: "Hide Context Pane") : String(localized: "Show Context Pane")) { _ in
                    model.setContextPresented(!model.showsInspector)
                }
            toggle.enabled = model.canToggleContext
            if shown {
                // What the strip can open, dropped from the "+"; with nothing listed, or no click to
                // drop it under, it is New Tab itself.
                var newTab = WindowToolbarItem.button(
                    "pane-new-tab", label: String(localized: "New Tab"), symbol: "plus",
                    help: String(localized: "Open a tab in this panel")) { item in
                        let choices = model.newTabItems()
                        if choices.isEmpty || !ToolbarMenu.drop(choices, from: item) { model.newTab() }
                    }
                newTab.enabled = model.canOpenTab
                // Folds the screen's column so the pane takes its room, and gives it back.
                let maximized = model.paneMaximized
                let title = maximized ? String(localized: "Restore Panel Size") : String(localized: "Maximize Panel")
                var maximize = WindowToolbarItem.button(
                    "pane-maximize", label: title,
                    symbol: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    help: title) { _ in model.toggleMaximizedPane() }
                maximize.joinsPrevious = true
                toggle.joinsPrevious = true
                toolbar.pane = [newTab, maximize, toggle]
            } else {
                toolbar.pane = [toggle]
            }
            // Maximized, the screen's column is folded away, and its items with it.
            if model.paneMaximized { toolbar.leading = []; toolbar.trailing = [] }
        }
        return toolbar
    }

    /// Keyed to the context: another workspace's title is a view of its own.
    private var leading: [WindowToolbarItem] {
        if model.showsBuildActions {
            return [WindowToolbarItem("build-title", style: .title, key: context.id, priority: .high) { [model] in SessionWorkspaceBuildTitle(model: model) }]
        }
        let project = model.projectName, title = model.title, icon = icon
        return [WindowToolbarItem("title", style: .title, key: context.id, priority: .high) { PageTitle() } update: { page in
            page.project = project
            page.title = title
            page.icon = icon
        }]
    }

    /// The project's IDE icon ahead of the session title, which opens the worktree in that editor; a page's own beside a terminal of no session.
    private var icon: PageTitle.Icon? {
        if model.session != nil {
            guard let help = model.editorLabel else { return nil }
            return .init(image: EditorIcon.image(model.editorID, side: 18), help: help, enabled: model.canOpenExternal) { [model] in model.openEditor() }
        }
        guard let url = model.activePageURL else { return nil }
        let image = FaviconStore.shared.image(forURL: url)
        return .init(image: image ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil), symbol: image == nil)
    }
}
