import SwiftUI

/// The sheet and sidebar offer the same operations, including the same removal review.
struct NewSessionMenu: View {
    let select: (SessionAction) -> Void

    var body: some View {
        Section {
            Button("New Task", systemImage: "square.and.pencil") { select(.create(nil)) }
            Button("Add Project", systemImage: "folder.badge.plus") { select(.project) }
        }
    }
}

struct SessionMenu: View {
    let session: Session
    let state: SessionState?
    let select: (SessionAction) -> Void
    var copied: () -> Void = {}

    var body: some View {
        Section {
            if state?.terminal == nil && state?.busy != true {
                Button("Start Task", systemImage: "play") { select(.start(session)) }
            }
            Button("Rename", systemImage: "pencil") { select(.rename(session)) }
            if !session.cli.isEmpty {
                Button("Fork", systemImage: "arrow.triangle.branch") { select(.fork(session)) }
                ForEach(session.handoffTargets, id: \.self) { target in
                    let action = SessionAction.handoff(session, target)
                    Button(action.title, systemImage: "arrow.triangle.2.circlepath") { select(action) }
                }
            }
            if !session.branch.isEmpty {
                Button("Copy Branch", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = session.branch
                    copied()
                }
            }
            if !session.worktree.isEmpty {
                Button("Copy Path", systemImage: "folder") {
                    UIPasteboard.general.string = session.worktree
                    copied()
                }
            }
        }
        Section {
            Button("Remove Task", systemImage: "trash", role: .destructive) { select(.remove(session)) }
        }
    }
}

struct SessionActionsSheet: View {
    let model: SessionsViewModel
    let workspace: SessionCoordinator
    let done: (CommandReply) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var workspace = workspace
        NavigationStack {
            List {
                if workspace.composer != nil, let chat = workspace.conversation {
                    Section("Message") {
                        ComposerTools(draft: chat.draft) { tool in
                            workspace.pendingTool = tool
                            dismiss()
                        }
                    }.disabled(chat.sending)
                }
                // Otherwise the button beside the one that opened this sheet, or there are none.
                if let session = workspace.selected, session.chatID == nil, model.state(for: session)?.hasTabs == nil {
                    Section {
                        Button("Tabs", systemImage: "square.on.square") { workspace.pendingTabs = true; dismiss() }
                    }
                }
                NewSessionMenu { workspace.action = $0 }
                if let session = workspace.selected, session.chatID == nil {
                    SessionMenu(session: session, state: model.snapshot?.states[session.id],
                                select: { workspace.action = $0 }, copied: { dismiss() })
                }
            }
            .listSectionSpacing(14)
            .contentMargins(.top, 12, for: .scrollContent)
            .tint(.primary)
            .navigationTitle(workspace.selected?.label ?? model.mac.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
            .navigationDestination(item: $workspace.action) { action in
                SessionActionView(action: action, model: model, pushed: true, done: done)
            }
        }
        .presentationDragIndicator(.visible)
    }
}
