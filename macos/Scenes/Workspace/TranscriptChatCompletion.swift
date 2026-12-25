import Foundation

/// A slash command as `/api/agent/commands` lists it: the CLI's built-ins, and the commands, skills
/// and plugins it reads from disk.
struct AgentCommand: Decodable, Equatable, Sendable {
    let name: String
    let description: String
    /// The arguments it takes, as the command describes them (`<branch>`); empty for none.
    let hint: String
    /// `project`, `user`, `plugin` or `builtin`.
    let source: String
    let plugin: String?
}

/// A message as `ChatComposerField` holds it: its text carries each attached file as one `fileMark`.
enum ChatCompletion {
    /// An attached file's place in the message text. The field draws a chip for it.
    static let fileMark: Character = "\u{FFFC}"
    static let fileMarkUnit: unichar = 0xFFFC

    /// The message's text without its files' marks.
    static func text(of draft: String) -> String {
        draft.filter { $0 != fileMark }.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the message ends in an `@` mention: in quotes when its path has spaces (the page's
    /// `formatComposerMentionToken`), or with each space escaped, as one typed by hand may be.
    static func endsInMention(_ text: String) -> Bool {
        text.firstMatch(of: /(?:^|\s)@(?:"(?:[^"\\]|\\.)*"|[^\s"](?:\\.|\S)*)$/) != nil
    }

    static func markCount(in draft: String) -> Int { draft.reduce(0) { $0 + ($1 == fileMark ? 1 : 0) } }

    /// `files` placed at `caret` (the end with no caret) in a message of `text` holding `held`:
    /// the new text, files and caret, or nil when every file is already in it. Shared by the
    /// composers `ChatComposerField` writes into.
    static func placing(_ files: [ChatAttachment], in text: String, files held: [ChatAttachment],
                        caret: Int?) -> (text: String, files: [ChatAttachment], caret: Int)? {
        var added: [ChatAttachment] = []
        for file in files where !(held + added).contains(where: { $0.path == file.path }) { added.append(file) }
        guard !added.isEmpty else { return nil }
        let string = text as NSString
        let at = min(caret ?? string.length, string.length)
        let marks = String(repeating: fileMark, count: added.count)
        var placed = held
        placed.insert(contentsOf: added, at: markCount(in: string.substring(to: at)))
        return (string.replacingCharacters(in: NSRange(location: at, length: 0), with: marks), placed, at + marks.utf16.count)
    }

    /// The UTF-16 offset of each file's mark, in order.
    static func markOffsets(in draft: String) -> [Int] {
        let units = Array(draft.utf16)
        return units.indices.filter { units[$0] == fileMarkUnit }
    }
}
