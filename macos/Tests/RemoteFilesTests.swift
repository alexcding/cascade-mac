import Foundation
import GhosttyTerminal
import Testing
@testable import Cascade

@MainActor @Suite(.serialized) struct RemoteFilesTests {
    private func piece(_ id: UUID, _ offset: Int, _ text: String, of size: Int, name: String = "Shot 1.jpg") -> FilePiece {
        FilePiece(id: id, name: name, offset: offset, size: size, data: Data(text.utf8))
    }

    @Test func aFileComesInPiecesAndIsItsSendersAlone() throws {
        let before = TerminalFileStaging.directory
        TerminalFileStaging.directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-files-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: TerminalFileStaging.directory); TerminalFileStaging.directory = before }
        let files = RemoteFiles(), id = UUID()
        #expect(throws: DictationFailure.self) { try files.take(piece(id, 3, "def", of: 6), client: "a") }
        try files.take(piece(id, 0, "abc", of: 6), client: "a")
        #expect(throws: DictationFailure.self, "Not whole yet") { try files.attachments([id], client: "a") }
        // Its answer was lost, so it came again.
        try files.take(piece(id, 0, "abc", of: 6), client: "a")
        #expect(throws: DictationFailure.self) { try files.take(piece(id, 3, "xyz", of: 6), client: "b") }
        try files.take(piece(id, 3, "def", of: 6), client: "a")
        #expect(throws: DictationFailure.self) { try files.attachments([id], client: "b") }
        let file = try #require(files.attachments([id], client: "a").first)
        #expect(file.name == "Shot-1.jpg" && !file.path.contains("\\"))
        #expect(try String(contentsOfFile: file.path, encoding: .utf8) == "abcdef")
        #expect(throws: DictationFailure.self) { try files.take(piece(UUID(), 0, "a", of: RemoteFiles.limit + 1), client: "a") }
        #expect(throws: DictationFailure.self) { try files.take(piece(UUID(), .max, "a", of: 1), client: "a") }
    }

    @Test(arguments: [("../../etc/passwd", "etc-passwd"), ("照片 2.png", "照片-2.png"), ("$(rm).pdf", "rm-.pdf"), ("...", "file"), ("-rf", "rf"), ("", "file")])
    func aNameIsOnlyAName(given: String, kept: String) { #expect(FilePiece.kept(given) == kept) }

    /// The screens of Claude 2.1.358 and Codex 0.180, a hundred columns wide, after a picture and a PDF were pasted.
    @Test(arguments: [true, false]) func theAgentsBoxHoldsTheFilesAndTheWords(claude: Bool) throws {
        let driver: any AgentDriver = claude ? ClaudeDriver() : CodexDriver(), turns = AgentTurnTracker()
        turns.setStreamAvailable(true)
        let folder = "/private/tmp/claude-501/s/719323814777/scratchpad/probe/staging/4f2a91bc", files = ["\(folder)/IMG_0042.jpg", "\(folder)/Report.pdf"]
        let rule = String(repeating: "─", count: 100)
        func screen(_ rows: String...) -> String {
            ([rule] + rows + [rule, claude ? "  ⏵⏵ auto mode on (shift+tab to cycle)" : "  gpt-6.3 default · /private/tmp/work"]).joined(separator: "\n")
        }
        func ready(_ screen: String, _ text: String, _ files: [String]) throws -> Bool {
            try RemoteAgentPrompt.ready(driver: driver, turns: turns, screen: screen, pasted: text, files: files)
        }
        let attached = claude ? ["❯ [Image #1]", "  \(folder)/Report.pdf look at", "  these"]
            : ["› [Image #1] \(folder)/", "  Report.pdf look at these"]
        let shown = attached.count == 3 ? screen(attached[0], attached[1], attached[2]) : screen(attached[0], attached[1])
        #expect(try ready(shown, "look at these", files))
        #expect(try !ready(shown, "look at", files), "More than was sent")
        #expect(try !ready(shown, "look at these", [files[0], files[1], files[1]]), "One is missing")
        #expect(try !ready(shown, "look at these", []))
        let mark = claude ? "❯" : "›"
        #expect(try ready(screen("\(mark) [Image #2]"), "", [files[0]]))
        #expect(try !ready(screen("\(mark) "), "", [files[0]]), "Not read yet")
        #expect(try ready(screen("\(mark) hello"), "hello", []), "Words alone, as before")
    }
}
