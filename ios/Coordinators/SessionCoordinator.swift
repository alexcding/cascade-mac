import SwiftUI

@MainActor @Observable
final class SessionCoordinator {
    private(set) var conversation: ConversationViewModel?
    /// The run of the task on the Mac, nil while it is stopped.
    private(set) var run: String?
    /// The message box of that run's agent.
    private(set) var composer: ComposerViewModel?
    var selected: Session? { conversation?.session }
    var showingActions = false
    /// The task's tab on the Mac shown in the chat's place, nil while the chat is.
    private(set) var browser: RemoteBrowserModel? {
        willSet {
            guard newValue == nil, let browser, let selected, !browser.tabs.isEmpty else { return }
            seen[selected.id] = browser.tabs
        }
    }
    /// The tabs as they were when last shown, for a Mac that does not name them until then.
    private var seen = [String: [RemoteBrowserFrame.Tab]]()
    var tabs: [RemoteBrowserFrame.Tab]? { browser?.tabs ?? selected.flatMap { seen[$0.id] } }
    var showingTabs: Bool { browser != nil }
    /// The task's tabs as the menu lists them, by what its Mac says of it: nil when there is none to look at. Those with nothing in them
    /// are left out, but for one on screen. Empty from a Mac that does not name them, or is too old to say whether there are any: its
    /// tabs are then picked once they are shown.
    func listed(_ state: SessionState?) -> [RemoteBrowserFrame.Tab]? {
        guard let state, state.hasTabs != false else { return browser?.tabs }
        guard let all = state.tabs.flatMap({ $0.isEmpty ? nil : $0 }) ?? tabs, !all.isEmpty else { return [] }
        let some = all.filter { $0.empty != true || $0.id == browser?.tab }
        return some.isEmpty && !showingTabs ? nil : some
    }
    var action: SessionAction?
    var pendingTool: ComposerTool?

    private var drafts = [String: ChatDraft]()
    /// The conversations looked at last, the latest at the end: going back to one shows it at once.
    private var recent = [ConversationViewModel]()
    private static let recents = 8
    /// The list when the selected session was last in it, to find its neighbour once it is removed.
    private var listed = [SessionsViewModel.Group]()
    private let container: AppContainer
    private let mac: PairedMac
    /// The one shown last, which the app opens on again: one for all the Macs, as one is shown at a time. Nil when it is another Mac's.
    private var last: String? {
        get { Self.shown(container.defaults).flatMap { $0.first == mac.id ? $0.last : nil } }
        set { container.defaults?.set(newValue.map { [mac.id, $0] }, forKey: Self.lastKey) }
    }
    private static let lastKey = "session.last"
    private static func shown(_ defaults: UserDefaults?) -> [String]? { defaults?.stringArray(forKey: lastKey).flatMap { $0.count == 2 ? $0 : nil } }
    static func forget(_ mac: String, defaults: UserDefaults?) {
        if shown(defaults)?.first == mac { defaults?.removeObject(forKey: lastKey) }
    }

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

    /// `tab`, or the Mac's own choice.
    func show(tab: String?, of tabs: [RemoteBrowserFrame.Tab] = []) {
        if let browser, let tab { browser.select(tab) } else if browser == nil { browser = RemoteBrowserModel(tab: tab, tabs: tabs) }
    }
    func showChat() { browser = nil }

    // Wait for the sheet to close before the composer requests keyboard focus.
    func finishActions() {
        action = nil
        defer { pendingTool = nil }
        guard let tool = pendingTool else { return }
        conversation?.composerTool = tool
    }

    /// Shown until the Mac says whether it has the one shown last.
    private var standsIn = false

    /// `kept`: it is the one to open on next time.
    func select(_ session: Session?, run: String?, kept: Bool = true) {
        standsIn = !kept
        if kept, let session, last != session.id { last = session.id }
        // A handoff keeps its task and draft, but replaces the transcript and
        // completion provider even if status arrives separately.
        let sameTask = session != nil && selected?.id == session?.id
        let changed = !sameTask || selected?.cli != session?.cli
        let restarted = changed || self.run != run
        self.run = run
        // Tabs are the task's, not the run's: they stay over a restart.
        if !sameTask { browser = nil }
        // Its box may be off the screen already. What it heard is in the draft before that is kept.
        if restarted { composer?.left() }
        if let old = conversation {
            drafts[old.session.id] = old.draft.isEmpty && old.files.isEmpty && !old.sending ? nil : old.delivery
        }
        if changed {
            conversation = session.map(conversation(of:))
            if let session, let saved = drafts[session.id] { conversation?.delivery = saved }
        } else if let session {
            // A rename keeps the existing poller, snapshot and pending delivery.
            conversation?.session = session
        }
        if restarted {
            pendingTool = nil
            // Keep a pending handoff visible through the old run ending
            // so the Mac can still report a failure in its sheet.
            if !sameTask || action?.handoffID != session?.id { showingActions = false }
            composer = nil
            if let conversation, let run, let session, session.chatID == nil, !session.cli.isEmpty {
                composer = container.composer(conversation, run: run)
            }
        }
    }

    private func conversation(of session: Session) -> ConversationViewModel {
        let chat: ConversationViewModel
        if let at = recent.firstIndex(where: { $0.session.id == session.id && $0.session.cli == session.cli }) {
            chat = recent.remove(at: at)
            chat.session = session
        } else {
            chat = container.conversation(mac, session: session)
        }
        recent = recent.suffix(Self.recents - 1) + [chat]
        return chat
    }

    /// The next row of the removed session's folder, else the one before. Without folders, its project's come first.
    private func neighbor(in rows: [Session]) -> Session? {
        guard let selected, let group = listed.first(where: { $0.sessions.contains { $0.id == selected.id } })?.sessions,
              let index = group.firstIndex(where: { $0.id == selected.id }) else { return nil }
        let near = (group[(index + 1)...] + group[..<index].reversed()).compactMap { old in rows.first { $0.id == old.id } }
        // A pinned one stands apart from its project's others, which come before another project's.
        let others = listed.flatMap(\.sessions).compactMap { old in rows.first { $0.id == old.id } }
        return (near + others).first { $0.id != selected.id && $0.projectId == selected.projectId && ($0.chatID == nil) == (selected.chatID == nil) }
            ?? near.first
    }

    func reconcile(_ model: SessionsViewModel) {
        guard let snapshot = model.snapshot, selected != nil || !model.waitingForFirstChat else { return }
        let rows = snapshot.tasks + model.chats
        let kept = rows.first { $0.id == selected?.id }
        // One being written to stays.
        let open = selected == nil || (standsIn && conversation?.draft.isEmpty != false)
        let before = open ? last : nil
        let next = rows.first { $0.id == before } ?? kept ?? neighbor(in: rows)
            ?? model.groups().lazy.compactMap { $0.sessions.first }.first
        listed = model.groups()
        let run = next.flatMap { snapshot.states[$0.id]?.terminal }
        // One missing from the list of last time may yet be in what the Mac says now.
        if next != selected || run != self.run || (standsIn && model.answered) {
            select(next, run: run, kept: model.answered || next?.id == before)
        }
    }
}

enum SessionAction: Identifiable, Hashable {
    case create(String?), project, rename(Session), remove(Session), fork(Session)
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
        case .handoff(_, let target): "Continue in \(target.label)"
        }
    }
}
