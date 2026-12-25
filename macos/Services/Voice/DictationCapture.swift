import AVFoundation
import Foundation
import Observation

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
    init(_ message: String) { errorDescription = message }
}

/// One converter per tap, used only from the tap's serial audio callback.
/// No engine-owned buffers escape the callback.
private final class DictationTap: @unchecked Sendable {
    let converter: AVAudioConverter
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

@Observable @MainActor final class DictationCapture {
    typealias Exchange = @MainActor @Sendable (DictationFrame) async throws -> String
    enum Phase { case idle, preparing, listening, finishing }
    private(set) var phase = Phase.idle
    private var draft = DictationDraft()
    private(set) var recordingID: UUID?
    var editBase: String? { draft.editBase }
    func receivePreview(_ text: String, acknowledging proposed: String? = nil) {
        if !draft.needsReview, text == proposed, preview == proposed { draft = DictationDraft() }
        draft.receive(text)
    }
    private(set) var shouldSend = false
    private(set) var requiresReview = false
    func requireReview() {
        requiresReview = true
        shouldSend = false
        failure = "The transcript changed. Review both versions before sending."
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
        draft = DictationDraft()
        shouldSend = false
        phase = .preparing
        let id = UUID()
        recordingID = id
        work = Task {
            var sequence = 0
            var opened = false
            do {
                try await prepare()
                try Task.checkCancellation()
                let allowed = await microphone.permission()
                try Task.checkCancellation()
                guard allowed else { throw DictationFailure("Allow Cascade to use the microphone in Settings.") }
                let encoder = try DictationAACEncoder()
                opened = true
                _ = try await exchange(.init(id: id, sequence: sequence, action: .startAAC))
                try Task.checkCancellation()
                let stream = try microphone.start()
                phase = .listening
                limit = Task {
                    try? await Task.sleep(for: .seconds(120))
                    if !Task.isCancelled { finish() }
                }
                for try await bytes in stream {
                    try Task.checkCancellation()
                    let packets = try await encoder.encode(bytes)
                    if packets.isEmpty { continue }
                    try Task.checkCancellation()
                    sequence += 1
                    let result = try await exchange(.init(id: id, sequence: sequence, action: .audio, packets: packets))
                    try Task.checkCancellation()
                    if !result.isEmpty { draft.receive(result) }
                }
                try Task.checkCancellation()
                let tail = try await encoder.encode(Data(), finishing: true)
                try Task.checkCancellation()
                sequence += 1
                let text = try await exchange(.init(id: id, sequence: sequence, action: .finish, packets: tail))
                try Task.checkCancellation()
                opened = false
                guard !Self.singleLine(text).isEmpty else { throw DictationFailure("No speech was detected. Try again.") }
                draft.receive(text)
                if draft.needsReview { requireReview() }
                let words = Self.singleLine(draft.text)
                guard !words.isEmpty else { throw DictationFailure("No speech was detected. Try again.") }
                try await insert(words)
            } catch {
                if opened {
                    let cancel = DictationFrame(id: id, sequence: sequence + 1, action: .cancel)
                    Task { _ = try? await exchange(cancel) }
                }
                if !Task.isCancelled {
                    failure = error.localizedDescription
                    // A failed final pass keeps a usable preview for review.
                    if opened, !preview.isEmpty {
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
        #endif
        let engine = AVAudioEngine()
        self.engine = engine
        let node = engine.inputNode
        let format = node.outputFormat(forBus: 0)
        let (stream, output) = AsyncThrowingStream<Data, Error>.makeStream(bufferingPolicy: .bufferingOldest(20))
        let tap = try DictationTap(format: format, output: output)
        node.installTap(onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate / 5), format: nil, block: tap.receive)
        self.output = output
        try engine.start()
        return stream
    }

    func stop() {
        guard let engine else { return }
        engine.stop()
        if output != nil { engine.inputNode.removeTap(onBus: 0) }
        output?.finish()
        output = nil
        self.engine = nil
        #if os(iOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }
}
