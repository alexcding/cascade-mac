import Foundation

struct RemoteError: LocalizedError {
    let message: String
    /// No answer came at all, so another way to the Mac may help.
    var unreachable = false
    /// What went wrong underneath, for the connection's history.
    var why: String?
    /// The way and the length of a stream that was open.
    var dropped: Dropped?

    struct Dropped: Decodable, Sendable {
        let road: String
        let seconds: Int
    }

    var errorDescription: String? { message }
}

protocol RemoteServing: Sendable {
    func pair(address: String, code: String, label: String, held: [String: String]) async throws -> PairedMac
    /// Pairs by a Mac's QR code: this device's own token. `replaces` is the token held for that Mac before.
    func accept(_ link: PairingLink, label: String, replaces: String?) async throws -> String
    /// What to leave for the Mac in iCloud, to connect to it from another network.
    func offer(to mac: PairedMac) async throws -> RemoteOffer
    func join(_ mac: PairedMac, offer: RemoteOffer, answer: RemoteAnswer) async throws
    /// Joins the Mac that sent an invitation (`mac.token` is the invitation's) and answers this
    /// device's own token, once the Mac's owner allowed it.
    func redeem(_ mac: PairedMac, offer: RemoteOffer, answer: RemoteAnswer, label: String, replaces: String?) async throws -> String
    /// Gives up on an offer: nothing is kept open for its answer.
    func abandon(_ offer: RemoteOffer) async
    /// Closes what is open to a Mac forgotten here.
    func leave(_ id: String) async
    /// Whether the Mac is at `mac.address`, asked there whatever other way is open.
    func check(_ mac: PairedMac) async throws
    /// Every way known to each Mac, by its id, and which are allowed.
    func know(_ reach: [String: MacReach]) async throws
    /// Asks a Mac how else it is reached.
    func reach(_ mac: PairedMac) async throws -> MacReach
    /// This device changed network: what is open is let go, and each way looked for again.
    func moved() async
    /// Has the Mac tell this device of its agents through iCloud, or no more.
    func notify(_ mac: PairedMac, wanted: Bool) async throws
    /// Tells the Mac of the connections to it that were lost.
    func report(_ drops: [ConnectionDrop], to mac: PairedMac) async throws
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
    var unreachable: Bool?
    var why: String?
    var dropped: RemoteError.Dropped?
}

private func decode<Value: Decodable>(_ pointer: UnsafeMutablePointer<CChar>?) throws -> Value {
    guard let pointer else { throw RemoteError(message: "The transport is unavailable.") }
    defer { cascade_mobile_free(pointer) }
    let bytes = Data(bytesNoCopy: pointer, count: strlen(pointer), deallocator: .none)
    let result = try JSONDecoder().decode(Reply<Value>.self, from: bytes)
    guard let value = result.value else {
        throw RemoteError(message: result.error ?? "Unexpected response from the Mac.", unreachable: result.unreachable ?? false,
                          why: result.why, dropped: result.dropped)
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
        var reach: MacReach?
        var replaces: String?
        var macs: [String: MacReach]?
        var wanted: Bool?
        var offer: String?
        var candidates: [String]?
        var id: String?
        var drops: [Drop]?
    }

    private struct Drop: Encodable, Sendable {
        let at: Int
        let road: String
        let seconds: Int
        let why: String
    }

    private func perform<Value: Decodable & Sendable>(_ request: Request) async throws -> Value {
        try Task.checkCancellation()
        let value: Value = try await send(request)
        try Task.checkCancellation()
        return value
    }

    private func send<Value: Decodable & Sendable>(_ request: Request) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            // Rust runs a bounded synchronous request. Keep it off Swift's cooperative pool.
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    let input = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
                    return try decode(cascade_mobile_request(input))
                })
            }
        }
    }

    func pair(address: String, code: String, label: String, held: [String: String]) async throws -> PairedMac {
        try await perform(Request(op: "pair", address: address, code: code, label: label, held: held))
    }

    func accept(_ link: PairingLink, label: String, replaces: String?) async throws -> String {
        struct Answer: Decodable { let token: String }
        try Task.checkCancellation()
        // Answered even when cancelled just after the Mac said yes: its link is used up by that.
        let answer: Answer = try await send(Request(op: "accept", mac: link.mac(token: link.token), label: label, reach: link.reach, replaces: replaces))
        return answer.token
    }

    func offer(to mac: PairedMac) async throws -> RemoteOffer {
        try await perform(Request(op: "offer", mac: mac))
    }

    func join(_ mac: PairedMac, offer: RemoteOffer, answer: RemoteAnswer) async throws {
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            let _: Bool = try await perform(Request(op: "join", mac: mac, offer: offer.id, candidates: answer.candidates))
        } onCancel: {
            Task.detached { await abandon(offer) }
        }
    }

    func redeem(_ mac: PairedMac, offer: RemoteOffer, answer: RemoteAnswer, label: String, replaces: String?) async throws -> String {
        try Task.checkCancellation()
        // Answered even when cancelled just after the Mac said yes: its invitation is used up by that.
        return try await withTaskCancellationHandler {
            try await send(Request(op: "redeem", mac: mac, label: label, replaces: replaces, offer: offer.id, candidates: answer.candidates))
        } onCancel: {
            Task.detached { await abandon(offer) }
        }
    }

    func abandon(_ offer: RemoteOffer) async {
        let _: Bool? = try? await send(Request(op: "abandon", offer: offer.id))
    }

    func leave(_ id: String) async {
        let _: Bool? = try? await send(Request(op: "leave", id: id))
    }

    func know(_ reach: [String: MacReach]) async throws {
        let _: Bool = try await send(Request(op: "know", macs: reach))
    }

    func reach(_ mac: PairedMac) async throws -> MacReach {
        try await perform(Request(op: "reach", mac: mac))
    }

    func moved() async {
        let _: Bool? = try? await send(Request(op: "moved"))
    }

    func notify(_ mac: PairedMac, wanted: Bool) async throws {
        let _: Bool = try await perform(Request(op: "notifications", mac: mac, wanted: wanted))
    }

    func report(_ drops: [ConnectionDrop], to mac: PairedMac) async throws {
        let told = drops.map { Drop(at: Int($0.at.timeIntervalSince1970), road: $0.road ?? "", seconds: $0.seconds, why: $0.why) }
        let _: Bool = try await perform(Request(op: "drops", mac: mac, drops: told))
    }

    func check(_ mac: PairedMac) async throws {
        let _: Bool = try await perform(Request(op: "check", mac: mac))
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
        try RemoteFeed(request: Request(op: "events", mac: mac), onOverflow: { RemoteChanges(full: true, road: $0.road) })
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
    /// The way the Mac answers by now.
    var road: String?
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

    init(request: some Encodable, onOverflow: (@Sendable (Value) -> Value)? = nil) throws {
        let input = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let (stream, output) = AsyncThrowingStream<Value, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        values = stream
        let receiver = Receiver { pointer in
            guard let pointer else { output.finish(); return }
            do {
                let value: Value = try decode(pointer)
                // Frames are cumulative. A lost invalidation needs a fresh snapshot.
                if case .dropped = output.yield(value), let onOverflow { output.yield(onOverflow(value)) }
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
