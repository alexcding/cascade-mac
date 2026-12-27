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
}
