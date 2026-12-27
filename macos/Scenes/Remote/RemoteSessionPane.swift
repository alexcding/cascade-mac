import SwiftUI

/// The context pane of a paired Mac's session, in the window's inspector column as a session's own is
/// (`SessionWorkspacePane`): that Mac's tabs in the strip, and the picked one's live picture under it.
/// The tabs are that Mac's: they are opened, closed and ordered there, and picked here.
struct RemoteSessionPane: View {
    let model: RemoteTerminalModel
    /// No tab here is typed into; the strip's tabs ask for a field all the same.
    @FocusState private var editing: Bool

    /// What the pane's toggle, alone in the toolbar's section, takes of the strip's end, and a gap before it
    /// (measured as `SessionWorkspacePane.toggleInset` is).
    private static let toggleInset: CGFloat = 45 + 8

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                strip(height: proxy.safeAreaInsets.top)
                // Only while the pane is open: that Mac's panel is this viewer's for as long as it is watched.
                if model.showsPane, let read = model.browserRead {
                    RemoteBrowserView(task: model.sessionID, model: model.browser, read: read)
                        .onAppear { model.checkTab() }
                        .overlay(alignment: .bottomTrailing) {
                            if model.browser.viewOnly {
                                Text("View only").font(.caption).foregroundStyle(.secondary)
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .background(.regularMaterial, in: Capsule()).padding(10)
                                    .allowsHitTesting(false)
                            }
                        }
                } else {
                    Color.clear
                }
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .accessibilityIdentifier("remote-session-pane")
    }

    private func strip(height: CGFloat) -> some View {
        let tabs = model.tabs, active = model.browser.tab
        return CompactTabBar(newTabTitle: "", newTabHelp: "", newTab: {},
                             // With no tab there is no strip, only its room.
                             showsNewTab: !tabs.isEmpty, newTabInToolbar: true,
                             placement: .titleBar(height: height, trailingInset: Self.toggleInset)) {
            EmptyView()
        } pill: { available in
            CompactTabPill(ids: tabs.map(\.id), activeID: active, available: available,
                           maxTabWidth: CompactTabMetrics.maxStripTabWidth,
                           select: model.browser.select, move: { _, _ in }, canMove: { _ in false },
                           scope: model.sessionID) { id, iconOnly in
                if let tab = tabs.first(where: { $0.id == id }) {
                    CompactToolTab(title: tab.title, symbol: tab.symbol, active: id == active, iconOnly: iconOnly,
                                   closable: false, editing: $editing, select: { model.browser.select(id) }, close: {})
                }
            }
        } trailing: {
            EmptyView()
        } suggestions: {
            EmptyView()
        }
        .environment(\.compactTabStyle, .track)
    }
}
