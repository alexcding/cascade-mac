import Foundation

/// Keeps what is written in an agent's own prompt and the session's draft the same: the prompt is one more message box of the session,
/// beside the chat's here and those on other devices. Whichever changed since the two last agreed is what both have; when both did,
/// the one that changed last. It knows no CLI: reading a prompt and finding its end are the CLI's adapter's (`AgentDriver`).
@MainActor final class PromptMirror {
    /// The agent's prompt, as the terminal gives it.
    struct Prompt {
        /// What is written there; nil while there is no prompt, or it cannot be told. Given what was there last (`AgentDriver.promptField`).
        var read: (String) async -> String?
        /// Keys for it, refused where anything but the prompt would take them.
        var type: (String) async throws -> Void
        var keysToEnd: (String) -> String?
    }
    private let prompt: Prompt
    private let input: SessionInput
    /// The draft and what was there as the two last agreed. A draft that is not shown there leaves it empty (`shown`).
    private var draft = "", agreed = ""
    /// What is there letter for letter, with the cursor at its end: typed from here, and not touched since.
    private var typed: String?
    /// The person's keys went there after the draft last changed.
    private var thereLast = false
    /// It was looked at since it began.
    private var met = false
    private var held = 0, writing = false
    /// Some of a draft was typed there and the rest was refused.
    private var partial = false
    private var work: Task<Void, Never>?
    private var following: [Observing] = []

    /// Longer than this, or with one of these in it, a draft is typed there only as it is sent.
    private static let longest = 1000, mostLines = 10
    /// As dictation types (`PromptDictation`): more at once is shown as "[Pasted text]", as is a paste of several lines.
    private static let piece = 100
    private static let pause = Duration.milliseconds(60), afterBackspaces = Duration.milliseconds(30)

    init(input: SessionInput, prompt: Prompt) {
        self.input = input
        self.prompt = prompt
    }

    /// `turns` is told as a turn begins or ends: the CLI may have taken what was written, or given it back.
    func begin(turns: @escaping () -> Bool) {
        following = [
            Observing(changed: { [input] in input.text }, then: { [weak self] text in
                guard let self, text != draft || writing else { return }
                thereLast = false
                meet(after: text.isEmpty ? .zero : .milliseconds(250))
            }),
            Observing(changed: turns, then: { [weak self] _ in self?.meet(after: .milliseconds(300), looks: true) }),
        ]
    }

    /// The person pressed a key in the terminal.
    func typedThere() {
        guard !following.isEmpty, held == 0 else { return }
        thereLast = true
        (typed, partial) = (nil, false)
        meet(after: .milliseconds(150), looks: true, again: true)
    }

    /// The agent is there, started or found running: what is in its prompt and the draft are met anew.
    func renew() {
        guard !following.isEmpty else { return }
        (draft, agreed, typed, thereLast, met, partial) = ("", "", nil, false, false, false)
        meet(after: .milliseconds(300), looks: true)
    }

    /// The prompt is another's for a while, a message being sent or a command: what is shown of the draft goes out of it, and
    /// nothing is written there until `release`. So does `message`, there from a time it could not be sent.
    func hold(for message: String = "") async {
        guard !following.isEmpty else { return }
        held += 1
        // What is being written is written to its end: cut short, the message would come after a part of it.
        work?.cancel()
        await work?.value
        guard let there = await there(), !there.isEmpty else { return }
        let ours = [agreed, Self.shown(input.text), message].map(Self.squeezed)
        guard partial || ours.contains(Self.squeezed(there)) else { return }
        try? await write("", over: there)
    }

    func release() {
        guard !following.isEmpty else { return }
        held -= 1
        guard held == 0 else { return }
        // Whatever was typed there meanwhile was not the draft.
        (draft, agreed, typed, thereLast, partial) = ("", "", nil, false, false)
        meet(after: .milliseconds(400))
    }

    /// What the draft shows as there. A command would open its list, and a name after `@` its files; a numbered list reads as a question.
    static func shown(_ draft: String) -> String {
        let last = draft.split(whereSeparator: \.isWhitespace).last ?? "", lines = draft.components(separatedBy: "\n")
        guard draft.count <= longest, lines.count <= mostLines, !draft.hasPrefix("/"), !draft.hasPrefix("!"), draft != "?",
              draft.last?.isWhitespace == true || !last.hasPrefix("@") && !last.hasPrefix("$"),
              !draft.unicodeScalars.contains(where: { $0.properties.generalCategory == .control && $0 != "\n" }),
              TerminalText.menu(in: ["❯ " + lines[0]] + lines.dropFirst()) == nil else { return "" }
        return draft
    }

    /// Rows do not show the spaces at their ends, nor always where a line was broken.
    private static func squeezed(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    private func there() async -> String? {
        let seen = await prompt.read(agreed)
        // Out of sight, as when it is longer than the CLI shows, it is as it was typed.
        return seen ?? (thereLast ? nil : typed)
    }

    /// `looks`: the prompt may have changed by itself. `again`: a key just pressed may take a moment to be seen there.
    private func meet(after wait: Duration, looks: Bool = false, again: Bool = false) {
        guard held == 0 else { return }
        let before = work
        before?.cancel()
        work = Task { [weak self] in
            await before?.value
            var waits = again ? [wait, .milliseconds(600)] : [wait], tries = 0
            while !waits.isEmpty {
                try? await Task.sleep(for: waits.removeFirst())
                guard !Task.isCancelled else { return }
                // A newer change cuts the waiting short, never the writing.
                let done = await Task { await self?.agree(looks: looks) ?? true }.value
                // Not there yet, as while the agent starts or asks something, or its keys were refused.
                if !done, waits.isEmpty, tries < 40 { tries += 1; waits = [.milliseconds(500)] }
            }
        }
    }

    /// False when it is to be tried again.
    private func agree(looks: Bool) async -> Bool {
        guard input.text != draft || looks else { return true }
        guard let there = await there() else { return met && input.text == draft }
        let text = input.text, changed = text != draft, wanted = Self.shown(text)
        let moved = Self.squeezed(there) != Self.squeezed(agreed), same = Self.squeezed(there) == Self.squeezed(wanted)
        defer { met = true }
        // One not shown there leaves the prompt to the person: what they write in it is no edit of the draft, nor is it erased.
        if wanted.isEmpty, !text.isEmpty, agreed.isEmpty, !partial { draft = text; return true }
        if moved, !partial, !same, !changed || thereLast || !met && !there.isEmpty {
            (draft, agreed, typed) = (there, there, nil)
            input.text = there
            return true
        }
        guard changed else { return true }
        // As after a message that did not go: it is there already.
        if moved, !partial, same, !there.isEmpty { (draft, agreed, typed) = (text, there, nil); return true }
        writing = true
        defer { writing = false }
        do { try await write(wanted, over: there) } catch { return false }
        draft = text
        return true
    }

    private func write(_ wanted: String, over there: String) async throws {
        // Another program's keys, or the agent started anew, may have changed it since.
        if let was = typed, Self.squeezed(was) != Self.squeezed(there) { typed = nil }
        var has = typed ?? there
        // Written there, or in letters a CLI may take back a mark at a time: all of it goes. Backspace does nothing in an empty prompt.
        let same = zip(has, wanted).prefix { $0 == $1 }.count
        if typed == nil || !has.dropFirst(same).allSatisfy({ $0.unicodeScalars.count == 1 }) {
            if !has.isEmpty {
                if typed == nil {
                    guard let end = prompt.keysToEnd(has) else { return }
                    try await prompt.type(end)
                    try await Task.sleep(for: Self.afterBackspaces)
                }
                partial = true
                try await erase(has.unicodeScalars.count + 4)
            }
            has = ""
        } else if has.count > same {
            partial = true
            try await erase(has.count - same)
            has = String(has.prefix(same))
        }
        typed = nil
        var rest = Substring(wanted.dropFirst(has.count))
        while !rest.isEmpty {
            var piece = rest.prefix(Self.piece)
            if let end = piece.firstIndex(of: "\n") { piece = piece[...end] }
            try await prompt.type("\u{1b}[200~" + piece + "\u{1b}[201~")
            partial = true
            rest = rest[piece.endIndex...]
            if !rest.isEmpty { try await Task.sleep(for: Self.pause) }
        }
        (agreed, typed, partial) = (wanted, wanted, false)
    }

    private func erase(_ count: Int) async throws {
        for start in stride(from: 0, to: count, by: Self.piece) {
            try await prompt.type(String(repeating: "\u{7f}", count: min(Self.piece, count - start)))
            try await Task.sleep(for: Self.afterBackspaces)
        }
    }
}
