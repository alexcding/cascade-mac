import Foundation
import GhosttyTerminal

/// The files paired devices add to their messages. Each is kept where the terminal keeps what is pasted into it, in a folder
/// of its own, and goes as those do, a day later. A device names its own files only, by the id it sent them under.
@MainActor final class RemoteFiles {
    static let shared = RemoteFiles()
    static let limit = 25 * 1024 * 1024, most = 40

    private struct File { let client: String, url: URL, size: Int; var had = 0 }
    private var files: [UUID: File] = [:]
    /// In the order they came.
    private var order: [UUID] = []

    /// Adds what comes next of a file. A piece that came before, asked again as its answer was lost, is taken as had.
    func take(_ piece: FilePiece, client: String) throws {
        guard (0...Self.limit).contains(piece.size), piece.offset >= 0, piece.data.count <= piece.size, piece.offset <= piece.size - piece.data.count else {
            throw DictationFailure("Files can be up to 25 MB each.")
        }
        var file: File
        if let known = files[piece.id] {
            guard known.client == client, known.size == piece.size else { throw Self.lost }
            file = known
        } else {
            guard piece.offset == 0 else { throw Self.lost }
            TerminalFileStaging.removeStaleFiles()
            let folder = TerminalFileStaging.directory.appendingPathComponent(piece.id.uuidString.prefix(8).lowercased(), isDirectory: true)
            try? FileManager.default.removeItem(at: folder)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            file = File(client: client, url: folder.appendingPathComponent(FilePiece.kept(piece.name)), size: piece.size)
            try Data().write(to: file.url, options: .withoutOverwriting)
            order.append(piece.id)
            while order.count > Self.most { files[order.removeFirst()] = nil }
        }
        if piece.offset + piece.data.count > file.had {
            guard piece.offset == file.had else { throw Self.lost }
            let end = try FileHandle(forWritingTo: file.url)
            defer { try? end.close() }
            try end.truncate(atOffset: UInt64(file.had))
            try end.seekToEnd()
            try end.write(contentsOf: piece.data)
            file.had += piece.data.count
        }
        files[piece.id] = file
    }

    /// The files of a message, as they are typed into its agent's terminal.
    func attachments(_ ids: [UUID], client: String) throws -> [ChatAttachment] {
        try ids.map { id in
            guard let file = files[id], file.client == client, file.had == file.size, FileManager.default.fileExists(atPath: file.url.path) else { throw Self.lost }
            return ChatAttachment(path: TerminalPastePayload.escape(file.url.path), name: file.url.lastPathComponent)
        }
    }

    private static var lost: DictationFailure { DictationFailure("The Mac no longer has a file of this message. Add it again.") }
}
