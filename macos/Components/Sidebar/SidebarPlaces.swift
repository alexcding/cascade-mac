import Foundation

/// Where Active First puts each session and chat, by its row's id. One that is loading, waiting (yellow) or done and
/// not looked at yet (green) is active, and stands by when it became so: going from one of these to another never
/// moves it. Idle for `linger`, it goes right under the last active one, over those idle before it; one that is
/// active again before that has not moved at all.
///
/// Kept by the app from one listing to the next, as no agent's state says how long it has been active in all.
struct SidebarPlaces: Equatable {
    private var began: [String: Date] = [:]
    private var rested: [String: Date] = [:]
    /// Those gone idle that still stand among the active ones, and since when.
    private var lingering: [String: Date] = [:]
    /// How long one stands where it was once idle: time to open a finished one, read it and answer.
    static let linger: TimeInterval = 5 * 60

    /// When the next of them is due to move; nil with none waiting. One already due that was not noted again is gone.
    func nextMove(after now: Date) -> Date? {
        lingering.values.map { $0.addingTimeInterval(Self.linger) }.filter { $0 > now }.min()
    }
    /// Since when it stands among the active ones; nil for one among the idle.
    func began(_ id: String) -> Date? { began[id] }
    /// When it last went idle, or was last active before the app saw it.
    func rested(_ id: String) -> Date? { rested[id] }

    /// What the row is at now. `since`: when its agent began, where known. `last`: its last known activity.
    mutating func note(_ id: String, active: Bool, since: Date?, last: Date?, now: Date) {
        if active {
            if began[id] == nil { began[id] = since ?? now }
            lingering[id] = nil
        } else if began[id] != nil {
            let idle = lingering[id] ?? now
            let moves = now.timeIntervalSince(idle) >= Self.linger
            lingering[id] = moves ? nil : idle
            if moves { began[id] = nil; rested[id] = idle }
        } else if let last, last > rested[id] ?? .distantPast {
            rested[id] = last
        }
    }

    /// Every session and chat, those a filter or a closed section leaves out too, so they come back to their places.
    mutating func note(status: [String: SidebarSessionStatus], chats: [ChatThreadShell], remote: [SidebarRemoteSection],
                       activity: [String: Date], now: Date) {
        for (id, state) in status {
            let last = activity["session:\(id)"]
            note("session:\(id)", active: state.active, since: state.since ?? (state.done ? last : nil), last: last, now: now)
        }
        for chat in chats {
            let id = "chat:\(chat.id)"
            note(id, active: chat.active, since: chat.workingSince, last: activity[id] ?? chat.lastTurnAt, now: now)
        }
        for section in remote {
            for (session, state) in section.states ?? [:] {
                note("remote-session:\(section.peer.id):\(session)", active: state.busy || state.needsInput || state.done == true,
                     since: state.workingSince ?? state.lastActive, last: state.lastActive, now: now)
            }
            for chat in section.chats {
                note("remote-chat:\(section.peer.id):\(chat.id)", active: chat.active, since: chat.workingSince, last: chat.lastTurnAt, now: now)
            }
        }
    }
}
