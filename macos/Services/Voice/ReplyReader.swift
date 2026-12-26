import Foundation
import Observation

/// Reads a reply aloud in Codex's voice, on the Mac and on the iPhone: the device that asks has the audio connection, so the sound
/// comes straight to it, and the Mac's Codex only opens it (`voice/intent/call.rs`). One reply at a time; asked again, it stops.
@MainActor @Observable final class ReplyReader {
    struct Reply: Equatable, Sendable {
        /// Whose it is, for an app that shows more than one chat.
        var chat = ""
        /// The foot its button is in.
        let id: String
        /// Its voice is not heard yet.
        var waits = true
    }
    private(set) var reply: Reply? { didSet { if reply != oldValue { changed(oldValue, reply) } } }
    @ObservationIgnored var changed: (_ was: Reply?, _ now: Reply?) -> Void = { _, _ in }
    /// It could not be read, and why.
    @ObservationIgnored var failed: (_ reply: Reply, _ why: String) -> Void = { _, _ in }
    /// The backend that opens the connection: answers its offer, says a piece, or ends it.
    @ObservationIgnored var call: @MainActor (CallRequest) async throws -> String

    typealias MakePeer = @MainActor (@escaping @MainActor (Bool) -> Void) throws -> any VoicePeer
    private let makePeer: MakePeer
    /// How often the voice is listened for; a test's is shorter.
    private let beat: Duration
    @ObservationIgnored private var reading: Task<Void, Never>?

    init(beat: Duration = .milliseconds(200), call: @escaping @MainActor (CallRequest) async throws -> String, makePeer: @escaping MakePeer) {
        self.beat = beat
        self.call = call
        self.makePeer = makePeer
    }

    func toggle(_ id: String, of chat: String = "", markdown: String) {
        let was = reply
        stop()
        if let was, was.id == id, was.chat == chat { return }
        let pieces = SpokenText.pieces(markdown)
        guard !pieces.isEmpty else { return failed(Reply(chat: chat, id: id), String(localized: "There is nothing to read aloud in this reply.")) }
        let new = Reply(chat: chat, id: id)
        reply = new
        reading = Task { [weak self] in
            do { try await self?.read(pieces) } catch {
                guard !Task.isCancelled, let self else { return }
                reply = nil
                failed(new, error.localizedDescription)
                return
            }
            if !Task.isCancelled { self?.reply = nil }
        }
    }

    func stop() {
        reading?.cancel()
        reading = nil
        reply = nil
    }

    private struct Silent: LocalizedError {
        var errorDescription: String? { String(localized: "Codex didn’t read the reply. Try again.") }
    }
    /// What the connection told so far.
    private final class Line { var open: Bool?, said = 0 }

    private func read(_ pieces: [String]) async throws {
        let id = UUID(), line = Line()
        let peer = try makePeer { line.open = $0 }
        peer.receive = { data in
            guard let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any], event["type"] as? String == "turn.done",
                  (event["turn"] as? [String: Any])?["role"] as? String == "assistant" else { return }
            line.said += 1
        }
        defer {
            peer.receive = nil
            peer.close()
            // Hung up even when it was stopped before its answer came.
            Task { [call] in _ = try? await call(CallRequest(id: id, speaker: true, reading: true)) }
        }
        let answer = try await call(CallRequest(id: id, offer: peer.offer(), speaker: true, reading: true))
        try Task.checkCancellation()
        try await peer.accept(answer)
        try await wait(beats: 75) { line.open != nil }
        for (ix, piece) in pieces.enumerated() {
            guard line.open == true else { throw CallPeer.Disconnected() }
            _ = try await call(CallRequest(id: id, speaker: true, reading: true, text: piece))
            try await hear(peer, line, turns: ix + 1, last: ix == pieces.count - 1)
        }
    }

    /// Until a piece was said: the next is then sent, while the end of this one may still play. The last is heard to its end.
    /// A turn that is never told as done is over once nothing was heard for four seconds.
    private func hear(_ peer: any VoicePeer, _ line: Line, turns: Int, last: Bool) async throws {
        var heard = false, quiet = 0, beats = 0
        while true {
            try await Task.sleep(for: beat)
            guard line.open == true else { throw CallPeer.Disconnected() }
            beats += 1
            if await peer.loudness() > 0.002 {
                (heard, quiet) = (true, 0)
                if reply?.waits == true, !Task.isCancelled { reply?.waits = false }
            } else { quiet += 1 }
            let done = line.said >= turns
            if done, !last || quiet >= (heard ? 5 : 25) { return }
            if heard, quiet >= 20 { return }
            if !heard, !done, beats >= 100 { throw Silent() }
        }
    }

    private func wait(beats: Int, until met: () -> Bool) async throws {
        for _ in 0..<beats where !met() { try await Task.sleep(for: beat) }
        guard met() else { throw CallPeer.Disconnected() }
    }
}

/// A reply as it is said: its words without Markdown's marks, and no code, in pieces short enough to be read word for word.
enum SpokenText {
    static let most = 2000

    static func pieces(_ markdown: String, most: Int = most) -> [String] {
        var pieces = [String]()
        for part in paragraphs(markdown).flatMap({ split($0, most: most) }) {
            if let last = pieces.last, last.utf8.count + part.utf8.count + 2 <= most { pieces[pieces.count - 1] = last + "\n\n" + part } else { pieces.append(part) }
        }
        return pieces
    }

    static func paragraphs(_ markdown: String) -> [String] {
        var paragraphs = [String](), lines = [String](), fence: Substring?
        func end() {
            if !lines.isEmpty { paragraphs.append(lines.joined(separator: "\n")) }
            lines = []
        }
        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                if line.hasPrefix(open), line.allSatisfy({ $0 == open.first }) { fence = nil }
                continue
            }
            if let mark = line.prefixMatch(of: /`{3,}|~{3,}/)?.output { end(); fence = mark; continue }
            if line.isEmpty { end(); continue }
            // A rule, or a table's line under its header.
            if line.wholeMatch(of: /[-*_=|:\s]{3,}/) != nil { continue }
            line = line.replacing(/^(?:>\s?)+/, with: "")
            if line.firstMatch(of: /^#{1,6}\s/) != nil {
                end()
                line = line.replacing(/^#{1,6}\s+|\s+#+$/, with: "")
            }
            line = line.replacing(/^[-*+]\s+(?:\[[ xX]\]\s+)?/, with: "")
            if line.hasPrefix("|") { line = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: ", ") }
            line = line.replacing(/!\[([^\]]*)\]\([^)]*\)/) { String($0.output.1) }
                // Not in code, where `Array<String>` is a word.
                .replacing(/`[^`]*`|<\/?[A-Za-z][^>]*>/) { $0.output.hasPrefix("`") ? String($0.output) : "" }
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            let words = (try? AttributedString(markdown: line, options: options)).map { String($0.characters) } ?? line
            if words.contains(where: { $0.isLetter || $0.isNumber }) { lines.append(words.trimmingCharacters(in: .whitespaces)) }
        }
        end()
        return paragraphs
    }

    /// One too long is cut after a sentence, or anywhere when a sentence is itself too long.
    private static func split(_ text: String, most: Int) -> [String] {
        guard text.utf8.count > most else { return [text] }
        var parts = [""]
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { _, _, whole, _ in
            for character in text[whole].utf8.count > most ? text[whole].map(String.init) : [String(text[whole])] {
                if parts[parts.count - 1].utf8.count + character.utf8.count > most { parts.append("") }
                parts[parts.count - 1] += character
            }
        }
        return parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}
