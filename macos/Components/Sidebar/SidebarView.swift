import AppKit
import SwiftUI

// The chrome around the outline: a footer with the account menu and voice control’s
// switch at its end. New Task is a button in the toolbar at the sidebar's trailing edge
// (`AppCoordinator.windowToolbar`). New Project is File → New Project and New Task's project picker.
// The outline starts at the top of the column: Dashboard and Automation in a list of their own that
// stays put, and everything after them in one that scrolls.
struct SidebarView: View {
    let viewModel: RootViewModel
    /// Fade only the rows that scroll under the fixed navigation.
    @State private var scrolled = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var voiceCard = VoiceCardState()
    @State private var sidebarWidth = MainWindowMetrics.sidebarIdeal

    /// The rows that stay at the top while the rest scrolls.
    static let fixedIDs: Set<String> = ["overview", "pull-requests", "automation"]

    var body: some View {
        let entries = viewModel.entries
        let top = Array(entries.prefix { Self.fixedIDs.contains($0.id) })
        VStack(spacing: 0) {
            CocoaSidebar(entries: top, selection: viewModel.sidebarSelection,
                         onSelect: viewModel.select, fixed: true)
                .fixedSize(horizontal: false, vertical: true)
            CocoaSidebar(entries: Array(entries.dropFirst(top.count)), selection: viewModel.sidebarSelection,
                         list: viewModel.list, listProjects: viewModel.listProjects, remoteLists: viewModel.remoteLists, onList: viewModel.setList(_:on:),
                         agentCLIs: viewModel.agentCLIs, previews: viewModel.previews,
                         sessionShortcuts: viewModel.sessionShortcuts,
                         keepsSessionShortcuts: viewModel.voice?.listens ?? false,
                         onSelect: viewModel.select,
                         onToggleSection: viewModel.toggleSection, onNewProject: viewModel.newProject(on:), onNewChat: viewModel.newChat,
                         onNewTask: viewModel.newTask(in:),
                         onNewRemoteTask: viewModel.newRemoteTask,
                         onMoveProject: viewModel.moveProject, onMoveSession: viewModel.moveSession,
                         onMovePinned: viewModel.movePinned, onTogglePin: viewModel.togglePin,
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
                .mask {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                            .frame(height: 16)
                            .background(Color.black.opacity(scrolled ? 0 : 1))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: scrolled)
                        Color.black
                    }
                }

            HStack(spacing: 0) {
                SidebarAccountButton(shell: viewModel.shell, settings: viewModel.openSettings,
                                     sidebarWidth: sidebarWidth)
                if let voice = viewModel.voice { VoiceFooterButton(voice: voice) }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { sidebarWidth = $0 }
        }
        .voiceCard(viewModel.voice, voiceCard)
    }
}
