import AppKit
import SwiftUI

// The chrome around the outline: a footer, below a divider, that is the Settings button, with voice control's
// switch at its end. New Task is a button in the toolbar at the sidebar's trailing edge
// (`AppCoordinator.windowToolbar`). New Project is File → New Project and New Task's project picker.
// The outline starts at the top of the column: Dashboard and Automation in a list of their own that
// stays put, and everything after them in one that scrolls.
struct SidebarView: View {
    let viewModel: RootViewModel
    /// The list under the fixed rows is scrolled away from its top: a divider then sets them apart.
    @State private var scrolled = false
    @State private var voiceCard = VoiceCardState()

    /// The rows that stay at the top while the rest scrolls.
    static let fixedIDs: Set<String> = ["overview", "pull-requests", "automation"]

    var body: some View {
        let entries = viewModel.entries
        let top = Array(entries.prefix { Self.fixedIDs.contains($0.id) })
        VStack(spacing: 0) {
            CocoaSidebar(entries: top, selection: viewModel.sidebarSelection,
                         onSelect: viewModel.select, fixed: true)
                .fixedSize(horizontal: false, vertical: true)
            // A hairline, edge to edge, only while rows pass under the fixed ones.
            Rectangle()
                .fill(Color(nsColor: SidebarPalette.scrollEdge))
                .frame(height: 1)
                .opacity(scrolled ? 1 : 0)
                .animation(.easeOut(duration: 0.15), value: scrolled)
            CocoaSidebar(entries: Array(entries.dropFirst(top.count)), selection: viewModel.sidebarSelection,
                         list: viewModel.list, listProjects: viewModel.listProjects, remoteLists: viewModel.remoteLists, onList: viewModel.setList(_:on:),
                         forkableIDs: viewModel.forkableIDs, previews: viewModel.previews,
                         sessionShortcuts: viewModel.sessionShortcuts,
                         keepsSessionShortcuts: viewModel.voice?.listens ?? false,
                         onSelect: viewModel.select,
                         onToggleSection: viewModel.toggleSection, onNewProject: viewModel.newProject(on:), onNewChat: viewModel.newChat,
                         onNewTask: viewModel.newTask(in:),
                         onNewRemoteTask: viewModel.newRemoteTask,
                         onMoveProject: viewModel.moveProject, onMoveSession: viewModel.moveSession,
                         onRemoveSession: viewModel.removeSession,
                         onRenameSession: viewModel.renameSession, onSuggestSessionName: viewModel.suggestSessionName,
                         onForkSession: viewModel.forkSession,
                         onContinueSession: viewModel.continueSession,
                         onReattachSession: viewModel.reattachSession,
                         onFocusSession: viewModel.focusSession,
                         gitClientLabel: viewModel.gitClientLabel, onOpenGitClient: viewModel.openGitClient,
                         onRenameChat: viewModel.renameChat(_:to:),
                         onDeleteChat: viewModel.deleteChat(_:),
                         onScrolled: { scrolled = $0 })

            HStack(spacing: 0) {
                SettingsFooterButton(action: viewModel.openSettings)
                if let voice = viewModel.voice { VoiceFooterButton(voice: voice, card: voiceCard) }
            }
        }
        .voiceCard(viewModel.voice, voiceCard)
    }
}

/// The footer, under the list with no rule between: the whole area is Settings, its gear and its name. No hover or
/// focus effect, as the microphone beside it has none.
private struct SettingsFooterButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // In the fixed rows' columns and sizes: the gear under their icons, the name under theirs.
            HStack(spacing: SidebarMetrics.iconGap + 2) {
                Image(systemName: "gearshape").frame(width: SidebarMetrics.iconSlot)
                Text("Settings")
            }
                .font(.system(size: SidebarMetrics.nameSize))
                .foregroundStyle(Color(nsColor: SidebarPalette.text2))
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 30)
                // The whole footer takes the click, edge to edge.
                .padding(.leading, 18).padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .focusEffectDisabled()
        .help("Settings")
    }
}
