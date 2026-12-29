import AVFoundation
import CascadeBackendFFI
import Observation

@Observable @MainActor final class DictationService {
    static let shared = DictationService()
    weak var api: APIClient?
    weak var voice: VoiceControl?

    // Live calls never persist the phrase listener preference. Only the Mac mic is shared.
    var localMicrophoneInUse: Bool { voice?.listens == true || voice?.call.active == true }

    private var sessions: [String: Recognition] = [:]

    /// Writes down a recording, given as its AAC packets: Codex, and a test's own words in a test.
    @ObservationIgnored lazy var transcribe: Recognition.Transcribe = { [weak self] packets in
        guard let api = self?.api else { throw DictationFailure("The Mac backend is unavailable.") }
        return try await Recognition.transcribe(packets, api: api)
    }

    var resolve: (InputTarget) -> SessionInput? = { _ in nil }
    var sendChat: (InputTarget, String, [ChatAttachment], [String]?) async throws -> Void = { _, _, _, _ in throw PtyError.closed }
    /// The messages last sent for a device, by its own names for them: one whose answer was lost is asked for again, and typed once.
    private var delivered: [(id: UUID, sending: Task<Void, any Error>)] = []
    /// The words each device took last, for one that did not hear them.
    private var consumed: [String: (id: UUID, reply: String)] = [:]
    var compose: (ComposerRequest) async throws -> ComposerReply = { _ in throw PtyError.closed }

    struct ChatSend: Codable, Sendable {
        let target: InputTarget
        let text: String
        /// Sent before it, piece by piece.
        let files: [UUID]?
        var id: UUID?
        var was: [String]?
    }

    func send(_ chat: ChatSend, client: String) async throws {
        if let id = chat.id, let known = delivered.first(where: { $0.id == id }) { return try await known.sending.value }
        let files = try RemoteFiles.shared.attachments(chat.files ?? [], client: client)
        let sending = Task { try await sendChat(chat.target, chat.text, files, chat.was) }
        if let id = chat.id { delivered = delivered.suffix(31) + [(id, sending)] }
        try await sending.value
    }

    /// `input`, and a read held until the draft is another than the device has.
    func read(_ request: InputRequest, client: String) async throws -> String {
        if let seen = request.seen, let wait = request.wait, request.recording == nil, request.replacement == nil,
           request.target.mode == .chat, let input = resolve(request.target) {
            input.restore(seen)
            // Within what the device waits for any answer (`client::EXCHANGE`).
            await input.changed(from: seen, within: .seconds(min(max(wait, 0), 10)))
        }
        return try input(request, client: client)
    }

    private struct Envelope: Decodable {
        let input: InputRequest?
        let frame: DictationFrame?
        let delivery: DictationSend?
        let chat: ChatSend?
        let compose: ComposerRequest?
        let file: FilePiece?
    }

    func deliver(_ request: DictationSend, client: String) async throws {
        guard let input = resolve(request.target) else { throw DictationFailure("This session is no longer running.") }
        try await input.deliver(request, client: client)
    }

    func input(_ request: InputRequest, client: String) throws -> String {
        guard let input = resolve(request.target) else { throw DictationFailure("This session is no longer running.") }
        if let id = request.recording {
            if request.consume, let last = consumed[client], last.id == id { return last.reply }
            guard let session = sessions[client], session.id == id, session.target == request.target,
                  session.destination === input, !request.consume || session.finished else {
                throw DictationFailure("The recording ended.")
            }
            if session.sharedVersion != nil { input.keepSharing() }
            if let next = request.replacement, request.previous == session.text { session.text = next }
            let text = session.text
            if session.finished && request.consume {
                if session.wantsSend, !session.needsReview, let process = session.process {
                    input.pending = .init(client: client, recording: id, target: request.target,
                                          destination: process, sharedVersion: session.sharedVersion)
                }
                remove(session, client: client)
                var reply = text
                if request.includeReview == true {
                    let result = DictationResult(text: text, needsReview: session.needsReview, failure: session.failure)
                    reply = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
                }
                consumed[client] = (id, reply)
                return reply
            }
            return text
        }
        let text = try input.exchange(request)
        guard request.numbered == true, request.target.mode == .chat else { return text }
        return String(decoding: try JSONEncoder().encode(input.shared), as: UTF8.self)
    }

    static func local(_ frame: DictationFrame) async throws -> String {
        try await shared.exchange(frame, client: "local")
    }

    nonisolated static func register(_ backend: OpaquePointer) {
        cascade_backend_dictation(backend) { ticket, client, body, count in
            guard let client, let body else {
                cascade_dictation_reply(ticket, 0, "Invalid request.")
                return
            }
            let data = Data(bytes: body, count: count)
            let owner = "paired/" + String(cString: client)
            Task { @MainActor in
                do {
                    let text: String
                    let envelope = try JSONDecoder().decode(Envelope.self, from: data)
                    if let request = envelope.input {
                        text = try await DictationService.shared.read(request, client: owner)
                    } else if let request = envelope.compose {
                        let result = try await DictationService.shared.compose(request)
                        text = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
                    } else if let chat = envelope.chat {
                        try await DictationService.shared.send(chat, client: owner)
                        text = ""
                    } else if let piece = envelope.file {
                        try RemoteFiles.shared.take(piece, client: owner)
                        text = ""
                    } else if let delivery = envelope.delivery {
                        try await DictationService.shared.deliver(delivery, client: owner)
                        text = ""
                    } else if let frame = envelope.frame {
                        _ = try await DictationService.shared.exchange(frame, client: owner)
                        text = ""
                    } else {
                        throw DictationFailure("Invalid dictation request.")
                    }
                    cascade_dictation_reply(ticket, 1, text)
                } catch {
                    cascade_dictation_reply(ticket, 0, error.localizedDescription)
                }
            }
        }
    }

    func exchange(_ frame: DictationFrame, client: String) async throws -> String {
        if frame.action == .startAAC {
            guard frame.sequence == 0, frame.packets.isEmpty else { throw DictationFailure("Invalid dictation start.") }
            consumed[client] = nil
            if let current = sessions[client] {
                // Asked again by a device that did not hear the first was taken.
                if current.id == frame.id, current.sequence == 0, current.ready { return "" }
                guard current.id != frame.id else { throw DictationFailure("Dictation already started.") }
                remove(current, client: client)
            }
            guard sessions.count < 4 || client == "local" else { throw DictationFailure("The Mac is busy transcribing.") }
            let session = try Recognition(id: frame.id, target: frame.target, transcribe: transcribe)
            if client != "local" {
                guard let target = frame.target, let input = resolve(target) else { throw DictationFailure("Select a live session.") }
                guard input.recording == nil else { throw DictationFailure("Another device is dictating here.") }
                input.pending = nil
                if target.mode == .terminal, frame.shareTerminal == true {
                    session.sharedVersion = input.version
                    input.keepSharing()
                }
                input.recording = session
                session.destination = input
            }
            sessions[client] = session
            expire(session, client: client)
            do {
                if frame.target?.mode == .terminal {
                    // An unidentified process may receive a preview, never a
                    // submission. A missing destination leaves the draft on iOS.
                    session.process = try? await session.destination?.terminal?.draftDestination()
                    guard sessions[client] === session else { throw CancellationError() }
                }
                session.ready = true
                return ""
            } catch {
                remove(session, client: client)
                throw error
            }
        }
        guard let session = sessions[client], session.id == frame.id else {
            throw DictationFailure("Dictation expired. Start again.")
        }
        if frame.action == .cancel {
            remove(session, client: client)
            return ""
        }
        if let target = session.target {
            guard frame.target == target, let destination = session.destination, resolve(target) === destination else {
                remove(session, client: client)
                throw DictationFailure("The terminal changed. Start again.")
            }
        }
        // A piece whose answer was lost comes again, and is taken once.
        if frame.sequence == session.sequence {
            if frame.action == .audio, session.ready { return session.text }
            if frame.action == .finish, let ending = session.ending {
                do { return try await ending.value } catch {
                    if let written = (error as? DictationFailure)?.written, !written.isEmpty { return written }
                    throw error
                }
            }
        }
        guard session.ready, session.sequence + 1 == frame.sequence else {
            throw DictationFailure("Out-of-order dictation audio. Start again.")
        }
        session.sequence += 1
        if frame.action == .finish { session.ready = false }
        if frame.action == .audio || !frame.packets.isEmpty {
            try session.append(frame.packets)
        }
        if frame.action == .audio {
            expire(session, client: client)
            return session.text
        }
        session.wantsSend = frame.wantsSend == true
        session.expiry?.cancel()
        do {
            let ending = Task { try await session.finish() }
            session.ending = ending
            let text = try await ending.value
            guard sessions[client] === session else { throw CancellationError() }
            if client == "local" { remove(session, client: client) }
            else {
                session.finished = true
                expire(session, client: client)
            }
            return text
        } catch {
            // A device asks for the words once this is answered: what was written is there to be had, with why
            // there is no more of it.
            if client != "local", sessions[client] === session,
               let failure = error as? DictationFailure, let written = failure.written, !written.isEmpty {
                session.failure = failure.localizedDescription
                session.finished = true
                expire(session, client: client)
                return written
            }
            remove(session, client: client)
            throw error
        }
    }

    /// Release a recognizer even when a phone leaves the network mid-sentence.
    private func expire(_ session: Recognition, client: String) {
        session.expiry?.cancel()
        session.expiry = Task { [weak self, weak session] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            if let session { self?.remove(session, client: client) }
        }
    }

    private func remove(_ session: Recognition, client: String) {
        if sessions[client] === session { sessions[client] = nil }
        if session.destination?.recording === session { session.destination?.recording = nil }
        session.close()
    }
}

/// One recording, written down by Codex alone. It writes only what is finished, so the words come a phrase
/// at a time, each sent at the pause that ends it, and at the end only what no phrase has covered is waited for.
@Observable @MainActor final class Recognition {
    typealias Transcribe = @MainActor @Sendable ([Data]) async throws -> String

    let id: UUID
    let target: InputTarget?
    weak var destination: SessionInput?
    var process: TerminalSession.DraftDestination?
    var sharedVersion: UUID?
    var wantsSend = false
    var finished = false
    private var draft = DictationDraft()
    /// Why some of it could not be written, when the rest was.
    var failure: String?
    var needsReview: Bool { draft.needsReview || failure != nil }
    var text: String {
        get { draft.text }
        set { if ready { draft.edit(newValue) } }
    }
    var sequence = 0
    var ready = false
    var expiry: Task<Void, Never>?
    /// The last of it being written.
    var ending: Task<String, any Error>?
    private let transcribe: Transcribe
    private let decoder: DictationAACDecoder
    @ObservationIgnored private var gate = Recognition.pauses
    /// Where the phrase being said starts, and the ones that ended and are still to be written. None is
    /// longer than `most`, and the silence between them is in none.
    @ObservationIgnored private var start = 0
    @ObservationIgnored private var pieces = [Range<Int>]()
    /// Since `start`: whether the gate heard a voice, and how many packets were louder than the room.
    @ObservationIgnored private var voiced = false
    @ObservationIgnored private var loud = 0
    /// The room at its quietest, in these ten seconds and the ten before. The gate's own floor rises with a
    /// voice, and would hide a soft one after it.
    @ObservationIgnored private var quietest: (now: Float, before: Float) = (1, 1)
    @ObservationIgnored private var heard = ""
    @ObservationIgnored private var writing: Task<Void, Never>?
    @ObservationIgnored private var last = [Task<String, any Error>]()
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var refusal: (any Error)?
    @ObservationIgnored private var retrying: Task<Void, Never>?
    /// How long a phrase that failed is left before it is asked for again, longer each time.
    private let patience: Duration
    /// How long the end is waited for. The paired listener gives up at 65 seconds (`remote/dictation.rs`).
    private let deadline: Duration

    /// The longest piece written at once, 20 seconds: Codex is given 30 to answer.
    private static let most = 20 * 16_000 / DictationAAC.frames
    /// With the waits between them, a quarter of a minute without an answer.
    private static let tries = 4
    /// A second, kept of a silence.
    private static let lead = 16_000 / DictationAAC.frames

    /// A pause ends a phrase; a voice that runs on is cut where it takes a breath.
    private static var pauses: VoiceGate {
        var gate = VoiceGate()
        gate.hangover = 0.5
        gate.longest = 10
        gate.breath = 0.25
        gate.splits = true
        return gate
    }

    init(id: UUID, target: InputTarget?, patience: Duration = .seconds(2), deadline: Duration = .seconds(55),
         transcribe: @escaping Transcribe) throws {
        self.id = id
        self.patience = patience
        self.deadline = deadline
        self.target = target
        self.transcribe = transcribe
        decoder = try DictationAACDecoder()
    }

    func append(_ packets: [Data]) throws {
        let before = decoder.packets.count
        let pcm = try decoder.append(packets)
        let size = DictationAAC.frames * 2
        for index in packets.indices {
            let rms = Self.loudness(pcm.dropFirst(index * size).prefix(size))
            listen(rms, end: before + index + 1)
        }
        writePhrase()
        // Codex is not answering: better told now than after all has been said.
        if ready, failures >= Self.tries, let refusal { throw refusal }
    }

    /// Takes the packet before `end`, this loud. What the gate takes for a voice is always written, and so is
    /// what was louder than the room for a fifth of a second; the room itself is not.
    private func listen(_ rms: Float, end: Int) {
        let step = gate.step(rms: rms, seconds: Double(DictationAAC.frames) / 16_000)
        // A microphone starts with nothing, which is not the room.
        if end > Self.lead {
            if end % (Self.lead * 10) == 0 { quietest = (1, quietest.now) }
            quietest.now = min(quietest.now, rms)
        }
        // A room swings to nearly three times its quietest. In the first seconds a voice may be all there was to
        // learn it from, and no room is louder than a hundredth.
        let room = max(0.001, min(quietest.now, quietest.before) * 3)
        if rms > (end <= Self.lead * 10 ? min(0.01, room) : room) { loud += 1 }
        // A voice after a long wait starts its own piece, or it would be cut where the wait makes it too long.
        if step == .began, end - start > Self.lead * 5 {
            let before = end - Self.lead
            if loud > 4 { pieces.append(start..<before) }
            begin(at: before)
        }
        if gate.speaking { voiced = true }
        let said = voiced || loud > 2
        if step == .ended || said && end - start >= Self.most {
            pieces.append(start..<end)
            begin(at: end)
        } else if !voiced && loud == 0 || end - start >= Self.most {
            begin(at: max(start, end - Self.lead))
        }
    }

    private func begin(at packet: Int) {
        start = packet
        voiced = false
        loud = 0
    }

    /// One at a time: phrases that end meanwhile go together in the next.
    private func writePhrase() {
        guard writing == nil, retrying == nil, ready, failures < Self.tries, let next = nextPieces() else { return }
        let packets = sound(of: next)
        writing = Task { [weak self, transcribe] in
            let answer: Result<String, any Error>
            do { answer = .success(try await transcribe(packets)) } catch { answer = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            writing = nil
            switch answer {
            case .success(let words):
                failures = 0
                take(words)
                writePhrase()
            case .failure(let error):
                failures += 1
                refusal = error
                pieces.insert(contentsOf: next, at: 0)
                retry()
            }
        }
    }

    private func retry() {
        let wait = patience * (1 << (failures - 1))
        retrying = Task { [weak self] in
            guard (try? await Task.sleep(for: wait)) != nil, let self else { return }
            retrying = nil
            writePhrase()
        }
    }

    /// The next to write, with as many of those after it as go in one, without the silence between them.
    private func nextPieces() -> [Range<Int>]? {
        var length = 0
        let taken = pieces.prefix { length += $0.count; return length <= Self.most }
        // One is never too long, but for the packet or two its cut may be late by.
        let next = taken.isEmpty ? Array(pieces.prefix(1)) : Array(taken)
        pieces.removeFirst(next.count)
        return next.isEmpty ? nil : next
    }

    private func sound(of pieces: [Range<Int>]) -> [Data] { pieces.flatMap { decoder.packets[$0] } }

    private func take(_ words: String) {
        heard = Self.joining(heard, DictationCapture.singleLine(words))
        draft.receive(heard)
    }

    /// The words of it all. What is being written is waited for, with what was said since written beside it.
    func finish() async throws -> String {
        let end = ContinuousClock.now + deadline
        retrying?.cancel()
        retrying = nil
        let count = decoder.packets.count
        if voiced || loud > 0, count > start { pieces.append(start..<count) }
        begin(at: count)
        var asked = [Task<String, any Error>]()
        while let next = nextPieces() { asked.append(ask(next, after: asked.dropLast().last, until: end)) }
        last = asked
        var failure: (any Error)?
        if let writing {
            do { _ = try await answer(Task { await writing.value; return "" }, by: end) } catch { failure = error }
            // It may have failed: it comes before the rest.
            var again = [Task<String, any Error>]()
            while expiry != nil, let next = nextPieces() { again.append(ask(next, after: again.last, until: end)) }
            asked = again + asked
            last = asked
        }
        var missing = failure != nil
        for task in asked {
            guard expiry != nil else { throw CancellationError() }
            do {
                let words = try await answer(task, by: end)
                guard expiry != nil else { throw CancellationError() }
                // Words after some that are missing must not read as if they followed the ones before.
                if missing { take("[…]") }
                missing = false
                take(words)
            } catch {
                guard expiry != nil else { throw CancellationError() }
                missing = true
                failure = failure ?? error
            }
        }
        guard expiry != nil else { throw CancellationError() }
        stopWriting()
        if let failure { throw DictationFailure(failure.localizedDescription, written: draft.text) }
        guard !heard.isEmpty else { throw DictationFailure.silence }
        return draft.text
    }

    /// Asked twice while there is time, before it is given up: the sound is kept nowhere else. Each is a Codex
    /// of its own, so it waits for one `before` it: two are asked at a time.
    private func ask(_ next: [Range<Int>], after before: Task<String, any Error>?, until end: ContinuousClock.Instant) -> Task<String, any Error> {
        let packets = sound(of: next)
        return Task { [transcribe] in
            _ = await before?.result
            try Task.checkCancellation()
            do { return try await transcribe(packets) } catch {
                try Task.checkCancellation()
                guard ContinuousClock.now < end else { throw error }
                return try await transcribe(packets)
            }
        }
    }

    /// What `task` gives, if it does by `end`. A request goes on when it is cancelled, so it is left, not awaited.
    private func answer(_ task: Task<String, any Error>, by end: ContinuousClock.Instant) async throws -> String {
        let (answers, answer) = AsyncThrowingStream<String, any Error>.makeStream()
        let waiting = Task {
            do { answer.yield(try await task.value); answer.finish() } catch { answer.finish(throwing: error) }
        }
        let clock = Task {
            guard (try? await Task.sleep(until: end)) != nil else { return }
            answer.finish(throwing: DictationFailure("GPT-6.3 Astra took too long to answer."))
        }
        defer { waiting.cancel(); clock.cancel() }
        for try await words in answers { return words }
        throw CancellationError()
    }

    func close() {
        expiry?.cancel()
        expiry = nil
        stopWriting()
    }

    private func stopWriting() {
        writing?.cancel()
        writing = nil
        retrying?.cancel()
        retrying = nil
        for task in last { task.cancel() }
        last = []
    }

    static func transcribe(_ packets: [Data], api: APIClient) async throws -> String {
        let url = try await DictationAACDecoder.recording(packets)
        defer { try? FileManager.default.removeItem(at: url) }
        try Task.checkCancellation()
        struct Request: Encodable { let audio: String; let fast: Bool }
        struct Reply: Decodable { let error: String?; let text: String? }
        let request = Request(audio: url.path, fast: VoiceControl.fast)
        let (data, status) = try await api.post(Routes.VOICE_TRANSCRIBE, json: JSONEncoder().encode(request), timeout: 65)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard status == 200, let text = reply.text else {
            throw DictationFailure(reply.error ?? "GPT-6.3 Astra could not transcribe the recording.")
        }
        return text
    }

    /// Chinese and Japanese are written with no space between phrases.
    static func joining(_ text: String, _ next: String) -> String {
        guard let last = text.unicodeScalars.last, let first = next.unicodeScalars.first else { return text + next }
        let spaceless = { (scalar: Unicode.Scalar) in
            (0x2E80...0x9FFF).contains(scalar.value) || (0xF900...0xFAFF).contains(scalar.value) || (0xFF00...0xFFEF).contains(scalar.value)
        }
        return text + (spaceless(last) || spaceless(first) ? "" : " ") + next
    }

    private static func loudness(_ pcm: Data) -> Float {
        pcm.withUnsafeBytes { raw in
            var sum: Float = 0
            for offset in stride(from: 0, to: raw.count - 1, by: 2) {
                let sample = Float(raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)) / 32_768
                sum += sample * sample
            }
            return (sum / Float(max(raw.count / 2, 1))).squareRoot()
        }
    }
}
