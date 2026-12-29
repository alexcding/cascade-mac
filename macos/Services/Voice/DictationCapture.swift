import AVFoundation
import Foundation
import Observation
#if os(iOS)
import UIKit
#endif

/// A distinct start action prevents an old Mac from interpreting AAC as PCM.
/// Audio uploads only receive an acknowledgement. Finish includes the encoder tail.
struct DictationFrame: Codable, Sendable {
    enum Action: String, Codable { case startAAC, audio, finish, cancel }
    let id: UUID
    let sequence: Int
    let action: Action
    var target: InputTarget?
    var packets: [Data] = []
    var shareTerminal: Bool?
    var wantsSend: Bool?
}

struct InputTarget: Codable, Hashable, Sendable {
    enum Mode: String, Codable { case chat, terminal }
    let task: String
    let run: String
    let mode: Mode
}

/// A snapshot read, or a conditional edit of that snapshot. Input has no
/// audio, and changing it never submits a message or sends a key.
struct InputRequest: Codable, Sendable {
    let target: InputTarget
    var recording: UUID?
    var consume = false
    /// Opt in to the final transcript with correction status on the text channel.
    var includeReview: Bool?
    var shareTerminal: Bool?
    var previous: String?
    var replacement: String?
    /// The draft the reader has, and the seconds it is held until there is another. A Mac that knows of neither answers at once.
    var seen: String?
    var wait: Int?
    /// The edit is made whatever the draft is by now, and answered as a `SharedDraft`. An older Mac looks at `previous` instead.
    var numbered: Bool?
}

/// Waits until what `read` reads changes, at most until `until`.
@MainActor func waitForChange(until: ContinuousClock.Instant, of read: () -> Void) async {
    let (news, tell) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    withObservationTracking(read) { tell.yield(()) }
    let clock = Task {
        try? await Task.sleep(until: until)
        tell.yield(())
    }
    defer { clock.cancel() }
    for await _ in news { return }
}

/// A one-shot submission, separate from both draft edits and audio uploads.
struct DictationSend: Codable, Sendable {
    let target: InputTarget
    let recording: UUID
    let line: String
    let shared: Bool
}

struct DictationResult: Codable, Sendable {
    let text: String
    let needsReview: Bool
    /// Why there is no more of it, when some could not be written.
    var failure: String?
}

/// Preserve what the person corrected. Only the part spoken after that
/// edit keeps changing as recognition revises its prediction.
struct DictationDraft {
    private(set) var text = ""
    private var hypothesis = ""
    private(set) var needsReview = false
    private var edited: (source: String, replacement: String)?
    var editBase: String? { edited == nil || needsReview ? nil : hypothesis }

    mutating func edit(_ value: String) {
        guard text != value else { return }
        needsReview = false
        text = value
        edited = (hypothesis, value)
    }

    mutating func receive(_ next: String) {
        // A later hypothesis or a late acknowledgement cannot resolve
        // a conflict on the person's behalf. Only a new edit can do that.
        hypothesis = next
        guard let edited else { text = next; return }
        // After a deletion the original phrase also starts with the shortened
        // text. That alone is not an acknowledgement of the edit.
        if !edited.source.hasPrefix(edited.replacement), !edited.replacement.isEmpty,
           next.hasPrefix(edited.replacement) {
            text = next
        } else if next.hasPrefix(edited.source) {
            let tail = next.dropFirst(edited.source.count)
            let gap = edited.source.isEmpty && !edited.replacement.isEmpty && !tail.isEmpty ? " " : ""
            text = edited.replacement + gap + tail
        } else {
            // Align graphemes, ignoring punctuation, case and word boundaries.
            // Keep original indices so the continuation retains its spacing.
            var remaining = next[...]
            for character in edited.source where !character.isWhitespace && !character.isPunctuation {
                let candidate = remaining.drop(while: { $0.isWhitespace || $0.isPunctuation })
                guard let first = candidate.first, first.lowercased() == character.lowercased() else {
                    // An unrecognizable revision has no safe cut point. Preserve
                    // both versions and leave submission to the person.
                    needsReview = true
                    text = [edited.replacement, next].filter { !$0.isEmpty }.joined(separator: " ")
                    return
                }
                remaining = candidate.dropFirst()
            }
            text = edited.replacement + remaining
        }
    }
}

struct DictationFailure: LocalizedError {
    let errorDescription: String?
    /// Nothing was said, rather than something going wrong.
    private(set) var silent = false
    /// What was written before it went wrong.
    let written: String?
    init(_ message: String, written: String? = nil) {
        errorDescription = message
        self.written = written
    }

    static var silence: DictationFailure {
        var failure = DictationFailure("No speech was detected. Try again.")
        failure.silent = true
        return failure
    }
}

/// How loud the last seconds were, a bar for every twentieth of one, for the wave drawn while recording.
struct DictationWave: Equatable {
    static let rate = 20.0
    private static let samplesPerBar = 800, kept = 400
    private(set) var bars: [Float] = []
    /// How many there were in all: only the last are kept.
    private(set) var said = 0
    /// How many bars the last piece of sound brought, and when: they are drawn as they were said, not at once.
    private(set) var arrived = 0
    private(set) var at = Date.distantPast
    private var sum: Float = 0
    private var count = 0

    /// 16 kHz mono samples, 16 bits each.
    mutating func append(_ bytes: Data, at time: Date = .now) {
        arrived = 0
        at = time
        bytes.withUnsafeBytes { raw in
            for offset in stride(from: 0, to: raw.count - 1, by: 2) {
                let sample = Float(raw.loadUnaligned(fromByteOffset: offset, as: Int16.self)) / 32_768
                sum += sample * sample
                count += 1
                guard count == Self.samplesPerBar else { continue }
                bars.append(Self.level(rms: (sum / Float(count)).squareRoot()))
                arrived += 1
                said += 1
                (sum, count) = (0, 0)
            }
        }
        if bars.count > Self.kept { bars.removeFirst(bars.count - Self.kept) }
    }

    /// A quiet room is flat and a close voice full.
    private static func level(rms: Float) -> Float {
        guard rms > 0 else { return 0 }
        return max(0, min(1, (20 * log10(rms) + 55) / 40))
    }

    /// How many of the newest bars are still to be shown at `time`.
    func behind(at time: Date) -> Double {
        max(0, Double(arrived) - max(0, time.timeIntervalSince(at)) * Self.rate)
    }
}

/// One converter per tap, used only from the tap's serial audio callback.
/// No engine-owned buffers escape the callback.
private final class DictationTap: @unchecked Sendable {
    private(set) var converter: AVAudioConverter
    let output: AsyncThrowingStream<Data, Error>.Continuation

    init(format: AVAudioFormat, output: AsyncThrowingStream<Data, Error>.Continuation) throws {
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw DictationFailure("No microphone is available.")
        }
        self.converter = converter
        self.output = output
    }

    func receive(_ buffer: AVAudioPCMBuffer, _: AVAudioTime) {
        guard buffer.frameLength > 0 else { return }
        // Another microphone, on an engine that went on running.
        if buffer.format != converter.inputFormat, let next = AVAudioConverter(from: buffer.format, to: converter.outputFormat) { converter = next }
        let count = AVAudioFrameCount(Double(buffer.frameLength) * 16_000 / converter.inputFormat.sampleRate) + 64
        guard buffer.format == converter.inputFormat,
              let converted = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: count),
              let samples = converted.int16ChannelData?[0] else {
            output.finish(throwing: DictationFailure("The microphone changed. Start dictation again."))
            return
        }
        var supplied = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if let error { output.finish(throwing: error); return }
        guard converted.frameLength > 0 else { return }
        if case .dropped = output.yield(Data(bytes: samples, count: Int(converted.frameLength) * 2)) {
            output.finish(throwing: DictationFailure("Transcription fell behind. Check the connection and try again."))
        }
    }
}

/// Sends a recording on, in order, while it is made. What is said while a piece is on its way goes with the next one,
/// so a slow network never falls further behind.
@MainActor private final class DictationUpload {
    /// What the Mac takes at once (`DictationAACDecoder.append`).
    private static let most = 16
    private let id: UUID
    private let exchange: DictationCapture.Exchange
    private let accepted: () -> Void
    private let heard: (String) -> Void
    private var sequence = -1
    private var waiting = [Data]()
    private var sending: Task<Void, Never>?
    private var failure: (any Error)?

    init(id: UUID, exchange: @escaping DictationCapture.Exchange, accepted: @escaping () -> Void, heard: @escaping (String) -> Void) {
        self.id = id
        self.exchange = exchange
        self.accepted = accepted
        self.heard = heard
        send()
    }

    func add(_ packets: [Data]) throws {
        if let failure { throw failure }
        waiting += packets
        if sending == nil, !waiting.isEmpty { send() }
    }

    func finish(_ tail: [Data]) async throws -> String {
        await sending?.value
        if let failure { throw failure }
        try Task.checkCancellation()
        return try await ask(.finish, tail)
    }

    func cancel() {
        sending?.cancel()
        Task {
            await sending?.value
            _ = try? await ask(.cancel)
        }
    }

    private func send() {
        sending = Task {
            defer { sending = nil }
            do {
                if sequence < 0 {
                    _ = try await ask(.startAAC)
                    try Task.checkCancellation()
                    accepted()
                }
                while !waiting.isEmpty {
                    let batch = Array(waiting.prefix(Self.most))
                    waiting.removeFirst(batch.count)
                    let words = try await ask(.audio, batch)
                    try Task.checkCancellation()
                    if !words.isEmpty { heard(words) }
                }
            } catch { failure = error }
        }
    }

    private func ask(_ action: DictationFrame.Action, _ packets: [Data] = []) async throws -> String {
        sequence += 1
        return try await exchange(.init(id: id, sequence: sequence, action: action, packets: packets))
    }
}

@Observable @MainActor final class DictationCapture {
    typealias Exchange = @MainActor @Sendable (DictationFrame) async throws -> String
    enum Phase { case idle, preparing, listening, finishing }
    private(set) var phase = Phase.idle
    private var draft = DictationDraft()
    private(set) var recordingID: UUID?
    private var accepted = false
    /// The recording whose words so far can be asked for: the Mac has taken it.
    var previewID: UUID? { phase == .listening && accepted ? recordingID : nil }
    private(set) var wave = DictationWave()
    /// Told each time what was heard changes the words, for a field that shows them as they are said.
    @ObservationIgnored var onPreview: ((String) -> Void)?
    /// Nothing was said: true when that is no failure to tell of.
    @ObservationIgnored var onSilence: (() -> Bool)?
    var editBase: String? { draft.editBase }
    func receivePreview(_ text: String, acknowledging proposed: String? = nil) {
        if !draft.needsReview, text == proposed, preview == proposed { draft = DictationDraft() }
        draft.receive(text)
    }
    private(set) var shouldSend = false
    private(set) var requiresReview = false
    /// Off once the recording failed or needs a look: its words are kept, and a late Send does not send them.
    private(set) var sendable = true
    func requireReview(_ reason: String? = nil) {
        requiresReview = true
        sendable = false
        shouldSend = false
        failure = reason ?? "The transcript changed. Review both versions before sending."
    }
    var preview: String {
        get { draft.text }
        set { draft.edit(newValue) }
    }
    var failure: String?
    var active: Bool { phase != .idle }
    var status: String {
        switch phase {
        case .idle: ""
        case .preparing: "Preparing dictation…"
        case .listening: preview.isEmpty ? "Listening…" : preview
        case .finishing: preview.isEmpty ? "Transcribing…" : preview
        }
    }

    @ObservationIgnored private var work: Task<Void, Never>?
    private let microphone: any DictationMicrophone
    @ObservationIgnored private var limit: Task<Void, Never>?
    private static weak var current: DictationCapture?

    init(microphone: (any DictationMicrophone)? = nil) {
        self.microphone = microphone ?? SystemDictationMicrophone()
    }

    func start(exchange: @escaping Exchange, prepare: @escaping @MainActor () async throws -> Void = {},
               insert: @escaping @MainActor (String) async throws -> Void) {
        guard !active else { return }
        Self.current?.cancel()
        Self.current = self
        failure = nil
        requiresReview = false
        sendable = true
        draft = DictationDraft()
        wave = DictationWave()
        shouldSend = false
        phase = .preparing
        let id = UUID()
        recordingID = id
        work = Task {
            var upload: DictationUpload?
            do {
                try await prepare()
                try Task.checkCancellation()
                let allowed = await microphone.permission()
                try Task.checkCancellation()
                guard allowed else { throw DictationFailure("Allow Cascade to use the microphone in Settings.") }
                let encoder = try DictationAACEncoder()
                // Listens while the Mac is asked, so nothing said meanwhile is lost.
                let sending = DictationUpload(id: id, exchange: exchange, accepted: { [weak self] in self?.accepted = true }) { [weak self] words in
                    guard let self else { return }
                    draft.receive(words)
                    onPreview?(preview)
                }
                upload = sending
                let stream = try microphone.start()
                phase = .listening
                limit = Task {
                    try? await Task.sleep(for: .seconds(DictationAAC.longest))
                    if !Task.isCancelled { finish() }
                }
                for try await bytes in stream {
                    try Task.checkCancellation()
                    wave.append(bytes)
                    try sending.add(await encoder.encode(bytes))
                }
                try Task.checkCancellation()
                // The microphone was taken, by a call: what was said is kept.
                if phase == .listening { finish() }
                let tail = try await encoder.encode(Data(), finishing: true)
                let text = try await sending.finish(tail)
                try Task.checkCancellation()
                upload = nil
                guard !Self.singleLine(text).isEmpty else { throw DictationFailure.silence }
                draft.receive(text)
                if draft.needsReview, !requiresReview { requireReview() }
                let words = Self.singleLine(draft.text)
                guard !words.isEmpty else { throw DictationFailure.silence }
                try await insert(words)
            } catch {
                upload?.cancel()
                if !Task.isCancelled, let written = (error as? DictationFailure)?.written, !written.isEmpty { draft.receive(written) }
                let silent = (error as? DictationFailure)?.silent == true && preview.isEmpty
                if !Task.isCancelled, !(silent && onSilence?() == true) {
                    sendable = false
                    failure = error.localizedDescription
                    // A failed final pass keeps a usable preview for review.
                    if upload != nil, !preview.isEmpty {
                        if draft.needsReview { requireReview() }
                        shouldSend = false
                        try? await insert(Self.singleLine(preview))
                    }
                }
            }
            if !Task.isCancelled { reset() }
        }
    }

    static func singleLine(_ words: String) -> String {
        words.components(separatedBy: .controlCharacters.union(.whitespacesAndNewlines))
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Composer carets are UTF-16 offsets, including attachment placeholders.
    static func inserting(_ words: String, into draft: String, at cursor: Int?) -> (text: String, caret: Int) {
        let range = NSRange(location: cursor ?? draft.utf16.count, length: 0)
        let point = Range(range, in: draft)?.lowerBound ?? draft.endIndex
        let before = draft[..<point], after = draft[point...]
        let prefix = before.last?.isWhitespace == false ? " " : ""
        let suffix = after.first?.isWhitespace == false && after.first?.isPunctuation == false ? " " : ""
        let head = String(before) + prefix + words
        return (head + suffix + after, head.utf16.count)
    }

    func finish(send: Bool = false) {
        // Send pressed while the last words are being written still sends them.
        if phase == .finishing, send, sendable { shouldSend = true }
        guard phase == .listening else { return }
        shouldSend = send
        phase = .finishing
        stopMicrophone()
    }

    func cancel() {
        work?.cancel()
        reset()
        failure = nil
    }

    private func reset() {
        stopMicrophone()
        work = nil
        recordingID = nil
        accepted = false
        phase = .idle
        draft = DictationDraft()
        shouldSend = false
        if Self.current === self { Self.current = nil }
    }

    private func stopMicrophone() {
        limit?.cancel()
        limit = nil
        microphone.stop()
    }
}

@MainActor protocol DictationMicrophone: AnyObject {
    func permission() async -> Bool
    func start() throws -> AsyncThrowingStream<Data, Error>
    func stop()
}

@MainActor private final class SystemDictationMicrophone: DictationMicrophone {
    private var engine: AVAudioEngine?
    private var output: AsyncThrowingStream<Data, Error>.Continuation?
    private var changes: Task<Void, Never>?
    #if os(iOS)
    private var interruption: Task<Void, Never>?
    #endif

    func permission() async -> Bool {
        #if os(iOS)
        await AVAudioApplication.requestRecordPermission()
        #else
        await AVCaptureDevice.requestAccess(for: .audio)
        #endif
    }

    func start() throws -> AsyncThrowingStream<Data, Error> {
        #if os(iOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement)
        try session.setActive(true)
        // It listens until it is stopped: the screen locking itself would end it and lose the words.
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
        let engine = AVAudioEngine()
        self.engine = engine
        let (stream, output) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(20))
        try tap(engine, output)
        self.output = output
        // A headset put on or taken off stops the engine: it goes on with the microphone there is now. One that
        // goes on by itself in another format is `DictationTap`'s to follow.
        changes = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .AVAudioEngineConfigurationChange, object: engine).map({ _ in () }) {
                guard let self, self.engine === engine, !engine.isRunning else { continue }
                do {
                    engine.inputNode.removeTap(onBus: 0)
                    try tap(engine, output)
                    try engine.start()
                } catch { output.finish(throwing: error) }
            }
        }
        #if os(iOS)
        interruption = Task {
            for await note in NotificationCenter.default.notifications(named: AVAudioSession.interruptionNotification)
                .map({ $0.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt })
            where note == AVAudioSession.InterruptionType.began.rawValue { output.finish() }
        }
        #endif
        try engine.start()
        return stream
    }

    private func tap(_ engine: AVAudioEngine, _ output: AsyncThrowingStream<Data, Error>.Continuation) throws {
        let format = engine.inputNode.outputFormat(forBus: 0)
        let tap = try DictationTap(format: format, output: output)
        engine.inputNode.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 5), format: nil, block: tap.receive)
    }

    func stop() {
        changes?.cancel()
        changes = nil
        guard let engine else { return }
        engine.stop()
        if output != nil { engine.inputNode.removeTap(onBus: 0) }
        output?.finish()
        output = nil
        self.engine = nil
        #if os(iOS)
        interruption?.cancel()
        interruption = nil
        UIApplication.shared.isIdleTimerDisabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
