import Foundation

/// One file's part of the working changes, cut from what Code's Changes tab reads: an open file's gutter marks it. Nothing more is
/// asked of the backend.
extension DiffSnapshot {
    /// The patch's sections, each with the worktree-relative path it changes: the new path, or the old one of a file deleted.
    static func sections(_ diff: String) -> [(path: String, text: Substring)] {
        var starts: [String.Index] = []
        var at = diff.startIndex
        while let found = diff.range(of: "diff --git ", range: at..<diff.endIndex) {
            if found.lowerBound == diff.startIndex || diff.unicodeScalars[diff.unicodeScalars.index(before: found.lowerBound)] == "\n" { starts.append(found.lowerBound) }
            at = found.upperBound
        }
        return starts.indices.compactMap { index in
            let text = diff[starts[index]..<(index + 1 < starts.count ? starts[index + 1] : diff.endIndex)]
            return path(of: text).map { ($0, text) }
        }
    }
    private static func path(of section: Substring) -> String? {
        var old: String?
        for line in section.patchLines(keepingEmpty: true).prefix(12) {
            if line.hasPrefix("@@") { break }
            if line.hasPrefix("+++ "), let path = GitPath.clean(line.dropFirst(4)) { return path }
            if line.hasPrefix("--- "), let path = GitPath.clean(line.dropFirst(4)) { old = path }
        }
        if let old { return old }
        // A section with no lines of text (a binary file, a rename alone) names its file in its header.
        return section.patchLines().first.flatMap(GitPath.header)
    }
}

extension StringProtocol {
    /// A patch's lines. Git ends each with a line feed, but a file's own carriage return before it makes the two one
    /// character to Swift, which a split on the line feed alone passes over, and with it the next file's header.
    func patchLines(keepingEmpty: Bool = false) -> [SubSequence] {
        split(omittingEmptySubsequences: !keepingEmpty) { $0 == "\n" || $0 == "\r\n" }
    }
}
extension String {
    /// Whether the text ends its last line, whatever the line's own ending.
    var endsLine: Bool { utf8.last == UInt8(ascii: "\n") }
}

/// A path as a patch names it: git ends one that has a space with a tab, and quotes one with a byte outside ASCII, a quote or a
/// backslash as C does, octal and all. Nil for the side that has no file.
enum GitPath {
    static func clean(_ raw: Substring) -> String? {
        var raw = raw
        if raw.hasSuffix("\t") { raw = raw.dropLast() }
        let path = raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 ? unquote(raw.dropFirst().dropLast()) : String(raw)
        if path == "/dev/null" { return nil }
        if path.hasPrefix("a/") || path.hasPrefix("b/") { return String(path.dropFirst(2)) }
        return path
    }
    /// The new path a `diff --git` line names.
    static func header(_ line: Substring) -> String? {
        if let quoted = line.range(of: " \"b/", options: .backwards) { return clean(line[line.index(after: quoted.lowerBound)...]) }
        guard let b = line.range(of: " b/", options: .backwards) else { return nil }
        return String(line[b.upperBound...])
    }
    private static func unquote(_ quoted: Substring) -> String {
        var out: [UInt8] = [], bytes = Array(quoted.utf8)[...]
        while let byte = bytes.popFirst() {
            guard byte == UInt8(ascii: "\\"), let next = bytes.first else { out.append(byte); continue }
            let digits = bytes.prefix(3)
            if digits.count == 3, digits.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "7")).contains($0) }) {
                out.append(digits.reduce(0) { $0 &* 8 &+ ($1 - UInt8(ascii: "0")) })
                bytes = bytes.dropFirst(3)
                continue
            }
            bytes = bytes.dropFirst()
            switch next {
            case UInt8(ascii: "n"): out.append(10)
            case UInt8(ascii: "t"): out.append(9)
            case UInt8(ascii: "r"): out.append(13)
            default: out.append(next)
            }
        }
        return String(decoding: out, as: UTF8.self)
    }
}
