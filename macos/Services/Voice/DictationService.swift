import AVFoundation
import CascadeBackendFFI
import Speech
import Observation

/// A partial result revises the current phrase. Only finalized phrases accumulate.
struct DictationTranscript {
    private var committed = ""
    private(set) var text = ""

    mutating func receive(_ phrase: String, final: Bool) {
        text = committed + phrase
        if final { committed = text }
    }
}

@Observable @MainActor final class DictationService {
    static let shared = DictationService()
    weak var api: APIClient?
    weak var voice: VoiceControl?

    // Live calls never persist the phrase listener preference. Only the Mac mic is shared.
    var localMicrophoneInUse: Bool { voice?.listens == true || voice?.call.active == true }

    private var sessions: [String: Recognition] = [:]

    var resolve: (InputTarget) -> SessionInput? = { _ in nil }
    var sendChat: (InputTarget, String, [ChatAttachment]) async throws -> Void = { _, _, _ in throw PtyError.closed }
    var compose: (ComposerRequest) async throws -> ComposerReply = { _ in throw PtyError.closed }

    private struct ChatSend: Decodable {
        let target: InputTarget
        let text: String
        /// Sent before it, piece by piece.
        let files: [UUID]?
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
                if request.includeReview == true {
                    let result = DictationResult(text: text, needsReview: session.needsReview)
                    return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
                }
            }
            return text
        }
        return try input.exchange(request)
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
                        text = try DictationService.shared.input(request, client: owner)
                    } else if let request = envelope.compose {
                        let result = try await DictationService.shared.compose(request)
                        text = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
                    } else if let chat = envelope.chat {
                        try await DictationService.shared.sendChat(chat.target, chat.text, RemoteFiles.shared.attachments(chat.files ?? [], client: owner))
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
            if let current = sessions[client] {
                guard current.id != frame.id else { throw DictationFailure("Dictation already started.") }
                remove(current, client: client)
            }
            guard sessions.count < 4 || client == "local" else { throw DictationFailure("The Mac is busy transcribing.") }
            let session = try Recognition(id: frame.id, target: frame.target)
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
                try await session.start()
                guard sessions[client] === session else { throw CancellationError() }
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
        guard session.ready, session.sequence + 1 == frame.sequence else {
            throw DictationFailure("Out-of-order dictation audio. Start again.")
        }
        session.sequence += 1
        if frame.action == .audio || !frame.packets.isEmpty {
            try session.append(frame.packets)
        }
        if frame.action == .audio {
            expire(session, client: client)
            return session.text
        }
        session.ready = false
        session.wantsSend = frame.wantsSend == true
        session.expiry?.cancel()
        do {
            guard let api else { throw DictationFailure("The Mac backend is unavailable.") }
            let text = try await session.finish(api: api)
            guard sessions[client] === session else { throw CancellationError() }
            if client == "local" { remove(session, client: client) }
            else {
                session.finished = true
                expire(session, client: client)
            }
            return text
        } catch {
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

@Observable @MainActor final class Recognition {
    let id: UUID
    let target: InputTarget?
    weak var destination: SessionInput?
    var process: TerminalSession.DraftDestination?
    var sharedVersion: UUID?
    var wantsSend = false
    var finished = false
    private var draft = DictationDraft()
    var needsReview: Bool { draft.needsReview }
    var text: String {
        get { draft.text }
        set { if ready { draft.edit(newValue) } }
    }
    var sequence = 0
    var ready = false
    var expiry: Task<Void, Never>?
    private var analyzer: SpeechAnalyzer?
    private var converter: SpeechVoiceListener.Converter?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var results: Task<Void, Error>?
    private var transcript = DictationTranscript()
    private let decoder: DictationAACDecoder

    init(id: UUID, target: InputTarget?) throws {
        self.id = id
        self.target = target
        decoder = try DictationAACDecoder()
    }

    func start() async throws {
        // Live hypotheses are provisional. A missing local model must never
        // prevent Astra from hearing the actual recording.
        do { try await preparePreview() }
        catch { stopPreview() }
        try Task.checkCancellation()
        guard expiry != nil else { throw CancellationError() }
        ready = true
    }

    private func preparePreview() async throws {
        let installed = await SpeechTranscriber.installedLocales
        var language: Locale?
        for name in Locale.preferredLanguages + ["en-US"] {
            if let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: name)), installed.contains(locale) {
                language = locale
                break
            }
        }
        guard let language else { return }
        let transcriber = SpeechTranscriber(locale: language, preset: .progressiveTranscription)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw VoiceUnavailable.noLanguage
        }
        try Task.checkCancellation()
        guard expiry != nil else { throw CancellationError() }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        converter = SpeechVoiceListener.Converter(to: format)
        let (stream, input) = AsyncStream.makeStream(of: AnalyzerInput.self, bufferingPolicy: .bufferingOldest(20))
        self.input = input
        results = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self, !Task.isCancelled else { return }
                    transcript.receive(String(result.text.characters), final: result.isFinal)
                    draft.receive(transcript.text)
                }
            } catch {
                self?.stopPreview()
            }
        }
        try await analyzer.prepareToAnalyze(in: format)
        try await analyzer.start(inputSequence: stream)
    }

    func append(_ packets: [Data]) throws {
        let data = try decoder.append(packets)
        guard input != nil else { return }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 2)),
              let samples = buffer.int16ChannelData?[0] else { throw DictationFailure("Invalid or excessive dictation audio.") }
        buffer.frameLength = buffer.frameCapacity
        data.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: data.count))
        guard let converted = converter?.convert(buffer),
              case .enqueued = input?.yield(AnalyzerInput(buffer: converted)) else {
            stopPreview()
            return
        }
    }

    func finish(api: APIClient) async throws -> String {
        stopPreview()
        guard !decoder.packets.isEmpty else { return "" }
        let url = try await DictationAACDecoder.recording(decoder.packets)
        defer { try? FileManager.default.removeItem(at: url) }
        try Task.checkCancellation()
        guard expiry != nil else { throw CancellationError() }
        struct Request: Encodable { let audio: String; let fast: Bool }
        struct Reply: Decodable { let error: String?; let text: String? }
        let request = Request(audio: url.path, fast: VoiceControl.fast)
        let (data, status) = try await api.post(Routes.VOICE_TRANSCRIBE, json: JSONEncoder().encode(request), timeout: 65)
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard status == 200, let text = reply.text else {
            throw DictationFailure(reply.error ?? "GPT-6.3 Astra could not transcribe the recording.")
        }
        guard !text.isEmpty else { throw DictationFailure.silence }
        draft.receive(text)
        return draft.text
    }

    func close() {
        expiry?.cancel()
        expiry = nil
        stopPreview()
    }

    private func stopPreview() {
        input?.finish()
        input = nil
        results?.cancel()
        results = nil
        if let analyzer { Task { await analyzer.cancelAndFinishNow() } }
        self.analyzer = nil
    }
}
