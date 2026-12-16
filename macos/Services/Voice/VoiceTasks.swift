import Foundation
import Observation

/// What a voice task can wait on: the events the app watches for it.
enum VoiceWakeKind: String, CaseIterable, Sendable {
    /// A session's terminal agent ended its turn.
    case agentFinished = "agent_finished"
    /// A session's terminal agent asks to run a tool.
    case agentPermission = "agent_permission"
    /// A session's Run ended, or built and launched its app.
    case runFinished = "run_finished"
    /// A line of Cascade's Activity: a pull request opened, merged or closed, a Jira ticket moved, an
    /// automation ran or failed. CI checks and reviews are not in it, and nothing else watches them.
    case activity
    /// Every so many minutes.
    case time

    /// Whether a task about one session is woken only by that session's events. Activity and time
    /// belong to no session.
    var bySession: Bool { self == .agentFinished || self == .agentPermission || self == .runFinished }

    var title: String {
        switch self {
        case .agentFinished: String(localized: "agent finished")
        case .agentPermission: String(localized: "agent asks")
        case .runFinished: String(localized: "Run ended")
        case .activity: String(localized: "activity")
        case .time: String(localized: "time")
        }
    }
}

/// A session's Run as it stands, for tasks that wait on one to end.
struct VoiceRun: Equatable, Sendable {
    let session: String
    let name: String
    let running: Bool
    /// The build is over and the app it launched runs.
    let launched: Bool
    let error: String?
}

/// Something that happened, for the tasks waiting on it.
struct VoiceWake: Equatable, Sendable {
    let kind: VoiceWakeKind
    /// The session it happened in; none for activity and time.
    var session: String?
    /// What happened, in words the model reads.
    let text: String
    /// Only this task is woken (a task's own timer).
    var task: String?
}

/// A task opened, noted or done, as the model answered it.
struct VoiceTaskChange: Codable, Equatable, Sendable {
    var op: String
    var id = ""
    var title = ""
    var wake: [String] = []
    var session = ""
    var match = ""
    var minutes: Double = 0
    var note = ""

    init(op: String, id: String = "", title: String = "", wake: [String] = [], session: String = "", match: String = "",
         minutes: Double = 0, note: String = "") {
        self.op = op; self.id = id; self.title = title; self.wake = wake
        self.session = session; self.match = match; self.minutes = minutes; self.note = note
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        op = try container.decode(String.self, forKey: .op)
        id = try container.decodeIfPresent(String.self, forKey: .id) ?? ""
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        wake = try container.decodeIfPresent([String].self, forKey: .wake) ?? []
        session = try container.decodeIfPresent(String.self, forKey: .session) ?? ""
        match = try container.decodeIfPresent(String.self, forKey: .match) ?? ""
        minutes = try container.decodeIfPresent(Double.self, forKey: .minutes) ?? 0
        note = try container.decodeIfPresent(String.self, forKey: .note) ?? ""
    }
}

/// A request that goes on: what it is, what wakes it, and what has been done for it so far.
struct VoiceTask: Identifiable, Equatable, Sendable {
    let id: String
    var title: String
    var wake: Set<VoiceWakeKind>
    /// The session it is about; nil for any.
    var session: String?
    /// A word what wakes it must hold; empty for any.
    var match: String
    /// For a time wake: how often, in minutes.
    var minutes: Double
    var notes: [String] = []
    let opened: Date
    /// When it was woken, the last hour's.
    var woken: [Date] = []
    /// From when its timer counts.
    var timedFrom: Date

    func wakes(on wake: VoiceWake) -> Bool {
        guard self.wake.contains(wake.kind), wake.task == nil || wake.task == id else { return false }
        if wake.kind.bySession, let session, wake.session != session { return false }
        return match.isEmpty || wake.text.localizedCaseInsensitiveContains(match)
    }

    /// What the model is told of it each turn.
    func described(sessionName: (String) -> String?) -> String {
        var waits = wake.map(\.rawValue).sorted().joined(separator: ", ")
        if let session { waits += " in session \(sessionName(session) ?? session) (\(session))" }
        if !match.isEmpty { waits += ", holding “\(match)”" }
        if wake.contains(.time) { waits += ", every \(Self.minutes(minutes))" }
        var text = "\(title) — waits on \(waits); woken \(woken.count) times"
        if !notes.isEmpty { text += "; done so far: " + notes.suffix(5).joined(separator: "; ") }
        return text
    }

    static func minutes(_ value: Double) -> String {
        value == value.rounded() ? "\(Int(value)) min" : String(format: "%.1f min", value)
    }
}

/// Voice control's open tasks, kept while it listens and gone when it stops. The model opens and
/// closes them; the app only keeps them, tells which an event wakes, and holds each to a number of
/// wakes an hour so a noisy event cannot spend the plan.
@MainActor @Observable final class VoiceTasks {
    private(set) var open: [VoiceTask] = []
    @ObservationIgnored private var made = 0
    /// Chats whose agent is in a turn: its end is what wakes a task waiting on an agent.
    @ObservationIgnored var chatsInTurn: Set<String> = []
    /// Tasks open at once.
    static let most = 8
    /// Wakes a task may have in an hour.
    static let wakesPerHour = 30

    var isEmpty: Bool { open.isEmpty }

    /// Applies the model's changes; a line for the log for each.
    @discardableResult func apply(_ changes: [VoiceTaskChange], now: Date = Date()) -> [String] {
        var lines: [String] = []
        for change in changes {
            let wake = Set(change.wake.compactMap(VoiceWakeKind.init(rawValue:)))
            switch change.op {
            case "open":
                guard !change.title.isEmpty, !wake.isEmpty else { continue }
                guard open.count < Self.most else { lines.append("Task not opened, \(Self.most) are open: \(change.title)"); continue }
                made += 1
                let task = VoiceTask(id: "t\(made)", title: change.title, wake: wake, session: change.session.isEmpty ? nil : change.session,
                                     match: change.match, minutes: max(change.minutes, wake.contains(.time) ? 1 : 0), opened: now, timedFrom: now)
                open.append(task)
                lines.append("Task \(task.id) opened: \(task.title) (waits on \(wake.map(\.title).sorted().joined(separator: ", ")))")
            case "note":
                guard let index = open.firstIndex(where: { $0.id == change.id }) else { continue }
                if !change.note.isEmpty { open[index].notes.append(change.note) }
                // A new wake changes what it waits on; an empty one keeps it.
                if !wake.isEmpty {
                    open[index].wake = wake
                    open[index].session = change.session.isEmpty ? nil : change.session
                    open[index].match = change.match
                    open[index].minutes = max(change.minutes, wake.contains(.time) ? 1 : 0)
                    open[index].timedFrom = now
                }
                lines.append("Task \(change.id): \(change.note.isEmpty ? "now waits on \(wake.map(\.title).sorted().joined(separator: ", "))" : change.note)")
            case "done":
                guard let index = open.firstIndex(where: { $0.id == change.id }) else { continue }
                let task = open.remove(at: index)
                lines.append("Task \(task.id) done: \(task.title)\(change.note.isEmpty ? "" : " — \(change.note)")")
            default: continue
            }
        }
        return lines
    }

    /// The tasks `wake` wakes, those that have not used up their hour's wakes.
    func woken(by wake: VoiceWake, now: Date = Date()) -> [VoiceTask] {
        open.filter { $0.wakes(on: wake) && $0.woken.filter { now.timeIntervalSince($0) < 3600 }.count < Self.wakesPerHour }
    }

    /// Whether any task waits on `kind`: what an event needs before it is read further.
    func waits(on kind: VoiceWakeKind) -> Bool { open.contains { $0.wake.contains(kind) } }

    /// Tasks whose timer is up.
    func due(now: Date = Date()) -> [VoiceTask] {
        open.filter { $0.wake.contains(.time) && now.timeIntervalSince($0.timedFrom) >= $0.minutes * 60 }
    }

    /// They are being woken now: counted, and a timer starts again.
    func wake(_ ids: Set<String>, now: Date = Date()) {
        for index in open.indices where ids.contains(open[index].id) {
            open[index].woken = open[index].woken.filter { now.timeIntervalSince($0) < 3600 } + [now]
            open[index].timedFrom = now
        }
    }

    /// Its timer counts from now.
    func restartTimer(_ id: String, now: Date = Date()) {
        guard let index = open.firstIndex(where: { $0.id == id }) else { return }
        open[index].timedFrom = now
    }

    func stop(_ id: String) -> VoiceTask? {
        guard let index = open.firstIndex(where: { $0.id == id }) else { return nil }
        return open.remove(at: index)
    }

    func stopAll() { open.removeAll() }

    /// The open tasks as the model is told them.
    func named(sessionName: (String) -> String?) -> [VoiceTargets.Named] {
        open.map { .init(id: $0.id, name: $0.described(sessionName: sessionName)) }
    }
}
