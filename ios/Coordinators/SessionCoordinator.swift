import SwiftUI

@MainActor @Observable
final class SessionCoordinator {
    private(set) var conversation: ConversationViewModel?
    private(set) var terminal: TerminalViewModel?
    var selected: Session? { conversation?.session }
    var showingTerminal = false
    var showingActions = false
    var showingTabs = false
    var action: SessionAction?
    var pendingTool: ComposerTool?

    private var drafts = [String: (chat: ChatDraft, terminal: TerminalDraft)]()
    /// The list when the selected session was last in it, to find its neighbour once it is removed.
    private var listed = [SessionsViewModel.Group]()
    private let container: AppContainer
    private let mac: PairedMac

    init(container: AppContainer, mac: PairedMac) {
        self.container = container
        self.mac = mac
    }

    // Only an address change under the same credentials can inherit drafts.
    func restoreAfterMove(from previous: SessionCoordinator) {
        guard mac.id == previous.mac.id, mac.token == previous.mac.token else { return }
        let session = previous.selected
        previous.select(nil, run: nil)
        drafts = previous.drafts
        if let session { select(session, run: nil) }
    }

    // Wait for the sheet to close before the composer requests keyboard focus.
    func finishActions() {
        showingTabs = false
        action = nil
        defer { pendingTool = nil }
        guard let tool = pendingTool else { return }
        if showingTerminal { terminal?.composerTool = tool }
        else { conversation?.composerTool = tool }
    }

    func select(_ session: Session?, run: String?) {
        // A handoff keeps its task and draft, but replaces the transcript,
        // completion provider and terminal even if status arrives separately.
        let sameTask = session != nil && selected?.id == session?.id
        let changed = !sameTask || selected?.cli != session?.cli
        let replaceTerminal = changed || terminal?.run != run
        if replaceTerminal { terminal?.detach() }
        if let old = conversation {
            let id = old.session.id
            let input = terminal?.input ?? drafts[id]?.terminal ?? TerminalDraft()
            drafts[id] = old.draft.isEmpty && !old.sending && !old.delivery.sync.clearing
                && input.isEmpty && !input.sync.clearing ? nil : (old.delivery, input)
        }
        if changed {
            conversation = session.map { container.conversation(mac, session: $0) }
            if let session, let saved = drafts[session.id] { conversation?.delivery = saved.chat }
        } else if let session {
            // A rename keeps the existing poller, snapshot and pending delivery.
            conversation?.session = session
        }
        if replaceTerminal {
            pendingTool = nil
            // Keep a pending handoff visible through the old run ending
            // so the Mac can still report a failure in its sheet.
            if !sameTask || (!showingTabs && action?.handoffID != session?.id) {
                showingTabs = false
                showingActions = false
            }
            terminal = nil
            if let session, let run, session.chatID == nil {
                terminal = container.terminal(mac, session: session, run: run)
                if let saved = drafts[session.id] { terminal?.input = saved.terminal }
            }
            showingTerminal = terminal != nil && (session?.cli.isEmpty == true || terminal?.input.unconfirmed != nil)
        }
    }

    /// The next row of the removed session's folder, else the one before. Without folders, its project's come first.
    private func neighbor(in rows: [Session]) -> Session? {
        guard let selected, let group = listed.first(where: { $0.sessions.contains { $0.id == selected.id } })?.sessions,
              let index = group.firstIndex(where: { $0.id == selected.id }) else { return nil }
        let near = (group[(index + 1)...] + group[..<index].reversed()).compactMap { old in rows.first { $0.id == old.id } }
        return near.first { $0.projectId == selected.projectId && ($0.chatID == nil) == (selected.chatID == nil) } ?? near.first
    }

    func reconcile(_ model: SessionsViewModel) {
        guard let snapshot = model.snapshot, selected != nil || !model.waitingForFirstChat else { return }
        let rows = snapshot.tasks + model.chats
        let kept = rows.first { $0.id == selected?.id }
        let next = kept ?? neighbor(in: rows)
            ?? model.groups().lazy.compactMap { $0.sessions.first }.first
        listed = model.groups()
        let run = next.flatMap { snapshot.states[$0.id]?.terminal }
        if next != selected || run != terminal?.run { select(next, run: run) }
    }
}

enum SessionAction: Identifiable, Hashable {
    case create(String?), project, rename(Session), remove(Session), fork(Session), start(Session)
    case handoff(Session, SessionAgent)

    var handoffID: String? {
        if case .handoff(let session, _) = self { return session.id }
        return nil
    }

    var id: String { title }
    var title: String {
        switch self {
        case .create: "New Task"
        case .project: "Add Project"
        case .rename: "Rename Task"
        case .remove: "Remove Task"
        case .fork: "Fork Task"
        case .start: "Start Task"
        case .handoff(_, let target): "Continue in \(target.label)"
        }
    }
}
