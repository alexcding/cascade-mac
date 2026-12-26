import Foundation
import Synchronization

/// What each Mac last said, kept on this device: its tasks, and the conversations looked at last, are on
/// screen before the Mac answers, and one unchanged since is not sent again. Never the truth: what the Mac
/// says replaces it. In the caches folder, out of any backup, unreadable while the device is locked, and gone
/// with the Mac when it is forgotten.
final class KeptAnswers: Sendable {
    struct List: Codable, Equatable, Sendable {
        var projects: [SessionSnapshot.Project]
        var tasks: [Session]
        var sidebar: [SidebarGroup]?
        var chats: [Session]
    }

    /// Conversations kept for each Mac.
    private static let pages = 20
    let folder: URL
    /// How many times each Mac was forgotten. A write begun before the last of them, as what showed it is
    /// left, comes to nothing.
    private let forgotten = Mutex([String: Int]())

    init(folder: URL) { self.folder = folder }

    /// Of `mac` as it is paired now, for what keeps its answers.
    func pairing(_ mac: String) -> Int { forgotten.withLock { $0[mac, default: 0] } }

    static let live = KeptAnswers(folder: .cachesDirectory.appending(path: "Answers", directoryHint: .isDirectory))

    private func home(_ mac: String) -> URL { folder.appending(path: Self.name(mac), directoryHint: .isDirectory) }
    private func page(_ mac: String, _ session: Session) -> URL {
        // Another agent's conversation in the same task is another page.
        home(mac).appending(path: "page-\(Self.name(session.id))-\(Self.name(session.cli)).json")
    }
    private static func name(_ id: String) -> String { String(id.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }.prefix(80)) }

    func list(_ mac: String) -> List? { read(home(mac).appending(path: "list.json")) }
    func keep(_ list: List, for mac: String, pairing: Int) {
        forgotten.withLock { if $0[mac, default: 0] == pairing { write(list, to: home(mac).appending(path: "list.json")) } }
    }

    func transcript(_ mac: String, _ session: Session) -> Transcript? { read(page(mac, session)) }

    func keep(_ transcript: Transcript, of session: Session, for mac: String, pairing: Int) {
        forgotten.withLock { if $0[mac, default: 0] == pairing { save(transcript, of: session, for: mac) } }
    }

    private func save(_ transcript: Transcript, of session: Session, for mac: String) {
        write(transcript, to: page(mac, session))
        let files = FileManager.default
        let kept = (try? files.contentsOfDirectory(at: home(mac), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        let dated = kept.filter { $0.lastPathComponent.hasPrefix("page-") }.map {
            ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }
        for (old, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(Self.pages) { try? files.removeItem(at: old) }
    }

    func forget(_ mac: String) {
        forgotten.withLock {
            $0[mac, default: 0] += 1
            try? FileManager.default.removeItem(at: home(mac))
        }
    }

    private func read<Value: Decodable>(_ file: URL) -> Value? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Value.self, from: $0) }
    }

    private func write(_ value: some Encodable, to file: URL) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Written as the app is left, when the device may be locked already.
        try? data.write(to: file, options: [.atomic, .completeFileProtectionUnlessOpen])
    }
}
