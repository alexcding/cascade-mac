import Foundation
import Network

/// Where this Mac's backend offers a paired Mac's line (`routes.rs` `open_peer_live`), or the status that Mac refused it with.
struct RemoteLineOffer: Decodable, Sendable {
    var socket: String?
    var refused: Int?
}

extension RemoteLine {
    /// A line opened through this Mac's backend. What is said before it is open goes once it is.
    convenience init(opening open: @escaping @Sendable () async throws -> RemoteLineOffer) {
        let (told, feed) = AsyncThrowingStream<RemoteLive, Error>.makeStream()
        let socket = RemoteLineSocket(feed)
        let opening = Task {
            do {
                let offer = try await open()
                if let path = offer.socket { return socket.connect(path) }
                feed.yield(RemoteLive(refused: offer.refused ?? 404))
                feed.finish()
            } catch { feed.finish(throwing: error) }
        }
        self.init(told: told, say: { word in (try? JSONEncoder().encode(word)).map(socket.say) }, end: {
            opening.cancel()
            socket.close()
        })
    }
}

/// Both ends send records, each its length in four bytes, the least first, and then JSON or a frame of the device's.
private final class RemoteLineSocket: @unchecked Sendable {
    private static let most = 8 * 1024 * 1024
    /// Everything below is this queue's.
    private let queue = DispatchQueue(label: "cascade.remote-line", qos: .userInteractive)
    private let feed: AsyncThrowingStream<RemoteLive, Error>.Continuation
    private var connection: NWConnection?
    private var waiting = [Data]()
    private var closed = false

    init(_ feed: AsyncThrowingStream<RemoteLive, Error>.Continuation) { self.feed = feed }

    func connect(_ path: String) {
        queue.async { [self] in
            guard !closed else { return }
            let connection = NWConnection(to: .unix(path: path), using: .tcp)
            self.connection = connection
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed(let error), .waiting(let error): self?.finish(error)
                default: break
                }
            }
            connection.start(queue: queue)
            waiting.forEach(send)
            waiting = []
            hear()
        }
    }

    func say(_ word: Data) {
        queue.async { [self] in
            guard !closed else { return }
            if connection == nil { waiting.append(word) } else { send(word) }
        }
    }

    /// What was said before goes first: a finger lifted as the view is left is lifted there too.
    func close() {
        queue.async { [self] in
            guard !closed else { return }
            closed = true
            feed.finish()
            guard let connection else { return }
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
            queue.asyncAfter(deadline: .now() + 1) { connection.cancel() }
        }
    }

    private func finish(_ error: Error?) {
        guard !closed else { return }
        closed = true
        feed.finish(throwing: error ?? URLError(.networkConnectionLost))
        connection?.cancel()
    }

    private func send(_ word: Data) {
        let length = withUnsafeBytes(of: UInt32(word.count).littleEndian) { Data($0) }
        connection?.send(content: length + word, completion: .contentProcessed { [weak self] in if let error = $0 { self?.finish(error) } })
    }

    private func hear() {
        read(4) { [weak self] head in
            guard let self else { return }
            let length = head.reversed().reduce(0) { $0 << 8 | Int($1) }
            guard (1...Self.most).contains(length) else { return finish(CocoaError(.coderReadCorrupt)) }
            read(length) { [weak self] record in
                guard let self else { return }
                if record.first == UInt8(ascii: "{") {
                    guard let told = try? JSONDecoder().decode(RemoteLive.self, from: record) else { return finish(CocoaError(.coderReadCorrupt)) }
                    feed.yield(told)
                } else { feed.yield(RemoteLive(frame: record)) }
                hear()
            }
        }
    }
    private func read(_ count: Int, then: @escaping (Data) -> Void) {
        connection?.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, error in
            guard let data, data.count == count else { self?.finish(error); return }
            then(data)
        }
    }
}
