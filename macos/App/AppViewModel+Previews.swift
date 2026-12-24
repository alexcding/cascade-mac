import Foundation
import AppKit

/// The second line of the sidebar's session and chat rows: `SidebarPreview`.
extension AppViewModel {
    /// In a loop of its own, as Projects' lanes are, so a tool call does not rebuild the sidebar.
    func followSidebarPreviews() {
        let previews = withObservationTracking { makeSidebarPreviews() } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.followSidebarPreviews() }
        }
        if sidebarPreviews != previews { sidebarPreviews = previews }
        followWorking()
    }

    private func makeSidebarPreviews() -> [String: SidebarPreview] {
        var previews: [String: SidebarPreview] = [:]
        for session in sessions {
            let key = "session:\(session.id)", said = latestSaid[key]
            let turns = terminals["task:\(session.id)"]?.agentTurns
            previews[key] = if let turns, turns.needsInput { .asking(turns.asked, since: turns.heardAt) }
                else if let turns, turns.busy {
                    .working(call: turns.tools.heard(in: turns.sessionID).last, said: said, since: turns.turnStarted)
                } else { said ?? .unheard }
        }
        for chat in chats.visible(excludingWorktrees: sessionChatWorktrees) {
            let key = "chat:\(chat.id)", said = latestSaid[key], since = chat.updatedAt.flatMap(backendTimestamp)
            previews[key] = chat.needsInput ? .asking(nil, since: since)
                : said ?? (chat.working ? .init(text: String(localized: "Thinking"), at: since) : .unheard)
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

    /// Agents at work that report no calls, Codex's and the chats': while any is and someone is at the
    /// app, what they say as they go is read every few seconds.
    private func followWorking() {
        guard workingTask == nil, !unreported().isEmpty else { return }
        workingTask = Task { [weak self] in
            defer { self?.workingTask = nil }
            while let self {
                let working = unreported()
                guard !working.isEmpty else { return }
                if NSApplication.shared.isActive { readLatest(sessions: working.sessions, chats: working.chats) }
                do { try await Task.sleep(for: .seconds(4)) } catch { return }
            }
        }
    }

    private struct Working { var sessions: [String], chats: [String]; var isEmpty: Bool { sessions.isEmpty && chats.isEmpty } }
    private func unreported() -> Working {
        Working(sessions: sessions.map(\.id).filter { id in
            guard let turns = terminals["task:\(id)"]?.agentTurns else { return false }
            return turns.busy && turns.tools.calls.isEmpty
        }, chats: chats.visible(excludingWorktrees: sessionChatWorktrees).filter(\.working).map(\.id))
    }
}
