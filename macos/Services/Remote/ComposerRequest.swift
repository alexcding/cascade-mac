import Foundation

/// Operations on a draft never submit it. Only a completion query is sent for a terminal.
struct ComposerRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable { case commands, files, edit }
    let target: InputTarget
    let action: Action
    let text: String
    var tool: ComposerTool?
}

struct ComposerReply: Codable, Sendable {
    struct Item: Codable, Identifiable, Sendable {
        enum Kind: String, Codable, Sendable { case command, file, folder }
        let title, detail, insert: String
        let kind: Kind
        var id: String { insert }
    }
    var items: [Item] = []
    var draft: String?
    var caret: Int?
}

enum ComposerTool: String, Codable, CaseIterable, Sendable {
    case commands, mention, code, keys, clear

    /// A private terminal can make the same edits locally without sharing its line.
    func edit(_ draft: String) -> ComposerReply? {
        let next: String
        switch self {
        case .commands where draft.isEmpty: next = "/"
        case .mention: next = draft + (draft.isEmpty || draft.last?.isWhitespace == true ? "@" : " @")
        case .code: next = draft + (draft.isEmpty ? "" : "\n") + "```\n\n```"
        case .clear: next = ""
        case .commands, .keys: return nil
        }
        return ComposerReply(draft: next, caret: next.utf16.count - (self == .code ? 4 : 0))
    }
}
