import Foundation

/// A terminal's rows with its cursor's place.
struct TerminalScreen: Decodable, Equatable, Sendable {
    let lines: [String]
    let cursorX, cursorY, cols: Int
}

/// What is written in an agent's own prompt, read from its terminal. Where the prompt is and how wide its text runs is each CLI's
/// (`AgentDriver.promptField`); how rows make a text is the same for all.
enum PromptField {
    /// The text of `rows`, the first with its marker and the others indented as far. `room`: the columns a row of it may take.
    /// `written`: what was there last. Nil where it cannot be told: more of it is out of sight, or a CLI shows a paste or a picture in short.
    static func text(_ rows: ArraySlice<String>, cursor: (x: Int, y: Int), room: Int, written: String) -> String? {
        guard let first = rows.indices.first, rows.indices.contains(cursor.y) else { return nil }
        var lines = rows.map { row in
            var end = Substring(row.dropFirst(2))
            while end.last == " " { end.removeLast() }
            return String(end)
        }
        while lines.count > 1, lines.last == "", rows.startIndex + lines.count - 1 > cursor.y { lines.removeLast() }
        let text = join(lines, room: room)
        // With the cursor at its start, what is there is what the CLI suggests, or says of an empty prompt, unless it was written before.
        if cursor.x <= 2, cursor.y == first, text.filter({ !$0.isWhitespace }) != written.filter({ !$0.isWhitespace }) { return "" }
        guard !text.contains("[Pasted text #"), !text.contains("[Pasted Content "), !text.contains("[Image #") else { return nil }
        return text
    }

    /// Both CLIs wrap by words: a row goes on in the next where that one's first word had no room left in it.
    private static func join(_ lines: [String], room: Int) -> String {
        var text = lines.first ?? "", last = text
        for line in lines.dropFirst() {
            let word = String(line.prefix { $0 != " " }), end = String(last.reversed().prefix { $0 != " " }.reversed())
            let width = TerminalText.columns(last), wide = TerminalText.columns(word)
            if !line.isEmpty, !last.isEmpty, line.first != " ", width + 1 + wide >= room {
                // A word longer than a row, and a text written without spaces, are cut where the row ends.
                let cut = TerminalText.columns(end) + wide > room || isWide(end.last) && isWide(word.first)
                text += cut ? line : " " + line
            } else { text += "\n" + line }
            last = line
        }
        return text
    }

    private static func isWide(_ character: Character?) -> Bool { character.map { TerminalText.columns(String($0)) == 2 } ?? false }
}
