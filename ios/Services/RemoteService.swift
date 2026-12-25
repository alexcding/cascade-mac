import Foundation

struct RemoteError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

protocol RemoteServing: Sendable {
    func pair(address: String, code: String, label: String, held: [String: String]) async throws -> PairedMac
    func input(on mac: PairedMac, request: InputRequest) async throws -> String
    func dictate(on mac: PairedMac, frame: DictationFrame) async throws
    func sendDictation(on mac: PairedMac, delivery: DictationSend) async throws
    func sessions(on mac: PairedMac) async throws -> SessionSnapshot
    func states(on mac: PairedMac) async throws -> SessionReport
    @MainActor func changes(on mac: PairedMac) throws -> RemoteFeed<RemoteChanges>
    func command(on mac: PairedMac, _ command: SessionCommand) async throws -> CommandReply
    func browserFrame(on mac: PairedMac, _ request: RemoteBrowserRequest) async throws -> RemoteBrowserFrame
    func compose(on mac: PairedMac, request: ComposerRequest) async throws -> ComposerReply
    func chats(on mac: PairedMac) async throws -> [ChatSummary]
    func chat(on mac: PairedMac, thread: String, since: String?) async throws -> Transcript
    func sendChat(on mac: PairedMac, target: InputTarget, text: String) async throws
    func transcript(on mac: PairedMac, task: String, since: String?) async throws -> Transcript
}

private struct Reply<Value: Decodable>: Decodable {
    let value: Value?
    let error: String?
}

private func decode<Value: Decodable>(_ pointer: UnsafeMutablePointer<CChar>?) throws -> Value {
    guard let pointer else { throw RemoteError(message: "The transport is unavailable.") }
    defer { cascade_mobile_free(pointer) }
    let bytes = Data(bytesNoCopy: pointer, count: strlen(pointer), deallocator: .none)
    let result = try JSONDecoder().decode(Reply<Value>.self, from: bytes)
    guard let value = result.value else {
        throw RemoteError(message: result.error ?? "Unexpected response from the Mac.")
    }
    return value
}

struct RemoteService: RemoteServing {
    private struct ChatSend: Encodable, Sendable {
        let target: InputTarget
        let text: String
    }

    private struct Request: Encodable, Sendable {
        let op: String
        var mac: PairedMac?
        var task: String?
        var since: String?
        var address: String?
        var code: String?
        var label: String?
        var held: [String: String]?
        var command: SessionCommand?
        var browser: RemoteBrowserRequest?
        var compose: ComposerRequest?
        var frame: DictationFrame?
        var delivery: DictationSend?
        var input: InputRequest?
        var chat: ChatSend?
    }

    private func perform<Value: Decodable & Sendable>(_ request: Request) async throws -> Value {
        try Task.checkCancellation()
        let value: Value = try await withCheckedThrowingContinuation { continuation in
            // Rust runs a bounded synchronous request. Keep it off Swift's cooperative pool.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    let input = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
                    return try decode(cascade_mobile_request(input))
                })
            }
        }
        try Task.checkCancellation()
        return value
    }

    func pair(address: String, code: String, label: String, held: [String: String]) async throws -> PairedMac {
        try await perform(Request(op: "pair", address: address, code: code, label: label, held: held))
    }

    func sendDictation(on mac: PairedMac, delivery: DictationSend) async throws {
        let _: Bool = try await perform(Request(op: "sendDictation", mac: mac, delivery: delivery))
    }

    func dictate(on mac: PairedMac, frame: DictationFrame) async throws {
        struct Ack: Decodable { let ok: Bool }
        let reply: Ack = try await perform(Request(op: "dictation", mac: mac, frame: frame))
        guard reply.ok else { throw RemoteError(message: "The Mac refused the audio.") }
    }

    func input(on mac: PairedMac, request: InputRequest) async throws -> String {
        struct Snapshot: Decodable { let text: String }
        let reply: Snapshot = try await perform(Request(op: "sessionInput", mac: mac, input: request))
        return reply.text
    }

    func sessions(on mac: PairedMac) async throws -> SessionSnapshot {
        try await perform(Request(op: "sessions", mac: mac))
    }

    func states(on mac: PairedMac) async throws -> SessionReport {
        try await perform(Request(op: "states", mac: mac))
    }

    @MainActor func changes(on mac: PairedMac) throws -> RemoteFeed<RemoteChanges> {
        try RemoteFeed(request: Request(op: "events", mac: mac), onOverflow: RemoteChanges(full: true))
    }

    func command(on mac: PairedMac, _ command: SessionCommand) async throws -> CommandReply {
        try await perform(Request(op: "command", mac: mac, command: command))
    }

    func chats(on mac: PairedMac) async throws -> [ChatSummary] {
        try await perform(Request(op: "chats", mac: mac))
    }

    func chat(on mac: PairedMac, thread: String, since: String?) async throws -> Transcript {
        try await perform(Request(op: "chat", mac: mac, task: thread, since: since))
    }

    func browserFrame(on mac: PairedMac, _ request: RemoteBrowserRequest) async throws -> RemoteBrowserFrame {
        try await perform(Request(op: "browser", mac: mac, browser: request))
    }

    func compose(on mac: PairedMac, request: ComposerRequest) async throws -> ComposerReply {
        try await perform(Request(op: "compose", mac: mac, compose: request))
    }

    func sendChat(on mac: PairedMac, target: InputTarget, text: String) async throws {
        let sent: Bool = try await perform(Request(op: "sendChat", mac: mac, chat: .init(target: target, text: text)))
        guard sent else { throw RemoteError(message: "The Mac didn’t confirm delivery. Check Chat before retrying.") }
    }

    func transcript(on mac: PairedMac, task: String, since: String?) async throws -> Transcript {
        try await perform(Request(op: "transcript", mac: mac, task: task, since: since))
    }
}

struct RemoteChanges: Decodable, Sendable {
    var full = false
    var status = false
    var chats = false
    var threads = Set<String>()
}

// The worker owns this callback until its final null, even if the view has
// already gone away. It captures only a thread-safe stream continuation.
private final class Receiver: Sendable {
    let deliver: @Sendable (UnsafeMutablePointer<CChar>?) -> Void

    init(_ deliver: @escaping @Sendable (UnsafeMutablePointer<CChar>?) -> Void) {
        self.deliver = deliver
    }
}

private func receive(_ context: UInt, _ pointer: UnsafeMutablePointer<CChar>?) {
    let box = Unmanaged<Receiver>.fromOpaque(UnsafeRawPointer(bitPattern: context)!)
    if let pointer { box.takeUnretainedValue().deliver(pointer) }
    else { box.takeRetainedValue().deliver(nil) }
}

@MainActor final class RemoteFeed<Value: Decodable & Sendable> {
    let values: AsyncThrowingStream<Value, Error>
    private(set) var handle: OpaquePointer?

    init(values: AsyncThrowingStream<Value, Error>) {
        self.values = values
    }

    init(request: some Encodable, onOverflow: Value? = nil) throws {
        let input = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let (stream, output) = AsyncThrowingStream<Value, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        values = stream
        let receiver = Receiver { pointer in
            guard let pointer else { output.finish(); return }
            do {
                let value: Value = try decode(pointer)
                // Frames are cumulative. A lost invalidation needs a fresh snapshot.
                if case .dropped = output.yield(value), let onOverflow { output.yield(onOverflow) }
            } catch { output.finish(throwing: error) }
        }
        let context = UInt(bitPattern: Unmanaged.passRetained(receiver).toOpaque())
        handle = cascade_stream_open(input, context, receive)
        guard handle != nil else { throw RemoteError(message: "Couldn’t open the remote stream.") }
    }

    func close() {
        if let handle { cascade_stream_close(handle) }
        handle = nil
    }

    isolated deinit { close() }
}

struct TerminalScreen: Decodable, Sendable {
    let text: String
    let truncated: Bool
    var reflow: String?
    var completedLines: UInt64?
}

typealias TerminalFrames = AsyncThrowingStream<TerminalScreen, Error>

@MainActor protocol TerminalServing: AnyObject {
    func connect(mac: PairedMac, task: String, run: String) throws -> TerminalFrames
    func write(_ data: String, line: Bool) -> Bool
    func close()
}

@MainActor final class TerminalService: TerminalServing {
    private struct Target: Encodable {
        let op = "terminal"
        let mac: PairedMac
        let task: String
        let run: String
    }

    private var feed: RemoteFeed<TerminalScreen>?

    func connect(mac: PairedMac, task: String, run: String) throws -> TerminalFrames {
        close()
        let stream = try RemoteFeed<TerminalScreen>(request: Target(mac: mac, task: task, run: run))
        feed = stream
        return stream.values
    }

    func write(_ data: String, line: Bool) -> Bool {
        guard let handle = feed?.handle, !data.utf8.contains(0) else { return false }
        return cascade_terminal_write(handle, data, line)
    }

    func close() {
        feed?.close()
        feed = nil
    }
}
