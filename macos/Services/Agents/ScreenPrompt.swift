import Foundation

/// A permission an agent asks for in its terminal, read from the rows (`AgentDriver.screenPrompt`): for one no hook told of, as where
/// the hooks are not installed, or not trusted yet. Only a plain yes or no is taken from it: its other choices keep a rule past this
/// call, and are the terminal's.
struct ScreenPrompt: Equatable, Sendable {
    /// As the CLI's own hook would name the tool.
    let tool: String
    /// All it would run or touch, as the terminal shows it.
    let detail: String
    let reason: String
    /// The choice its marker is on, the first being the yes.
    var marked: Int

    /// The same one, wherever its marker is.
    func isSame(as other: ScreenPrompt) -> Bool { (tool, detail, reason) == (other.tool, other.detail, other.reason) }

    /// The rows over the choices, and the marker's place, where the last row says how it is answered and the first choice is `yes`.
    static func asked(in rows: [String], yes: String) -> (over: ArraySlice<String>, marked: Int)? {
        // Longer than the terminal, it is scrolled, and says so.
        guard !rows.contains(where: { text($0).range(of: "^[↑↓] [0-9]+ more line", options: .regularExpression) != nil }),
              rows.last(where: { !text($0).isEmpty }).map(text)?.hasSuffix("esc to cancel") == true,
              let menu = TerminalText.menu(in: rows), let marked = menu.marked, let first = menu.choices.first,
              first.label == "1. " + yes, menu.choices.last?.label.hasPrefix("\(menu.choices.count). No") == true else { return nil }
        return (rows[..<first.row], marked)
    }

    /// Nil where the CLI shows some of it in short: nobody allows what they were not shown.
    init?(tool: String, detail: some Sequence<String>, reason: some Sequence<String>, marked: Int) {
        var lines = detail.map(Self.text).filter { !$0.isEmpty }
        guard !lines.isEmpty, !lines.contains(where: { $0.hasPrefix("…") || $0.hasSuffix("…") || $0.contains("… +") || $0.hasPrefix("[…") }) else { return nil }
        // Claude draws a line down the side of a command of several.
        if lines.allSatisfy({ $0.hasPrefix("│") }) { lines = lines.map { Self.text(String($0.dropFirst())) } }
        self.tool = tool
        self.detail = lines.joined(separator: "\n")
        self.reason = reason.map(Self.text).filter { !$0.isEmpty }.joined(separator: "\n")
        self.marked = marked
    }

    static func text(_ row: String) -> String { row.trimmingCharacters(in: .whitespaces) }
}
