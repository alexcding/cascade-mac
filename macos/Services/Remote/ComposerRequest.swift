import Foundation

/// Operations on a draft never submit it. A terminal asks only what completes its line.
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

/// Part of a file a paired device adds to a message, in order; the Mac has the file once it has `size` bytes of it.
struct FilePiece: Codable, Sendable {
    let id: UUID
    let name: String
    let offset, size: Int
    let data: Data

    /// `name` with nothing in it a shell or a path reads as more than a name: as the Mac keeps the file, and so as the agent's transcript names it.
    static func kept(_ name: String) -> String {
        let safe = String(name.map { $0.isLetter || $0.isNumber || "._-".contains($0) ? $0 : "-" }).drop { ".-".contains($0) }
        let parts = safe.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count > 1, let kind = parts.last, kind.count <= 12 else { return safe.isEmpty ? "file" : String(safe.prefix(80)) }
        return "\(safe.dropLast(kind.count + 1).prefix(80)).\(kind)"
    }
}

enum ComposerTool: String, Codable, CaseIterable, Sendable {
    case commands, mention, code, clear

    func edit(_ draft: String) -> ComposerReply? {
        let next: String
        switch self {
        case .commands where draft.isEmpty: next = "/"
        case .mention: next = draft + (draft.isEmpty || draft.last?.isWhitespace == true ? "@" : " @")
        case .code: next = draft + (draft.isEmpty ? "" : "\n") + "```\n\n```"
        case .clear: next = ""
        case .commands: return nil
        }
        return ComposerReply(draft: next, caret: next.utf16.count - (self == .code ? 4 : 0))
    }
}
