import Foundation
import AppKit

/// The second line of the sidebar's session and chat rows: `SidebarPreview`.
extension AppViewModel {
    /// In a loop of its own, as Projects' lanes are, so a message does not rebuild the sidebar.
    func followSidebarPreviews() {
        let (previews, tabs) = withObservationTracking { (makeSidebarPreviews(), makeSharedTabs()) } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followSidebarPreviews() }
        }
        if sidebarPreviews != previews { sidebarPreviews = previews }
        sharedTabs = tabs
        // A paired Mac shows what was last said too.
        reportSessionStates()
        followWorking()
    }

    private func makeSharedTabs() -> [String: [RemoteBrowserFrame.Tab]] {
        Dictionary(sessions.compactMap { session in
            viewer.sharedTabs(id: "task:\(session.id)", url: session.url).map { (session.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
    }

    private func makeSidebarPreviews() -> [String: SidebarPreview] {
        var previews: [String: SidebarPreview] = [:]
        for session in sessions {
            let key = "session:\(session.id)", said = latestSaid[key]
            let turns = terminals["task:\(session.id)"]?.agentTurns
            previews[key] = if let turns, turns.needsInput { .asking(turns.asked, since: turns.heardAt) }
                else if let turns, turns.busy {
                    .working(said: said, since: turns.turnStarted)
                } else { said ?? .unheard }
        }
        for chat in chats.visible(excludingWorktrees: sessionChatWorktrees) {
            let key = "chat:\(chat.id)", said = latestSaid[key], since = chat.updatedAt.flatMap(backendTimestamp)
            previews[key] = chat.needsInput ? .asking(nil, since: since)
                : said ?? (chat.working ? .init(text: String(localized: "Thinking"), at: since) : .unheard)
        }
        for (peer, states) in remotePeers.states {
            for (id, state) in states { previews["remote-session:\(peer):\(id)"] = state.preview }
        }
        return previews
    }

    /// The agent's last words as its turn ended, when its hook carried them; else its transcript's.
    func heardLast(_ message: String?, session id: String, at heard: Date) {
        guard let message, !message.isEmpty else { return readLatest(sessions: [id]) }
        latestSaid["session:\(id)"] = .init(text: message, at: heard)
    }

    /// Reads what was last said in these: gathered a moment, so a burst is one read.
    func readLatest(sessions ids: [String] = [], chats chatIDs: [String] = []) {
        guard !ids.isEmpty || !chatIDs.isEmpty else { return }
        latestWanted.sessions.formUnion(ids)
        latestWanted.chats.formUnion(chatIDs)
        guard latestTask == nil else { return }
        latestTask = Task { [weak self] in
            defer { self?.latestTask = nil }
            while let self, !(latestWanted.sessions.isEmpty && latestWanted.chats.isEmpty) {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                let wanted = latestWanted
                latestWanted = ([], [])
                await loadLatest(wanted.sessions, wanted.chats)
            }
        }
    }

    private func loadLatest(_ ids: Set<String>, _ chatIDs: Set<String>) async {
        guard let api else { return }
        let refs = sessions.filter { ids.contains($0.id) }.compactMap { session -> ContentSearchSession? in
            guard let cli = session.cli, !cli.isEmpty, !session.worktree.isEmpty else { return nil }
            let conversation = terminals["task:\(session.id)"]?.agentTurns.sessionID ?? session.sessionId
            return ContentSearchSession(id: session.id, cli: cli, worktree: session.worktree, conversation: conversation)
        }
        let before = latestSaid
        guard let found = try? await api.latest(sessions: refs, chats: Array(chatIDs)) else { return }
        let read = Dictionary(found.latest.map { ("\($0.kind):\($0.id)", SidebarPreview(text: $0.text, at: $0.at.flatMap(backendTimestamp))) },
                              uniquingKeysWith: { first, _ in first })
        // One heard of while this was read is newer.
        for key in refs.map({ "session:\($0.id)" }) + chatIDs.map({ "chat:\($0)" }) where latestSaid[key] == before[key] {
            if latestSaid[key] != read[key] { latestSaid[key] = read[key] }
        }
    }

    /// Agents at work: while any is and someone is at the app, what they say as they go is read every few
    /// seconds, as no hook tells it. The sessions' are read in the background too while other Macs may connect,
    /// as someone may be watching them from one.
    private func followWorking() {
        guard workingTask == nil, !working().isEmpty else { return }
        workingTask = Task { [weak self] in
            defer { self?.workingTask = nil }
            while let self {
                let working = working()
                guard !working.isEmpty else { return }
                if NSApplication.shared.isActive { readLatest(sessions: working.sessions, chats: working.chats) }
                else if hostAdvertiser != nil, !working.sessions.isEmpty { readLatest(sessions: working.sessions, chats: []) }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    private struct Working { var sessions: [String], chats: [String]; var isEmpty: Bool { sessions.isEmpty && chats.isEmpty } }
    private func working() -> Working {
        Working(sessions: sessions.map(\.id).filter { terminals["task:\($0)"]?.agentTurns.busy == true }, chats: chats.visible(excludingWorktrees: sessionChatWorktrees).filter(\.working).map(\.id))
    }
}
