import Foundation

/// The JSON file a store keeps itself in: read once when the store is made, and written half a
/// second after a change. Writes are chained: each waits for the one before it, so a slow write
/// can never land after a newer one and leave a stale file behind. A failed write is retried on
/// the next change.
@MainActor final class DebouncedJSONFile<Value: Codable & Sendable> {
    private let url: URL
    private var write: Task<Void, Never>?

    init(_ url: URL) { self.url = url }

    func read() -> Value? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(Value.self, from: data)
    }

    func schedule(_ value: Value) {
        let previous = write, url = url
        previous?.cancel()
        write = Task.detached(priority: .utility) {
            await previous?.value
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
                try encoder.encode(value).write(to: url, options: .atomic)
            } catch {}
        }
    }

    /// Everything written so far is on disk.
    func flush() async { await write?.value }
}
