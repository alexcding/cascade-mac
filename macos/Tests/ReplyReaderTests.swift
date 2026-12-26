import Foundation
import Testing

@testable import Cascade

@MainActor struct ReplyReaderTests {
    @MainActor private final class Peer: VoicePeer {
        var receive: ((Data) -> Void)?
        var changed: ((Bool) -> Void)?
        var level = 0.0, answer: String?, closed = false
        func setMicrophoneMuted(_ muted: Bool) {}
        func send(_ data: Data) -> Bool { true }
        func offer() async throws -> String { "offer" }
        func accept(_ sdp: String) async throws { answer = sdp }
        func close() { closed = true }
        func loudness() async -> Double { level }
        func done() { receive?(Data(#"{"type":"turn.done","turn":{"role":"assistant"}}"#.utf8)) }
    }
    @MainActor private final class Mac {
        var calls = [CallRequest](), peers = [Peer](), failed = [String](), refuses = false
        lazy var reader: ReplyReader = {
            let reader = ReplyReader(beat: .milliseconds(2), call: { [self] in
                calls.append($0)
                if refuses { throw VoiceUnavailable(reason: "no") }
                return "answer"
            }) { [self] changed in
                let peer = Peer()
                peer.changed = changed
                peers.append(peer)
                return peer
            }
            reader.failed = { [self] in failed.append($1) }
            return reader
        }()
        var said: [String] { calls.compactMap(\.text) }
        var hangups: Int { calls.count { $0.offer == nil && $0.text == nil } }
    }
    private func settle(_ met: () -> Bool) async { for _ in 0..<2000 where !met() { try? await Task.sleep(for: .milliseconds(1)) } }

    @Test func readsAReplyToItsEndAndHangsUp() async throws {
        let mac = Mac()
        mac.reader.toggle("a", markdown: "Done.")
        #expect(mac.reader.reply == .init(id: "a"))
        await settle { mac.peers.first?.answer != nil }
        #expect(mac.calls.first?.offer == "offer" && mac.calls.first?.speaker == true && mac.calls.first?.reading == true)
        let peer = try #require(mac.peers.first)
        peer.changed?(true)
        await settle { !mac.said.isEmpty }
        #expect(mac.said == ["Done."])
        peer.level = 0.3
        await settle { mac.reader.reply?.waits == false }
        #expect(mac.reader.reply?.waits == false)
        // Codex is done before the sound of it is.
        peer.done()
        try await Task.sleep(for: .milliseconds(40))
        #expect(mac.reader.reply != nil)
        peer.level = 0
        await settle { mac.reader.reply == nil && mac.hangups == 1 }
        #expect(mac.reader.reply == nil && mac.hangups == 1 && peer.closed && mac.failed.isEmpty)
        #expect(Set(mac.calls.map(\.id)).count == 1)
    }

    @Test func pressedAgainItStopsAndAnotherTakesItsPlace() async throws {
        let mac = Mac()
        mac.reader.toggle("a", markdown: "One.")
        await settle { mac.peers.first?.answer != nil }
        mac.reader.toggle("b", markdown: "Two.")
        #expect(mac.reader.reply?.id == "b")
        await settle { mac.peers.first?.closed == true && mac.peers.count == 2 }
        #expect(mac.peers.first?.closed == true && mac.peers.count == 2)
        mac.reader.toggle("b", markdown: "Two.")
        #expect(mac.reader.reply == nil)
        await settle { mac.hangups == 2 }
        #expect(mac.hangups == 2 && mac.failed.isEmpty && mac.said.isEmpty)
        // The same place in another chat is another reply.
        mac.reader.toggle("b", of: "x", markdown: "Two.")
        mac.reader.toggle("b", of: "y", markdown: "Two.")
        #expect(mac.reader.reply?.chat == "y")
        mac.reader.stop()
    }

    @Test func saysWhyAReplyWasNotRead() async {
        let mac = Mac()
        mac.refuses = true
        mac.reader.toggle("a", markdown: "One.")
        await settle { !mac.failed.isEmpty }
        #expect(mac.failed == ["no"] && mac.reader.reply == nil)
        mac.reader.toggle("a", markdown: "```\nlet a = 1\n```")
        #expect(mac.failed.count == 2 && mac.reader.reply == nil)
    }

    @Test func aReplyIsSaidWithoutItsMarks() {
        let markdown = """
        ## What *changed*

        - **Fixed** the [login test](https://example.com/a_b), in `LoginTests`
        - [x] Done
        > Quoted
        ---
        ```swift
        let secret = 1
        ```
        | Name | State |
        |---|:-:|
        | One | ok |

        3 < 4 & 5 * 6 ![a chart](x.png)
        2. An `Array<String>`, <b>not</b> a set
        1. First
        """
        #expect(SpokenText.paragraphs(markdown) == ["What changed", "Fixed the login test, in LoginTests\nDone\nQuoted", "Name, State\nOne, ok", "3 < 4 & 5 * 6 a chart\n2. An Array<String>, not a set\n1. First"])
        #expect(SpokenText.pieces("```\nx\n```\n\n---").isEmpty)
    }

    @Test func aLongReplyIsCutBetweenSentencesAndLosesNothing() {
        let text = (1...60).map { "Sentence number \($0) says a little." }.joined(separator: " ")
        let pieces = SpokenText.pieces(text, most: 200)
        #expect(pieces.count > 1 && pieces.allSatisfy { $0.utf8.count <= 200 && $0.hasSuffix(".") })
        #expect(pieces.joined(separator: " ") == text)
        let word = String(repeating: "长", count: 300)
        #expect(SpokenText.pieces(word, most: 200).joined() == word)
        #expect(SpokenText.pieces("One.\n\nTwo.", most: 200) == ["One.\n\nTwo."])
    }
}
