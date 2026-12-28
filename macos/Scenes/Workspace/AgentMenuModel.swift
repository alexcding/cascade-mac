import Foundation
import Observation

/// The list or prompt a session's CLI has up in its terminal, shown in the chat and worked from there with
/// the terminal's own keys. The terminal stays the truth: each key waits for what it did to be seen, and
/// Return is pressed only with the marker seen on what was picked, in the same list.
@MainActor @Observable final class AgentMenuModel {
    private(set) var menu: AgentMenu?
    /// What is written in the list's field; the terminal's own as each list opens.
    var text = ""
    /// The CLI's own empty prompt, as the last look saw it.
    @ObservationIgnored private(set) var prompt: AgentPromptLine?
    /// A choice was made and its answer has not shown yet.
    private(set) var acting = false
    private(set) var error: String?

    @ObservationIgnored let read: ([String]) -> AgentMenu?
    @ObservationIgnored private let promptLine: ([String]) -> AgentPromptLine?
    @ObservationIgnored private let rows: () async -> [String]?
    @ObservationIgnored private let write: (String) async throws -> Void
    /// Throws when it is voice control acting by itself: a list may be of permissions, which are the
    /// person's to answer.
    @ObservationIgnored private let permit: () throws -> Void
    /// Called when a list comes or goes, and when the CLI is seen back at its prompt.
    @ObservationIgnored var onChange: () -> Void = {}
    /// What was typed into the search or prompt from here; the screen shows no space at its end.
    @ObservationIgnored private var typed = ""
    @ObservationIgnored private var wanted: String?
    /// Nothing was typed for what was asked, so there is nothing to wait for.
    @ObservationIgnored private var unchanged = false
    @ObservationIgnored private var last: Task<Void, Never>?
    @ObservationIgnored private var underWay = 0
    @ObservationIgnored private var retired = false

    init(read: @escaping ([String]) -> AgentMenu?, promptLine: @escaping ([String]) -> AgentPromptLine? = { _ in nil }, rows: @escaping () async -> [String]?,
         write: @escaping (String) async throws -> Void, permit: @escaping () throws -> Void = { try VoiceGuard.check("terminal.answer", [:]) }) {
        self.read = read
        self.promptLine = promptLine
        self.rows = rows
        self.write = write
        self.permit = permit
    }

    /// Over the terminal `terminal` answers at the time; nil for a CLI whose lists the app does not read.
    convenience init?(cli: String, terminal: @escaping @MainActor () -> TerminalSession?) {
        guard let driver = AgentDrivers.of(cli), let read = driver.menuReader else { return nil }
        self.init(read: read, promptLine: driver.promptLine, rows: {
            guard let terminal = terminal() else { return nil }
            let grid = terminal.remote == nil ? await terminal.viewportText() : await terminal.liveGridText()
            return grid?.components(separatedBy: "\n")
        }, write: { keys in
            guard let terminal = terminal() else { throw BackendError.operation(String(localized: "The terminal is not open.")) }
            try await terminal.writeAgentInput(keys)
        })
    }

    /// Reads the terminal, unless a key pressed from here is being followed already. `lists`: false while the
    /// agent works, or asks something its hooks tell of, when only its prompt is looked for.
    func look(lists: Bool = true) async {
        guard !retired, underWay == 0 else { return }
        let rows = await rows()
        guard !retired, underWay == 0 else { return }
        let was = prompt, change = menu == nil
        prompt = rows.flatMap(promptLine)
        show(lists ? rows.flatMap(read) : nil)
        if prompt != nil, prompt != was, change, menu == nil { onChange() }
    }

    /// Something was typed at its prompt: it is there again only once seen there.
    func leftPrompt() { prompt = nil }

    func retire() { retired = true; last?.cancel(); menu = nil }

    // MARK: What the person does

    /// Picks the choice at `index`, or with none the one marked.
    func pick(_ index: Int? = nil) {
        guard let menu, menu.kind == .choices, index.map(menu.choices.indices.contains) ?? true else { return }
        act(settles: true) { [self] in
            // The one marked once the keys before this have done their work.
            if let index { try await mark(index, of: menu) } else {
                guard let now = await seen(), now.isSame(as: menu), now.marked != nil else { throw Lost() }
            }
            try await write("\r")
        }
    }

    func move(_ by: Int) {
        guard let menu, menu.kind == .choices, menu.marked != nil else { return }
        act { [self] in try await write(by > 0 ? "\u{1b}[B" : "\u{1b}[A") }
    }

    /// Shows the choices past the first or last one shown.
    func more(_ by: Int) {
        guard let menu, menu.kind == .choices, let end = by > 0 ? menu.choices.indices.last : menu.choices.indices.first else { return }
        act { [self] in
            try await mark(end, of: menu)
            // No further than the last: past it the marker comes round to the first.
            for _ in 0..<max(1, menu.choices.count - 1) {
                guard let now = await seen(), now.isSame(as: menu), by > 0 ? now.after : now.before else { return }
                _ = try await step(by, from: now)
            }
        }
    }

    func search(_ text: String) {
        guard menu?.kind == .choices, menu?.placeholder != nil else { return }
        wanted = Self.line(text)
        act { [self] in
            // The text of one asked for after this went with the one before it.
            guard let text = wanted, let menu, menu.placeholder != nil else { unchanged = true; return }
            wanted = nil
            try await replace(with: text)
        }
    }

    func submit(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let menu, menu.kind == .text, !text.isEmpty else { return }
        act(settles: true) { [self] in
            let pasted = try TerminalSession.paste(text)
            if !typed.isEmpty { try await write(String(repeating: "\u{7f}", count: typed.count)) }
            typed = text
            try await write(pasted)
            try await Task.sleep(for: text.contains("\n") ? .milliseconds(600) : TerminalSession.linePasteSettles)
            guard await seen()?.isSame(as: menu) == true else { throw Lost() }
            try await write("\r")
        }
    }

    /// Escape: back to the list before, or out of the first.
    func back() {
        guard menu != nil else { return }
        act(settles: true, answers: false) { [self] in try await write("\u{1b}") }
    }

    // MARK: Keys

    private struct Lost: LocalizedError {
        var errorDescription: String? { String(localized: "The list in the terminal changed before this was picked. Try again.") }
    }

    /// One at a time, in the order they were asked. `settles`: until the list gives way to the next.
    private func act(settles: Bool = false, answers: Bool = true, _ keys: @escaping () async throws -> Void) {
        guard !retired, !acting else { return }
        error = nil
        if answers {
            do { try permit() } catch { self.error = error.localizedDescription; return }
        }
        if settles { acting = true }
        underWay += 1
        let before = last
        last = Task { [self] in
            await before?.value
            let was = menu
            do {
                unchanged = false
                try await keys()
                if !unchanged { await follow(from: was, settles: settles) }
            } catch {
                self.error = error.localizedDescription
                show(await seen())
            }
            underWay -= 1
            if settles { acting = false }
        }
    }

    /// Waits for the screen to show what a key did: a second and a half at most for the next list, less
    /// for a key that may change nothing, as a space at a search's end.
    private func follow(from was: AgentMenu?, settles: Bool) async {
        var gone = 0
        for _ in 0..<(settles ? 50 : 10) {
            try? await Task.sleep(for: .milliseconds(30))
            guard !retired else { return }
            let now = await seen()
            // Between one list and the next the screen may show neither for a moment.
            if now == nil { gone += 1; if gone < 10 { continue } }
            // Picking moved the marker first, which is not the next list yet.
            let same = now.flatMap { now in was.map(now.isSame) } ?? (now == was)
            if settles ? !same : now != was { return show(now) }
        }
        show(await seen())
    }

    /// Brings the marker to the choice at `index`, an arrow at a time and looking after each.
    private func mark(_ index: Int, of menu: AgentMenu) async throws {
        guard var now = await seen(), now.isSame(as: menu), now.choices == menu.choices, var at = now.marked else { throw Lost() }
        let label = menu.choices[index].label
        var target = index, way = target > at ? 1 : -1
        for _ in 0..<menu.choices.count * 2 where at != target {
            let was = now
            now = try await step(way, from: was)
            guard let marked = now.marked else { throw Lost() }
            // The list moved along under the marker.
            if now.choices != was.choices {
                let found = now.choices.indices.filter { now.choices[$0].label == label }
                guard found.count == 1 else { throw Lost() }
                target = found[0]
            }
            // Stepped over: the row is the rest of a long name, which is the choice over it.
            if way > 0, marked > target { target = at; way = -1 } else if way < 0, marked < target { target = marked }
            at = marked
        }
        guard at == target else { throw Lost() }
    }

    /// One arrow, and the list once it shows it: a second at most, which another Mac's may take.
    private func step(_ way: Int, from was: AgentMenu) async throws -> AgentMenu {
        try await write(way > 0 ? "\u{1b}[B" : "\u{1b}[A")
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(20))
            guard let now = await seen(), now.isSame(as: was) else { throw Lost() }
            if now != was { return now }
        }
        throw Lost()
    }

    private func replace(with text: String) async throws {
        let same = typed.commonPrefix(with: text)
        let keys = String(repeating: "\u{7f}", count: typed.count - same.count) + text.dropFirst(same.count)
        guard !keys.isEmpty else { unchanged = true; return }
        typed = text
        try await write(keys)
    }

    private static func line(_ text: String) -> String {
        String(text.map { $0.isNewline ? " " : $0 }.filter { !$0.unicodeScalars.contains { $0.value < 32 || $0.value == 127 } })
    }

    private func seen() async -> AgentMenu? { await rows().flatMap(read) }

    private func show(_ now: AgentMenu?) {
        guard !retired, now != menu else { return }
        let was = menu
        if let now, was?.isSame(as: now) != true { typed = now.written; text = now.written; wanted = nil; error = nil }
        menu = now
        if (was == nil) != (now == nil) { onChange() }
    }
}
