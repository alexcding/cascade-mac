import Foundation
import Observation

/// The `/` and `@` menu of a message box with no chat behind it: New Task's, and the new-chat
/// forms'. A chat's own comes from its page (`ChatPageComposer.menu`); both are drawn by
/// `ComposerSuggestions`. `/` offers the agent's commands, where one opens the message; `@` the folder's
/// files. A pick only writes text. `/` is offered anywhere a word starts; the chat's own commands, which run only where they open
/// the message, are offered only there. The rest of the lit command's name is drawn after the caret (`hint`), which Tab takes.
@MainActor @Observable final class ComposerCompletion {
    typealias Menu = ChatPageComposer.Menu

    /// Where the rows come from.
    struct Source {
        var commands: @Sendable (_ provider: String, _ folder: String) async -> [Menu.Row]
        var files: @Sendable (_ folder: String, _ query: String) async -> [Menu.Row]
    }

    /// What the message is for: the agent it goes to, and the folder it is about.
    struct Place: Equatable {
        var agent: String?
        var folder: String
    }

    /// The word being completed: from its `/` or `@` to the caret, in UTF-16 units.
    struct Trigger: Equatable {
        enum Kind { case command, file }
        let kind: Kind
        let start: Int
        let query: String
        /// It opens the message, where a command is run.
        var opens: Bool { start == 0 }

        static func at(_ caret: Int?, in text: String) -> Trigger? {
            let string = text as NSString
            guard let caret, caret > 0, caret <= string.length else { return nil }
            var start = caret
            while start > 0 {
                let unit = string.character(at: start - 1)
                if unit == ChatCompletion.fileMarkUnit { break }
                if let scalar = Unicode.Scalar(unit), CharacterSet.whitespacesAndNewlines.contains(scalar) { break }
                start -= 1
            }
            let word = string.substring(with: NSRange(location: start, length: caret - start))
            // A path typed out ("/usr/bin") is no command.
            if word.hasPrefix("/"), !word.dropFirst().contains("/") { return .init(kind: .command, start: start, query: String(word.dropFirst())) }
            if word.hasPrefix("@"), !word.contains("\"") { return .init(kind: .file, start: start, query: String(word.dropFirst())) }
            return nil
        }
    }

    private(set) var menu: Menu?
    /// The rest of the lit command's name, from the caret: drawn there in grey, and written by Tab.
    private(set) var hint: String?
    /// Nothing follows the caret on its line, so a hint drawn there covers nothing.
    @ObservationIgnored private var endsLine = false
    @ObservationIgnored var source: Source?
    /// The message is typed at the CLI's own prompt, which runs any of its commands.
    @ObservationIgnored var typed = false
    @ObservationIgnored private(set) var trigger: Trigger?
    /// Where a menu was closed with Escape: it stays closed until the caret leaves that word.
    @ObservationIgnored private var dismissed: Int?
    @ObservationIgnored private var commands: (place: Place, rows: [Menu.Row])?
    @ObservationIgnored private var reading: Task<Void, Never>?
    /// Where the commands were last read for, while their menu is up.
    @ObservationIgnored private var readingFor: Place?
    /// More was typed since the rows shown: the next ones are lit from the best match.
    @ObservationIgnored private var asked = false
    private static let most = 60

    /// The text or its caret changed, or what it is for.
    func update(_ text: String, caret: Int?, in place: Place) {
        let next = Trigger.at(caret, in: text)
        if dismissed != next?.start { dismissed = nil }
        guard let next, dismissed == nil, let source, offers(next.kind, in: place) else { return hide() }
        let string = text as NSString
        endsLine = caret.map { $0 >= string.length || CharacterSet.newlines.contains(Unicode.Scalar(string.character(at: $0)) ?? " ") } ?? false
        defer { showHint() }
        // The same word, asked about already.
        guard next != trigger else { return }
        let begins = trigger?.kind != next.kind || trigger?.start != next.start
        trigger = next
        asked = true
        switch next.kind {
        case .command:
            if let commands, commands.place == place { show(Self.matching(next.query, in: Self.offered(commands.rows, at: next))) } else { menu = nil }
            // Read again each time the menu opens: commands are files, which come and go. One read does for
            // all that is typed of the word meanwhile.
            guard begins || readingFor != place else { return }
            readingFor = place
            reading?.cancel()
            let provider = AgentDrivers.of(place.agent)?.chatProvider ?? ""
            reading = Task { [weak self] in
                // In no folder yet, the person's own commands, which are in their home folder.
                let rows = await source.commands(provider, place.folder.isEmpty ? NSHomeDirectory() : place.folder)
                guard let self, !Task.isCancelled else { return }
                commands = (place, rows)
                if let trigger, trigger.kind == .command { show(Self.matching(trigger.query, in: Self.offered(rows, at: trigger))) }
            }
        case .file:
            readingFor = nil
            reading?.cancel()
            // The rows of the letters before stay until these are in.
            if begins { menu = nil }
            reading = Task { [weak self] in
                let rows = await source.files(place.folder, next.query)
                guard let self, !Task.isCancelled else { return }
                show(rows)
            }
        }
    }

    private func offers(_ kind: Trigger.Kind, in place: Place) -> Bool {
        guard typed || AgentDrivers.of(place.agent) != nil else { return false }
        return kind == .file ? !place.folder.isEmpty : typed || AgentDrivers.of(place.agent)?.runsCommandAsFirstPrompt == true
    }

    private func show(_ rows: [Menu.Row]) {
        defer { showHint() }
        // Nothing to offer is no menu, so Return and the arrows are the text's.
        guard !rows.isEmpty else { menu = nil; return }
        let rows = Array(rows.prefix(Self.most))
        let kept = asked ? nil : menu?.activeId.flatMap { id in rows.contains { $0.id == id } ? id : nil }
        asked = false
        menu = Menu(groups: [.init(id: "rows", rows: rows)], activeId: kept ?? rows[0].id)
    }

    /// The chat's own commands run only where they open the message; further on, the agent's alone are offered, and only those
    /// whose names begin with what is typed, so a word like `/docs` is not taken for one.
    static func offered(_ rows: [Menu.Row], at trigger: Trigger) -> [Menu.Row] {
        trigger.opens ? rows : rows.filter { $0.kind != chatCommandKind && ($0.name ?? "").lowercased().hasPrefix(trigger.query.lowercased()) }
    }

    /// Return picks the lit row: a file, or a command that opens the message. Further on, Return sends what is written, and
    /// Tab picks.
    var returnPicks: Bool { trigger.map { $0.kind == .file || $0.opens } ?? false }
    static let chatCommandKind = "chat-command"

    /// What is left of the lit command's name, where the caret ends a word that begins it.
    private func showHint() {
        var next: String?
        if let trigger, trigger.kind == .command, endsLine, let name = active?.name,
           name.count > trigger.query.count, name.lowercased().hasPrefix(trigger.query.lowercased()) {
            next = String(name.dropFirst(trigger.query.count))
        }
        if hint != next { hint = next }
    }

    /// Names that begin with what is typed, then those that hold it.
    static func matching(_ query: String, in rows: [Menu.Row]) -> [Menu.Row] {
        guard !query.isEmpty else { return rows }
        let named = rows.filter { ($0.name ?? $0.title).localizedCaseInsensitiveContains(query) }
        let begins = named.filter { ($0.name ?? $0.title).lowercased().hasPrefix(query.lowercased()) }
        return begins + named.filter { row in !begins.contains { $0.id == row.id } }
    }

    /// The paired phone displays the rows and inserts the Mac's exact token.
    static func commandItems(_ query: String, commands: [AgentCommand]) -> [ComposerReply.Item] {
        let rows = commands.map { command in
            let detail = [command.hint, command.description].filter { !$0.isEmpty }.joined(separator: " ")
            return Menu.Row(id: command.name, kind: "provider-native-command", title: "/" + command.name,
                            detail: detail, name: command.name)
        }
        return matching(query, in: rows).prefix(40).map {
            .init(title: $0.title, detail: $0.detail ?? "", insert: $0.title + " ", kind: .command)
        }
    }

    static func fileItems(_ answer: JSONValue, mode: InputTarget.Mode) -> [ComposerReply.Item] {
        (answer["entries"]?.array ?? []).compactMap { entry in
            guard let path = entry["path"]?.string, !path.isEmpty,
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            let token = mode == .chat ? ChatFirstMessage.mention(path) : "@" + TerminalPastePayload.escape(path)
            return .init(title: (path as NSString).lastPathComponent, detail: path, insert: token + " ",
                         kind: entry["kind"]?.string == "directory" ? .folder : .file)
        }
    }

    // MARK: Keys and the pointer

    func move(by step: Int) {
        guard let menu else { return }
        let rows = menu.groups.flatMap(\.rows)
        let at = rows.firstIndex { $0.id == menu.activeId } ?? 0
        self.menu?.activeId = rows[(at + step + rows.count) % rows.count].id
        showHint()
    }

    func highlight(_ row: Menu.Row) { if menu?.activeId != row.id { menu?.activeId = row.id; showHint() } }

    var active: Menu.Row? { menu.flatMap { menu in menu.groups.flatMap(\.rows).first { $0.id == menu.activeId } } }

    /// `text` with the word at the caret written out as `row`, and where the caret goes.
    func completing(_ text: String, caret: Int?, with row: Menu.Row) -> (text: String, caret: Int)? {
        let string = text as NSString
        guard let trigger, let caret, caret >= trigger.start, caret <= string.length, let name = row.name else { return nil }
        let word = (trigger.kind == .command ? "/" + name : ChatFirstMessage.mention(name)) + " "
        var end = caret
        // The space that follows already is the one written.
        if end < string.length, string.character(at: end) == 0x20 { end += 1 }
        return (string.replacingCharacters(in: NSRange(location: trigger.start, length: end - trigger.start), with: word),
                trigger.start + (word as NSString).length)
    }

    /// Escape.
    func dismiss() { let start = trigger?.start; hide(); dismissed = start }

    /// Nothing is being completed.
    func hide() {
        reading?.cancel(); reading = nil; readingFor = nil; trigger = nil
        if menu != nil { menu = nil }
        if hint != nil { hint = nil }
    }
}

extension ComposerCompletion.Source {
    /// What Synara's page asks for its own menu, asked of the same backend.
    init(_ service: any ChatServing) {
        commands = { provider, folder in
            let answer = try? await service.rpc("provider.listCommands", params: ["provider": .string(provider), "cwd": .string(folder)])
            return (answer?["commands"]?.array ?? []).compactMap { command in
                return command["name"]?.string.map { Self.command($0, detail: command["description"]?.string) }
            }
        }
        files = { folder, query in
            Self.files(try? await service.rpc("projects.searchEntries", params: Self.search(query, in: folder)))
        }
    }

    static func command(_ name: String, detail: String?) -> ComposerCompletion.Menu.Row {
        let title = name.split(whereSeparator: { "-_".contains($0) }).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        return .init(id: "command:\(name)", kind: "provider-native-command", title: title, detail: detail, trailing: "/\(name)", name: name)
    }
    static func search(_ query: String, in folder: String) -> JSONValue { ["cwd": .string(folder), "query": .string(query), "limit": 60] }
    static func files(_ answer: JSONValue?) -> [ComposerCompletion.Menu.Row] {
        (answer?["entries"]?.array ?? []).compactMap { entry in
            guard let path = entry["path"]?.string else { return nil }
            return .init(id: "path:\(path)", kind: "path", title: (path as NSString).lastPathComponent, trailing: entry["parentPath"]?.string,
                         name: path, folder: entry["kind"]?.string == "directory")
        }
    }
}
