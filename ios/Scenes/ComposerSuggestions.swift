import SwiftUI

@MainActor @Observable
final class ComposerSuggestions {
    struct Item: Identifiable {
        let title: String
        let detail: String
        let symbol: String
        let insert: String
        var id: String { insert }
    }

    struct Word: Equatable {
        let prefix: Character
        let query: String
        let range: Range<String.Index>

        init?(_ text: String, at caret: String.Index) {
            let left = text[..<caret]
            let start = left.lastIndex(where: \.isWhitespace).map { text.index(after: $0) } ?? text.startIndex
            guard start < caret else { return nil }
            let prefix = text[start]
            let query = String(text[text.index(after: start)..<caret])
            guard prefix == "@" || (prefix == "/" && text[..<start].allSatisfy(\.isWhitespace) && !query.contains("/")) else { return nil }
            self.prefix = prefix
            self.query = query
            self.range = start..<(text[caret...].firstIndex(where: \.isWhitespace) ?? text.endIndex)
        }
    }

    private let mac: PairedMac
    private let task: String
    private let remote: any RemoteServing
    private var cache: (Date, [CompletionReply.Command])?
    private(set) var items: [Item] = []
    private(set) var notice: String?
    private(set) var loading = false
    private(set) var current: Word?
    private var generation = 0

    init(mac: PairedMac, task: String, remote: any RemoteServing) {
        self.mac = mac
        self.task = task
        self.remote = remote
    }

    func update(_ word: Word?) async {
        self.current = word
        generation += 1
        let current = generation
        items = []
        notice = nil
        loading = word != nil
        guard let word else { return }
        defer { if current == generation { loading = false } }
        do {
            let found: [Item]
            if word.prefix == "/" {
                let commands: [CompletionReply.Command]
                if let cache, Date().timeIntervalSince(cache.0) < 30 {
                    commands = cache.1
                } else {
                    try await Task.sleep(for: .milliseconds(120))
                    commands = try await remote.completions(on: mac, task: task, files: nil).commands ?? []
                    try Task.checkCancellation()
                    cache = (Date(), commands)
                }
                let query = word.query.lowercased()
                let candidates = commands.filter {
                    query.isEmpty || $0.name.lowercased().contains(query) || $0.description.lowercased().contains(query)
                }.sorted { $0.name.lowercased().hasPrefix(query) && !$1.name.lowercased().hasPrefix(query) }
                found = candidates.prefix(40).map { command in
                    Item(title: "/" + command.name, detail: [command.hint, command.description].filter { !$0.isEmpty }.joined(separator: " "),
                         symbol: "command", insert: "/" + command.name + " ")
                }
            } else {
                try await Task.sleep(for: .milliseconds(180))
                let entries = try await remote.completions(on: mac, task: task, files: word.query).entries ?? []
                found = entries.compactMap { entry in
                    guard !entry.path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
                    let escaped = entry.path.reduce(into: "") { text, ch in
                        if "\\ ()[]{}<>\"'`!#$&;|*?".contains(ch) { text.append("\\") }
                        text.append(ch)
                    }
                    return Item(title: (entry.path as NSString).lastPathComponent, detail: entry.path,
                                symbol: entry.kind == "directory" ? "folder" : "doc", insert: "@" + escaped + " ")
                }
            }
            guard !Task.isCancelled, generation == current else { return }
            items = found
        } catch {
            if !Task.isCancelled, generation == current { notice = "Suggestions unavailable. You can still type your own." }
        }
    }
}
