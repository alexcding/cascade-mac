import SwiftUI

/// The toolbar of a workspace, a session's or the scratch terminal's: the IDE icon and title, or
/// Run with the run destination and the build title, flat at the leading edge; Terminal / Chat at the trailing edge, and
/// nothing in the middle: the agent shows its model and context itself. Beside a terminal the
/// pane's own section is Maximize Panel and the pane's toggle in one capsule, at the window's edge;
/// the pane draws its tabs itself, under the toolbar (`SessionWorkspacePane`). Maximized, the screen's
/// items go with its folded column.
@MainActor struct SessionWorkspaceToolbar {
    let context: WorkspaceContext
    let model: SessionWorkspaceViewModel

    var toolbar: WindowToolbar {
        var toolbar = WindowToolbar(leading: leading)
        // Only a session that runs an agent has a conversation to show; a shell has none.
        if model.canShowChat, model.agentDriver != nil {
            toolbar.trailing = [.picker("agent-mode", label: String(localized: "Terminal / Chat"), choices: [
                .init(title: String(localized: "Terminal"), symbol: "terminal"),
                .init(title: String(localized: "Chat"), symbol: "bubble.left.and.bubble.right"),
            ], selected: model.showsChat ? 1 : 0) { model.setChatShown($0 == 1) }]
        }
        if model.showsTerminal {
            // The pane draws its tabs in its own title-bar zone (`SessionWorkspacePane`), so the
            // toolbar's items keep pace with the divider as it slides. Maximize Panel, as Raycast Agents' panel has.
            let maximized = model.paneMaximized
            var maximize = WindowToolbarItem.button(
                "maximize-pane", label: maximized ? String(localized: "Restore Panel Size") : String(localized: "Maximize Panel"),
                symbol: maximized ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                help: maximized ? String(localized: "Restore Panel Size") : String(localized: "Maximize Panel")) { _ in model.toggleMaximizedPane() }
            maximize.enabled = model.showsInspector
            // The pane's toggle, in one capsule with Maximize as Raycast's two are: our own button, since
            // the system's inspector toggle never shares a capsule.
            let shown = model.showsInspector
            var toggle = WindowToolbarItem.button(
                "pane-visibility", label: shown ? String(localized: "Hide Context Pane") : String(localized: "Show Context Pane"),
                symbol: "sidebar.right",
                help: shown ? String(localized: "Hide Context Pane") : String(localized: "Show Context Pane")) { _ in
                    model.setContextPresented(!model.showsInspector)
                }
            toggle.enabled = model.canToggleContext
            toggle.joinsPrevious = true
            // Maximize only with a pane to maximize: shut, the toggle stands alone.
            toolbar.pane = shown ? [maximize, toggle] : [toggle]
            // Maximized, the screen's column is folded away, and its items with it.
            if model.paneMaximized { toolbar.leading = []; toolbar.trailing = [] }
        }
        return toolbar
    }

    private var leading: [WindowToolbarItem] {
        if model.showsBuildActions {
            return [
                item("run") { SessionWorkspaceRunButton(model: model) },
                item("build-title", style: .plain, priority: .high) { SessionWorkspaceBuildTitle(model: model) },
            ]
        }
        return [item("title", style: .plain, priority: .high) {
            PageTitle(title: model.title, font: .headline) {
                if model.session != nil {
                    SessionWorkspaceEditorButton(model: model)
                } else if let url = model.activePageURL {
                    FaviconImage(url: url, size: 18)
                }
            }
        }]
    }

    /// An item whose content belongs to this workspace. Another workspace's toolbar can have the
    /// same items, and AppKit keeps an item across the switch: keyed to the context, the content is
    /// a new view for the new workspace, and the last one's leaves — releasing its field and its
    /// suggestions — rather than carrying on with the next workspace's models.
    private func item<Content: View>(_ id: String, style: WindowToolbarItem.Style = .glass,
                                     priority: NSToolbarItem.VisibilityPriority = .standard,
                                     @ViewBuilder content: () -> Content) -> WindowToolbarItem {
        WindowToolbarItem(id, style: style, priority: priority) { content().id(context.id) }
    }
}
