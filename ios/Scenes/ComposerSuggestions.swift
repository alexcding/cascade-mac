import SwiftUI

@MainActor @Observable
final class ComposerSuggestions {
    typealias Item = ComposerReply.Item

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

    func edit(_ tool: ComposerTool, draft: String, target: InputTarget) async throws -> ComposerReply {
        guard target.task == task, target.mode == .chat else { throw CancellationError() }
        // Clear has no input, even when the pasted draft exceeds the sync or request limit.
        let text = tool == .clear ? "" : draft
        return try await remote.compose(on: mac, request: .init(target: target, action: .edit, text: text, tool: tool))
    }

    func update(_ word: Word?, target: InputTarget) async {
        self.current = word
        generation += 1
        let current = generation
        items = []
        notice = nil
        loading = word != nil
        guard let word else { return }
        defer { if current == generation { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(120))
            guard target.task == task else { return }
            let request = ComposerRequest(target: target, action: word.prefix == "/" ? .commands : .files, text: word.query)
            let result = try await remote.compose(on: mac, request: request)
            guard !Task.isCancelled, generation == current else { return }
            items = result.items
        } catch {
            if !Task.isCancelled, generation == current { notice = "Suggestions unavailable. You can still type your own." }
        }
    }
}

extension ComposerReply.Item {
    var symbol: String {
        switch kind {
        case .command: "command"
        case .folder: "folder"
        case .file: "doc"
        }
    }
}
