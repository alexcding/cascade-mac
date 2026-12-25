import Foundation

/// What can be clicked or picked in a terminal's rows as they are shown: web links and files, an
/// agent's pictures ("[Image #1]") and the choices of the prompt it shows. Read from the text alone,
/// so a phrase that names one needs no picture and waits for nothing.
enum TerminalText {
    enum Kind: String, Sendable { case link, picture, choice }

    struct Item: Equatable, Sendable {
        let kind: Kind
        let label: String
        let row: Int
        /// Its first column and how many it takes: a Chinese character takes two.
        let column: Int
        let width: Int
        /// The choice the prompt's marker is on.
        var marked = false
    }

    /// At most this many of a terminal's, the lowest kept: what is asked about was just written.
    static let most = 30

    static func items(in rows: [String]) -> [Item] {
        let choices = menu(in: rows)?.choices ?? []
        let taken = Set(choices.map(\.row))
        let links = rows.indices.filter { !taken.contains($0) }.flatMap { links(in: rows[$0], row: $0) }
        return Array((links + choices).sorted { ($0.row, $0.column) < ($1.row, $1.column) }.suffix(most))
    }

    // MARK: Links and pictures

    private static let link = try! NSRegularExpression(pattern:
        #"(https?://[^\s<>"'`│┃|]+)|(\[Image #\d+\])|((?:~|\.{1,2})?/?(?:[\w@.+-]+/)+[\w@+-][\w@.+-]*\.\w+(?::\d+(?::\d+)?)?)"#)

    private static func links(in row: String, row number: Int) -> [Item] {
        let text = row as NSString
        return link.matches(in: row, range: NSRange(location: 0, length: text.length)).map { match in
            var label = text.substring(with: match.range)
            // A sentence's own punctuation after an address is not the address's.
            if match.range(at: 1).location != NSNotFound {
                while let last = label.last, ".,;:!?…".contains(last) || (last == ")" && !label.contains("(")) { label.removeLast() }
            }
            return Item(kind: match.range(at: 2).location == NSNotFound ? .link : .picture, label: label, row: number,
                        column: columns(text.substring(to: match.range.location)), width: columns(label))
        }
    }

    // MARK: A prompt's choices

    /// What Claude, Codex and most menus mark the choice they are on with.
    private static let markers: Set<Character> = ["❯", "›", "▶", "➜", ">"]
    private static let numbered = try! NSRegularExpression(pattern: #"^(\d{1,2})[.)]\s+(\S.*)$"#)

    /// A row's text after its box's edge, its marker and its indent.
    private static func line(_ row: String) -> (text: String, column: Int, marked: Bool) {
        var rest = Substring(row), marked = false
        while let first = rest.first {
            if first == " " || "│┃|".contains(first) { rest.removeFirst() }
            else if !marked, markers.contains(first), rest.dropFirst().first ?? " " == " " { marked = true; rest.removeFirst() }
            else { break }
        }
        var text = String(rest)
        while let last = text.last, last == " " || "│┃|".contains(last) { text.removeLast() }
        return (text, columns(String(row[..<rest.startIndex])), marked)
    }

    /// A prompt's choices, and what tells it from another prompt whose choices read the same: they
    /// and the lines over them (the question, the command it is about).
    struct Menu: Equatable {
        let choices: [Item]
        let words: [String]
        var marked: Int? { choices.firstIndex(where: \.marked) }
        static func == (one: Menu, other: Menu) -> Bool { one.words == other.words }
    }

    /// The numbered choices around the lowest marker, one after another from 1; rows between them are
    /// what each says further. None without a marker: a numbered list an agent wrote is no menu. None
    /// either when the lowest marker stands alone: that is where the person writes, and a list over it
    /// is what they sent before. A list being written there now looks like a menu, so nothing is picked
    /// from one until its marker is seen to move (`TerminalControl.pick`).
    static func menu(in rows: [String]) -> Menu? {
        guard let marker = rows.indices.last(where: { line(rows[$0]).marked }) else { return nil }
        func choice(_ row: Int) -> (number: Int, item: Item)? {
            let line = line(rows[row]), text = line.text as NSString
            guard let match = numbered.firstMatch(in: line.text, range: NSRange(location: 0, length: text.length)),
                  let number = Int(text.substring(with: match.range(at: 1))) else { return nil }
            return (number, Item(kind: .choice, label: line.text, row: row, column: line.column, width: columns(line.text), marked: row == marker))
        }
        guard let start = choice(marker) else { return nil }
        var found = [start]
        for direction in [-1, 1] {
            var wanted = start.number + direction, between = 0, row = marker + direction
            while rows.indices.contains(row), between <= 4 {
                if let next = choice(row), next.number == wanted {
                    found.append(next); wanted += direction; between = 0
                } else { between += 1 }
                row += direction
            }
        }
        found.sort { $0.item.row < $1.item.row }
        guard found.count > 1, found[0].number == 1 else { return nil }
        let over = rows[..<found[0].item.row].map { line($0).text }.filter { $0.contains { $0.isLetter || $0.isNumber } }.suffix(4)
        return Menu(choices: found.map(\.item), words: over + found.map(\.item.label))
    }

    /// A numbered message can look like a menu after the PTY echoes it.
    /// Only discount choices accounted for by the text we just pasted.
    static func hasMenu(in rows: [String], excludingPaste pasted: String?) -> Bool {
        guard let menu = menu(in: rows) else { return false }
        guard let pasted else { return true }
        func words(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let written = words(pasted)
        return !menu.choices.allSatisfy { written.contains(words($0.label)) }
    }

    // MARK: Finding words

    /// Where `words` are, the nearest to a place: what the model read in a picture, found in the text.
    /// Spaces and case aside, as a picture is read a little loosely.
    static func find(_ words: String, in rows: [String], near row: Int, column: Int) -> Item? {
        let words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        var best: (item: Item, distance: Int)?
        for (number, text) in rows.enumerated() {
            var from = text.startIndex
            while let range = text.range(of: words, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex) {
                let start = columns(String(text[..<range.lowerBound])), width = columns(String(text[range]))
                // A row is about as tall as two columns are wide.
                let aside = column < start ? start - column : max(0, column - start - width)
                let distance = abs(number - row) * 2 + aside
                if distance < best?.distance ?? .max {
                    best = (Item(kind: .link, label: String(text[range]), row: number, column: start, width: max(1, width)), distance)
                }
                from = range.upperBound
            }
        }
        return best?.item
    }

    /// The columns a terminal gives a text: two for a wide character, none for a combining one.
    static func columns(_ text: String) -> Int {
        text.reduce(0) { total, character in
            guard let scalar = character.unicodeScalars.first else { return total }
            let wide = switch scalar.value {
            case 0x1100...0x115f, 0x2e80...0x303e, 0x3041...0xa4cf, 0xac00...0xd7a3, 0xf900...0xfaff, 0xfe30...0xfe6f,
                 0xff00...0xff60, 0xffe0...0xffe6, 0x20000...0x3fffd: true
            default: scalar.properties.isEmojiPresentation || character.unicodeScalars.contains { $0.value == 0xfe0f }
            }
            return total + (wide ? 2 : 1)
        }
    }
}
