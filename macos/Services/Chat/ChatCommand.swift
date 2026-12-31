import Foundation

/// A `/` command an endpoint offers (ACP's `AvailableCommand`): it runs it when the command is sent as typed. The chat's own are
/// `ChatCommands`' (`docs/CHAT-COMMANDS.md`).
struct ChatCommand: Equatable, Sendable {
    let name: String
    var description: String?
    var hint: String?
    /// The person's own, a project's or a plugin's, not the agent's: it keeps its name over the chat's own.
    var personal = false

    init(name: String, description: String? = nil, hint: String? = nil, personal: Bool = false) {
        (self.name, self.description, self.hint, self.personal) = (name, description, hint, personal)
    }

    init?(_ listed: JSONValue) {
        guard let name = listed["name"]?.string, !name.isEmpty else { return nil }
        self.init(name: name, description: listed["description"]?.string, hint: listed["hint"]?.string, personal: listed["personal"]?.bool ?? false)
    }

    /// `/name rest`: the name and what follows it, trimmed. Nil for text that is no command, a path among them (`/Users/me`).
    static func parse(_ text: String) -> (name: String, rest: String)? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.hasPrefix("/") else { return nil }
        let body = text.dropFirst()
        let end = body.firstIndex { $0.isWhitespace } ?? body.endIndex
        let name = String(body[..<end])
        guard let first = name.unicodeScalars.first, CharacterSet.letters.contains(first),
              name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_:.".unicodeScalars.contains($0) }) else { return nil }
        return (name, String(body[end...]).trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
