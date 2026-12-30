import Foundation
import Observation

/// What is written in a session's message box and not sent, as the Mac it runs on has it. `n` grows with each edit, whoever makes it.
struct SharedDraft: Codable, Equatable, Sendable {
    let text: String
    let n: Double
    /// What it was before it was emptied, by a message sent or by hand: a screen that wrote that and heard no answer lets it go too.
    var gone: String?
}

/// Keeps a message box the same as the session's on its Mac. The draft is one value there: whoever writes last has written it, and
/// every other box takes that. It comes with the conversation (`hear`); a Mac with an older Cascade is asked for it by itself.
@MainActor @Observable final class DraftSync {
    typealias Input = @MainActor @Sendable (InputRequest) async throws -> String
    /// Dictated words wait to be looked over; the box is not shared until they were.
    var reviewing = false
    /// The text both had last: another one in the box was written here since.
    private(set) var synced: String
    /// Told, and not taken into the box yet.
    private(set) var news: SharedDraft?
    /// Whether that Mac tells the draft only to who asks for it. Nil until the conversation was read.
    private(set) var apart: Bool?
    @ObservationIgnored private var n = 0.0
    // An edit already on the wire may be made even when its view disappears: the send behind it waits for it.
    @ObservationIgnored private var edit: Task<String, Error>?
    /// What was written to the Mac since the two were last known to be the same, as an answer may be lost with the edit made.
    @ObservationIgnored private var offered = [String]()

    init(synced: String = "") { self.synced = synced }

    /// The draft that came with the conversation, or none from an older Mac. Whether it is news.
    @discardableResult func hear(_ draft: SharedDraft?) -> Bool {
        if apart != (draft == nil) { apart = draft == nil }
        guard let draft, draft.n > max(n, news?.n ?? 0) else { return false }
        news = draft
        return true
    }

    /// What the box is to show now that has `here`, or nil when that stays: what was written here since goes over what was told.
    func take(over here: String) -> String? {
        guard let news else { return nil }
        self.news = nil
        guard news.n > n else { return nil }
        let written = here != synced && !(news.text.isEmpty && news.gone == here)
        (n, synced) = (news.n, news.text)
        return written || here == news.text ? nil : news.text
    }

    /// Makes the session's draft `text`, over whatever it is by now.
    func write(_ text: String, target: InputTarget, using input: @escaping Input) async throws {
        try Task.checkCancellation()
        offered.removeAll { $0 == text }
        offered.append(text)
        var had = synced
        // An older Mac takes an edit only from one who knows what it has.
        for _ in 0..<3 {
            let request = InputRequest(target: target, previous: had, replacement: text, numbered: true)
            let task = Task { try await input(request) }
            edit = task
            let told = Self.read(try await task.value)
            guard told.text == text else { had = told.text; continue }
            // Something newer was heard while this was on its way: this is written again, over that.
            if let at = told.n, at < n { return }
            (n, synced, offered) = (told.n ?? n, text, [])
            return
        }
        synced = had
    }

    /// Until there is something to do: an edit here, which `edits` reads, or one there.
    func listen(_ target: InputTarget, using input: @escaping Input, pause: Duration = .seconds(1), edits: @escaping @MainActor () -> Void) async throws {
        guard apart == true else {
            return await waitForChange(until: .now + .seconds(60)) { edits(); _ = (news, apart) }
        }
        let seen = synced, asked = ContinuousClock.now
        let (news, tell) = AsyncStream<Result<String, any Error>?>.makeStream()
        withObservationTracking { edits(); _ = apart } onChange: { tell.yield(nil) }
        let reading = Task {
            do { tell.yield(.success(try await input(.init(target: target, seen: seen, wait: 10)))) } catch { tell.yield(.failure(error)) }
        }
        defer { reading.cancel() }
        for await told in news {
            guard let text = try told?.get() else { return }
            try Task.checkCancellation()
            if text != seen { self.news = SharedDraft(text: text, n: n + 1) } else if .now - asked < .seconds(8) {
                // It holds nothing, however long its answer takes to come: it is asked again after a while.
                await waitForChange(until: .now + pause, of: edits)
            }
            return
        }
    }

    /// An edit on its way has come, or is lost: made after the message was sent, it would leave its text in the Mac's box.
    func settle() async { _ = try? await edit?.value }

    /// What the Mac's draft may be of this device's, for the Mac to tell it from another's. On a bad network each edit tried is
    /// a whole draft more, and the Mac takes a message of 160 KB with all of them: the latest go, as the likeliest it has.
    func known(beside text: String) -> [String] {
        var room = 100 * 1024 - text.utf8.count - synced.utf8.count
        let latest = offered.reversed().prefix(32).prefix { edit in
            room -= edit.utf8.count
            return room >= 0
        }
        return [synced] + latest
    }

    /// The Mac emptied its box as it took the message.
    func sent() { (synced, offered, edit) = ("", [], nil) }

    /// Numbered by a Mac that knows of it; an older one answers with the text alone.
    private static func read(_ reply: String) -> (text: String, n: Double?) {
        guard let told = try? JSONDecoder().decode(SharedDraft.self, from: Data(reply.utf8)) else { return (reply, nil) }
        return (told.text, told.n)
    }
}
