import Foundation

/// Dictation's words at a terminal's prompt, typed as they are said. A prompt cannot be read or edited in
/// place, so a word heard differently is taken back with Backspace and typed again: only what this typed,
/// and only until the person types there themselves (`TerminalSession.typeDraft`). Everything goes through
/// one queue, a step at a time, so what is taken back is always what was typed.
@MainActor final class PromptDictation {
    private let session: TerminalSession
    private let target: TerminalSession.DraftDestination
    private(set) var typed = ""
    private var wanted: String?
    /// The queue's last step. No step is cut off in the middle by its caller being cancelled.
    private var work: Task<Void, any Error>?
    private var showing = false
    /// Changed by whatever replaces the steps before it: they stop where they are.
    private var turn = 0

    /// An agent shows a long text that comes at once as one "[Pasted text]", which a Backspace takes away
    /// whole, and the ones after it would eat what the person wrote. Measured: Claude Code 2.1 does past 800
    /// characters in a write, Codex 0.180 past 1,000 in writes under about 60 ms apart.
    private static let piece = 100
    private static let betweenPieces = Duration.milliseconds(60)
    /// Backspaces are read apart from the words: an agent takes keys that come with text as part of a paste.
    private static let afterBackspaces = Duration.milliseconds(30)

    init(session: TerminalSession, target: TerminalSession.DraftDestination) {
        self.session = session
        self.target = target
    }

    /// The words so far. Only the latest are typed when they come faster than the terminal takes them. One
    /// that cannot be typed now (the agent asks something) waits for the next, or for `settle`.
    func show(_ words: String) {
        // Programs differ in how many Backspaces a letter of several marks takes: those wait for the end.
        let words = words.precomposedStringWithCanonicalMapping
        guard words.allSatisfy({ $0.unicodeScalars.count == 1 }) else { return }
        wanted = words
        guard !showing else { return }
        showing = true
        enqueue { [self] in
            defer { showing = false }
            while let next = wanted {
                wanted = nil
                try? await revise(to: next)
            }
        }
    }

    /// The words as they stay. With `send`, Return is pressed on them: it runs them in a shell, and sends
    /// them to an agent. The last letter goes in with the prompt reserved, so that Return follows it there
    /// or is not pressed at all.
    func settle(_ words: String, send: Bool = false) async throws {
        let words = words.precomposedStringWithCanonicalMapping
        stop()
        let mine = turn
        try await enqueue { [self] in
            guard mine == turn else { throw CancellationError() }
            guard send, let last = words.last else { return try await revise(to: words) }
            try await revise(to: String(words.dropLast()))
            guard mine == turn else { throw CancellationError() }
            try await session.typeDraft(String(last), to: target, reserving: true)
            typed = words
            // Apart from the words, or an agent takes it as part of a paste. A shell runs them at once.
            if !target.process.atShell {
                try? await Task.sleep(for: TerminalSession.linePasteSettles)
                guard mine == turn else {
                    await session.releaseDraft(to: target)
                    throw CancellationError()
                }
            }
            try await session.submitDraft(to: target)
            typed = ""
        }.value
    }

    /// Types no more, and leaves the words as they stand.
    func stop() {
        wanted = nil
        turn += 1
    }

    /// Once all that was asked for is done.
    func idle() async { _ = await work?.result }

    @discardableResult private func enqueue(_ step: @escaping @MainActor () async throws -> Void) -> Task<Void, any Error> {
        let before = work
        let task = Task {
            _ = await before?.result
            try await step()
        }
        work = task
        return task
    }

    private func revise(to next: String) async throws {
        let mine = turn
        func pause(_ time: Duration) async throws {
            try await Task.sleep(for: time)
            guard mine == turn else { throw CancellationError() }
        }
        let same = zip(typed, next).prefix { $0 == $1 }.count
        while typed.count > same {
            let count = min(Self.piece, typed.count - same)
            try await session.typeDraft(String(repeating: "\u{7f}", count: count), to: target)
            typed.removeLast(count)
            try await pause(Self.afterBackspaces)
        }
        while typed.count < next.count {
            let piece = String(next.dropFirst(typed.count).prefix(Self.piece))
            try await session.typeDraft(piece, to: target)
            typed += piece
            if typed.count < next.count { try await pause(Self.betweenPieces) }
        }
    }
}
