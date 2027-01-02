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
    func sessions(on mac: PairedMac) async throws -> SessionSnapshot
    func states(on mac: PairedMac) async throws -> SessionReport
    @MainActor func changes(on mac: PairedMac) throws -> RemoteFeed<RemoteChanges>
    func command(on mac: PairedMac, _ command: SessionCommand) async throws -> CommandReply
    func browserFrame(on mac: PairedMac, _ request: RemoteBrowserRequest) async throws -> RemoteBrowserFrame
    /// A task's tabs or its simulator as they move, on a line of their own.
    @MainActor func line(on mac: PairedMac, task: String, show: RemoteLine.Show) throws -> RemoteLine
    func compose(on mac: PairedMac, request: ComposerRequest) async throws -> ComposerReply
    /// What a task's agent runs on and has used; with what it can switch to when `models`.
    func agent(on mac: PairedMac, task: String, models: Bool) async throws -> SessionAgentReadout
    /// What each agent's plan has used on the Mac.
    func usage(on mac: PairedMac) async throws -> MacUsage
    func chats(on mac: PairedMac) async throws -> [ChatSummary]
    func chat(on mac: PairedMac, thread: String, since: String?, part: ChatPart) async throws -> Transcript
    /// `files` are those `sendFile` took to the Mac before.
    /// `id` is this message's: sent again with it, it is typed once. `was`: what the Mac's draft may be of this device's.
    func sendChat(on mac: PairedMac, target: InputTarget, text: String, files: [UUID], id: UUID, was: [String]) async throws
    func sendFile(on mac: PairedMac, _ piece: FilePiece) async throws
    func transcript(on mac: PairedMac, task: String, since: String?, wait: Int?, part: ChatPart) async throws -> Transcript
    /// What is in one of its steps, for which the transcript has a short row: JSON for the chat view.
    func step(on mac: PairedMac, task: String, step: String) async throws -> String
    func answer(on mac: PairedMac, _ answer: AgentAnswer) async throws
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
        let files: [UUID]
        let id: UUID
        let was: [String]
    }

    private struct Request: Encodable, Sendable {
        let op: String
        var mac: PairedMac?
        var task: String?
        var since: String?
        var wait: Int?
        var last: Int?
        var from: String?
        var lines: Int?
        var address: String?
        var code: String?
        var label: String?
        var held: [String: String]?
        var command: SessionCommand?
        var browser: RemoteBrowserRequest?
        var compose: ComposerRequest?
        var frame: DictationFrame?
        var input: InputRequest?
        var chat: ChatSend?
        var file: FilePiece?
        var reach: MacReach?
        var replaces: String?
        var macs: [String: MacReach]?
        var wanted: Bool?
        var offer: String?
        var candidates: [String]?
        var id: String?
        var drops: [Drop]?
        var show: String?
        var models: Bool?
        var step: String?
        var answer: AgentAnswer?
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
        let told = drops.map { Drop(at: Int($0.at.timeIntervalSince1970), road: $0.road ?? "", seconds: $0.seconds,
                                   why: ($0.unmet.map { "iCloud: \($0) " } ?? "") + $0.why) }
        let _: Bool = try await perform(Request(op: "drops", mac: mac, drops: told))
    }

    func check(_ mac: PairedMac) async throws {
        let _: Bool = try await perform(Request(op: "check", mac: mac))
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

    @MainActor func line(on mac: PairedMac, task: String, show: RemoteLine.Show) throws -> RemoteLine {
        // Each frame is of the one before: none is dropped.
        let feed = try RemoteFeed<RemoteLive>(request: Request(op: "live", mac: mac, task: task, show: show.rawValue), keeps: .unbounded)
        return RemoteLine(told: feed.values, say: { feed.say($0) }, end: { feed.close() })
    }

    func command(on mac: PairedMac, _ command: SessionCommand) async throws -> CommandReply {
        try await perform(Request(op: "command", mac: mac, command: command))
    }

    func chats(on mac: PairedMac) async throws -> [ChatSummary] {
        try await perform(Request(op: "chats", mac: mac))
    }

    func chat(on mac: PairedMac, thread: String, since: String?, part: ChatPart) async throws -> Transcript {
        try await perform(Request(op: "chat", mac: mac, task: thread, since: since, last: part.last, from: part.from, lines: part.lines))
    }

    func browserFrame(on mac: PairedMac, _ request: RemoteBrowserRequest) async throws -> RemoteBrowserFrame {
        try await perform(Request(op: "browser", mac: mac, browser: request))
    }

    func compose(on mac: PairedMac, request: ComposerRequest) async throws -> ComposerReply {
        try await perform(Request(op: "compose", mac: mac, compose: request))
    }

    func agent(on mac: PairedMac, task: String, models: Bool) async throws -> SessionAgentReadout {
        try await perform(Request(op: "agent", mac: mac, task: task, models: models))
    }

    func usage(on mac: PairedMac) async throws -> MacUsage {
        try await perform(Request(op: "usage", mac: mac))
    }

    func answer(on mac: PairedMac, _ answer: AgentAnswer) async throws {
        let _: Bool = try await perform(Request(op: "answer", mac: mac, answer: answer))
    }

    func sendFile(on mac: PairedMac, _ piece: FilePiece) async throws {
        let _: Bool = try await perform(Request(op: "sendFile", mac: mac, file: piece))
    }

    func sendChat(on mac: PairedMac, target: InputTarget, text: String, files: [UUID], id: UUID, was: [String]) async throws {
        let sent: Bool = try await perform(Request(op: "sendChat", mac: mac, chat: .init(target: target, text: text, files: files, id: id, was: was)))
        guard sent else { throw RemoteError(message: "The Mac didn’t confirm delivery. Check Chat before retrying.") }
    }

    func transcript(on mac: PairedMac, task: String, since: String?, wait: Int?, part: ChatPart) async throws -> Transcript {
        try await perform(Request(op: "transcript", mac: mac, task: task, since: since, wait: wait, last: part.last, from: part.from, lines: part.lines))
    }

    func step(on mac: PairedMac, task: String, step: String) async throws -> String {
        try await perform(Request(op: "step", mac: mac, task: task, step: step))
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
    private var handle: OpaquePointer?
    private var onClose: (() -> Void)?

    init(values: AsyncThrowingStream<Value, Error>, onClose: (() -> Void)? = nil) {
        self.values = values
        self.onClose = onClose
    }

    init(request: some Encodable, keeps: AsyncThrowingStream<Value, Error>.Continuation.BufferingPolicy = .bufferingNewest(1),
         onOverflow: (@Sendable (Value) -> Value)? = nil) throws {
        let input = String(decoding: try JSONEncoder().encode(request), as: UTF8.self)
        let (stream, output) = AsyncThrowingStream<Value, Error>.makeStream(bufferingPolicy: keeps)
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

    func say(_ word: some Encodable) {
        guard let handle, let word = try? JSONEncoder().encode(word) else { return }
        cascade_stream_send(handle, String(decoding: word, as: UTF8.self))
    }

    func close() {
        if let handle { cascade_stream_close(handle) }
        handle = nil
        onClose?()
        onClose = nil
    }

    isolated deinit { close() }
}

extension RemoteServing {
    /// What a draft on `mac` is read and edited through.
    func draft(on mac: PairedMac) -> DraftSync.Input {
        { request in try await self.input(on: mac, request: request) }
    }
}
