import SwiftUI

@MainActor @Observable
final class SessionCoordinator {
    private(set) var conversation: ConversationViewModel?
    private(set) var terminal: TerminalViewModel?
    var selected: Session? { conversation?.session }
    var showingTerminal = false
    var sidebar = false
    var action: SessionAction?
    var showingActions = false
    var pendingTool: ComposerTool?

    var notice: String?
    private var drafts = [String: (chat: String, line: String)]()
    private let container: AppContainer
    private let mac: PairedMac

    init(container: AppContainer, mac: PairedMac) {
        self.container = container
        self.mac = mac
    }

    // Wait for the sheet to close before the composer requests keyboard focus.
    func finishActions() {
        defer { pendingTool = nil }
        guard let tool = pendingTool else { return }
        if showingTerminal { terminal?.composerTool = tool }
        else { conversation?.composerTool = tool }
    }

    func select(_ session: Session?, run: String?) {
        if let old = selected {
            let text = conversation?.draft ?? ""
            let line = terminal?.draft ?? drafts[old.id]?.line ?? ""
            drafts[old.id] = text.isEmpty && line.isEmpty ? nil : (text, line)
        }
        let changed = selected?.id != session?.id
        if session != selected {
            conversation = session.map { container.conversation(mac, session: $0) }
            conversation?.draft = session.flatMap { drafts[$0.id]?.chat } ?? ""
        }
        if changed || terminal?.run != run {
            pendingTool = nil
            showingActions = false
            terminal = nil
            if let session, let run, session.chatID == nil {
                terminal = container.terminal(mac, session: session, run: run)
                terminal?.draft = drafts[session.id]?.line ?? ""
            }
            showingTerminal = session?.cli.isEmpty == true && terminal != nil
        }
    }

    func reconcile(_ model: SessionsViewModel, preferred: String? = nil) {
        guard let snapshot = model.snapshot else { return }
        let tasks = snapshot.tasks
        let next = preferred.flatMap { id in tasks.first { $0.id == id } }
            ?? tasks.first { $0.id == selected?.id }
            ?? model.chats.first { $0.id == selected?.id }
            ?? tasks.filter { !$0.cli.isEmpty }.max {
                (snapshot.states[$0.id]?.active ?? 0) < (snapshot.states[$1.id]?.active ?? 0)
            } ?? model.chats.first ?? tasks.first
        let run = next.flatMap { snapshot.states[$0.id]?.terminal }
        if next != selected || run != terminal?.run { select(next, run: run) }
    }
}

enum SessionAction: Identifiable, Hashable {
    case create(String?), project, rename(Session), remove(Session), fork(Session), start(Session)

    var id: String { title }
    var title: String {
        switch self {
        case .create: "New Session"
        case .project: "Add Project"
        case .rename: "Rename Session"
        case .remove: "Remove Session"
        case .fork: "Fork Session"
        case .start: "Start Session"
        }
    }
}
