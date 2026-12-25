import Foundation

/// A local receipt per conversation. Keep only opaque turn IDs or activity
/// timestamps. A Mac looking at its own sidebar cannot clear this device's dot.
struct ChatReadState {
    private struct Entry: Codable, Equatable {
        var latest: String?
        var unread: Bool
        var activity: Double?
        var completionStartedAt: Double?
    }

    private let defaults: UserDefaults?
    private let key: String
    private var entries: [String: Entry]

    private static func key(_ mac: String) -> String { "chat.receipts.\(mac)" }

    init(mac: String, defaults: UserDefaults?) {
        self.defaults = defaults
        key = Self.key(mac)
        entries = defaults?.data(forKey: key).flatMap {
            try? JSONDecoder().decode([String: Entry].self, from: $0)
        } ?? [:]
    }

    static func forget(_ mac: String, defaults: UserDefaults?) {
        defaults?.removeObject(forKey: key(mac))
    }

    func unread(_ id: String) -> String? {
        guard let entry = entries[id], entry.unread else { return nil }
        return entry.latest
    }

    /// Hook receipts are random, while the CLI assigns transcript turn IDs.
    /// Both timestamps come from the same Mac. Keep the lower bound with
    /// the receipt across restarts, including while another turn is running.
    func matchingReceipt(_ session: Session, turn: ChatSummary.Turn?) -> String? {
        guard let receipt = unread(session.id), let turn,
              ["completed", "interrupted", "error"].contains(turn.state ?? "") else { return nil }
        if session.chatID != nil {
            let id = turn.turnId ?? turn.assistantMessageId ?? turn.completedAt
            return id == receipt ? receipt : nil
        }
        guard let entry = entries[session.id], let boundary = entry.completionStartedAt ?? entry.activity,
              turn.turnId?.isEmpty == false, let end = turn.completedAt,
              let date = (try? Date(end, strategy: .iso8601.time(includingFractionalSeconds: true)))
                    ?? (try? Date(end, strategy: .iso8601)),
              date.timeIntervalSince1970 >= boundary else { return nil }
        return receipt
    }

    mutating func markSeen(_ id: String) {
        guard unread(id) != nil else { return }
        entries[id]?.unread = false
        save()
    }

    mutating func update(tasks: [Session], states: [String: SessionState]) {
        let previous = entries
        let ids = Set(tasks.map(\.id))
        entries = entries.filter { $0.key.hasPrefix("chat:") || ids.contains($0.key) }
        for task in tasks {
            guard let state = states[task.id] else { continue }
            let old = entries[task.id]
            if state.busy || state.needsInput {
                // A turn observed in progress should light the dot when it finishes.
                if old == nil { entries[task.id] = Entry(latest: nil, unread: false) }
                continue
            }
            // A newly paired Mac can supply old previews after its first report.
            // An empty status isn't a baseline. Keep the last receipt across gaps.
            let at = state.active
            let priorTime = old?.activity ?? old?.latest.flatMap(Double.init)
            if let at, let priorTime, at < priorTime { continue }
            let version: String
            if let id = state.completionId, !id.isEmpty {
                version = "turn:" + id
            } else {
                guard let at, state.done == true || state.said?.isEmpty == false else { continue }
                if let priorTime, at <= priorTime { continue }
                version = String(at)
            }
            if old?.latest != version {
                entries[task.id] = Entry(latest: version, unread: state.done == true || old != nil, activity: at,
                                         completionStartedAt: state.completionStartedAt)
            }
        }
        if previous != entries { save() }
    }

    mutating func update(chats: [ChatSummary]) {
        let previous = entries
        let ids = Set(chats.map { "chat:\($0.id)" })
        entries = entries.filter { !$0.key.hasPrefix("chat:") || ids.contains($0.key) }
        for chat in chats {
            let turn = chat.latestTurn
            let completed = turn?.state == "completed" || turn?.state == "error" || turn?.state == "interrupted"
            let stamp = completed ? turn?.turnId ?? turn?.assistantMessageId ?? turn?.completedAt ?? chat.updatedAt : nil
            observe("chat:\(chat.id)", version: stamp, reported: false)
        }
        if previous != entries { save() }
    }

    private mutating func observe(_ id: String, version: String?, reported: Bool) {
        // Existing history on first pairing is a baseline. A running turn,
        // missing status, or temporary disconnect never erases an unread reply.
        let old = entries[id]
        guard let version else {
            if old == nil { entries[id] = Entry(latest: nil, unread: false) }
            return
        }
        guard version != old?.latest else { return }
        entries[id] = Entry(latest: version, unread: reported || old != nil)
    }

    private func save() {
        guard let defaults, let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }
}
