import AVFoundation
import Foundation
import SoundAnalysis
import Speech
import os

let voiceLog = Logger(subsystem: "app.cascade", category: "voice")

/// Why listening could not start, in words for the person.
struct VoiceUnavailable: LocalizedError, Equatable {
    let reason: String
    var errorDescription: String? { reason }

    static let system = VoiceUnavailable(reason: String(localized: "Voice control needs macOS 26 or later."))
    static let microphone = VoiceUnavailable(reason: String(localized: "Cascade may not use the microphone. Allow it in System Settings › Privacy & Security › Microphone."))
    static let noMicrophone = VoiceUnavailable(reason: String(localized: "No microphone was found."))
    static let noLanguage = VoiceUnavailable(reason: String(localized: "Speech recognition is not available for this Mac's languages."))
}

/// What the listener tells its owner.
enum VoiceEvent: Sendable, Equatable {
    /// Someone started or stopped talking.
    case speaking(Bool)
    /// How loud the microphone is now, 0 to 1, a few times a second.
    case level(Float)
    /// What the listener did, for the voice log a person can read.
    case trace(String)
    /// A phrase was heard but the recognisers could not read it; why.
    case unreadable(String)
    /// A phrase ended: what each language's recogniser made of it.
    case heard([String])
    /// A phrase ended, recorded rather than read: an AAC file of it, for a model that hears audio.
    /// `ended` is when the voice stopped, before the silence that told the phrase was over.
    case recorded(URL, ended: Date = Date())
    /// A phrase ended that macOS's classifier did not take for a voice (how sure it was): not sent.
    case noise(Double)
    /// Listening ended by itself: the microphone went, or recognition failed.
    case failed(String)
}

/// Listens until stopped and reports each phrase said. The app's is `SpeechVoiceListener`; a test
/// hands the model one that says what the test wants heard.
protocol VoiceListening: Sendable {
    /// `recording`: each phrase is sent as its recording (`recorded`) instead of read on this Mac.
    func start(recording: Bool, _ events: @escaping @Sendable (VoiceEvent) -> Void) async throws
    func stop() async
}

/// Whether what the Mac plays is taken out of what the microphone hears: dictation is offered only
/// then, as without it a video's words would be written into the focused field.
enum VoiceEcho {
    static let cancelled = OSAllocatedUnfairLock(initialState: false)
    /// Whether the phrase being heard may run long, as dictation (`VoiceDictation.mayRunLong`).
    static let dictating = OSAllocatedUnfairLock(initialState: Dictating())

    /// Whether the phrase being heard may run long. The app's answer is taken only for the phrase it
    /// was asked for, and only while that phrase is still being heard: a late answer is no answer.
    struct Dictating {
        var phrase = 0
        var open = false
        var on = false
    }
}

/// The listener for this system: Apple's on-device recognition where it exists.
enum VoiceListeners {
    static func native() -> any VoiceListening {
        if #available(macOS 26.0, *) { SpeechVoiceListener() } else { UnavailableVoiceListener() }
    }
}

struct UnavailableVoiceListener: VoiceListening {
    func start(recording: Bool, _ events: @escaping @Sendable (VoiceEvent) -> Void) async throws { throw VoiceUnavailable.system }
    func stop() async {}
}

/// Where a phrase starts and ends, from how loud the microphone is. The recognisers are only run
/// on a phrase, never on the room's silence: that is what makes listening all day cost nothing
/// while nobody talks, and what ends a phrase at once instead of when a recogniser decides to.
struct VoiceGate {
    enum Step: Equatable { case idle, began, speaking, ended, overran }

    /// Never a voice below this, however quiet the room. A display's far-field microphone hears
    /// speech at about a hundredth of full scale, a quiet room at a few thousandths.
    var level: Float = 0.004
    /// A voice this long is a phrase and not a click or a key.
    var onset: Double = 0.12
    /// This long without a voice ends the phrase: a breath between words is shorter.
    var hangover: Double = 0.3
    /// No phrase is a command past this; a voice running on is somebody dictating or in a call: it is
    /// dropped, and nothing more is heard until the next pause.
    var longest: Double = VoiceGate.commandLongest
    static let commandLongest: Double = 12
    /// While the focus takes dictation, a voice is heard for as long as it runs on: past `longest` it
    /// is cut into pieces at the next breath between words (`breath`), or at twice `longest` if none
    /// comes, each sent as it ends, so text arrives as it is said and nothing is dropped.
    var splits = false
    /// A gap this short is a breath between words: where a long dictation is cut.
    var breath: Double = 0.08
    /// How long a dictated piece runs before it is cut at a breath.
    static let dictatedPiece: Double = 30

    private var loud = 0.0, quiet = 0.0, length = 0.0
    /// A voice ran past `longest`: the rest of it, to the next pause, is not a phrase.
    private var overrun = false
    /// The room's own noise: a fan raises what counts as a voice.
    private(set) var floor: Float = -1
    private(set) var speaking = false
    /// The loudest stretch of the phrase being heard.
    private(set) var phrasePeak: Float = 0

    /// Takes the next stretch of audio, `seconds` long and `rms` loud.
    mutating func step(rms: Float, seconds: Double) -> Step {
        // Down at once, up over ten seconds: the gaps between words keep it at the room's level
        // while someone talks, and a fan that starts is the room's level soon after.
        // The first audio is the room's level, not silence: a floor starting at nothing took every
        // sound for a voice until it rose, and held phrases open to their longest.
        if floor < 0 { floor = rms }
        floor = rms < floor ? floor + (rms - floor) * Float(min(1, seconds / 0.5)) : floor + (rms - floor) * Float(min(1, seconds / 10))
        if speaking { phrasePeak = max(phrasePeak, rms) }
        if rms >= max(level, floor * 2.5) { loud += seconds; quiet = 0 } else { quiet += seconds; if !speaking { loud = 0 } }
        if overrun {
            if quiet >= hangover { overrun = false }
            loud = 0
            return .idle
        }
        if !speaking {
            guard loud >= onset else { return .idle }
            speaking = true; length = loud; quiet = 0; phrasePeak = rms
            return .began
        }
        length += seconds
        if length >= longest, quiet < hangover {
            guard splits else {
                speaking = false; overrun = true; loud = 0; length = 0
                return .overran
            }
            guard quiet >= breath || length >= longest * 2 else { return .speaking }
            // The piece ends here; the voice that goes on begins the next, its onset kept in the lead.
            speaking = false; loud = 0; quiet = 0; length = 0
            return .ended
        }
        guard quiet >= hangover else { return .speaking }
        speaking = false; loud = 0; quiet = 0; length = 0
        return .ended
    }
}

/// Apple's on-device recognition (`SpeechAnalyzer`), one recogniser per language, each made for one
/// phrase and let go: a recogniser kept across phrases hears English badly once it has heard
/// Chinese, and a new one costs a hundredth of a second once its model is loaded. Each carries
/// Apple's voice detector, so a noise the loudness gate let through is not taken for words. While
/// the system's recogniser fails, none is made for a minute, and it is said why.
@available(macOS 26.0, *)
final class SpeechVoiceListener: NSObject, VoiceListening, @unchecked Sendable {
    /// One language's recogniser, on one phrase.
    private final class Ear: @unchecked Sendable {
        let input: AsyncStream<AnalyzerInput>.Continuation
        let converter: Converter
        /// What was said, and the failure if it failed, once the phrase is finished.
        let words: Task<(String, String?), Never>

        init(locale: Locale, format: AVAudioFormat) {
            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            // Speech only: what is not a voice is skipped rather than read as words.
            let detector = SpeechDetector(detectionOptions: .init(sensitivityLevel: .medium), reportResults: false)
            let analyzer = SpeechAnalyzer(modules: [detector, transcriber], options: SpeechVoiceListener.options)
            let (inputs, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
            self.input = input
            converter = Converter(to: format)
            words = Task {
                async let said: (String, String?) = {
                    var text = ""
                    do { for try await result in transcriber.results { text += String(result.text.characters) } }
                    catch { return (text, Ear.failure(error, locale)) }
                    return (text, nil)
                }()
                var failure: String?
                do {
                    if let last = try await analyzer.analyzeSequence(inputs) { try await analyzer.finalizeAndFinish(through: last) }
                    else { await analyzer.cancelAndFinishNow() }
                } catch {
                    failure = Ear.failure(error, locale)
                    await analyzer.cancelAndFinishNow()
                }
                let (text, error) = await said
                return (text.trimmingCharacters(in: .whitespacesAndNewlines), failure ?? error)
            }
        }

        /// A failure worth telling, or nil for the voice detector's "no speech here" — which arrives
        /// as Speech's generic internal error with `RecogRejected` as its only distinction.
        static func failure(_ error: Error, _ locale: Locale) -> String? {
            let description = error.localizedDescription
            if error is CancellationError || description.contains("RecogRejected") { return nil }
            return "\(locale.identifier): \(description)"
        }

        func feed(_ buffer: AVAudioPCMBuffer) {
            if let converted = converter.convert(buffer) { input.yield(AnalyzerInput(buffer: converted)) }
        }
    }
    /// The microphone's audio in the form a recogniser takes. (The system's own converter for this
    /// is macOS 27's.)
    private final class Converter {
        private let format: AVAudioFormat
        private var converter: AVAudioConverter?
        init(to format: AVAudioFormat) { self.format = format }

        func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
            if buffer.format == format { return buffer }
            if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: format) }
            let frames = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
            guard let converter, let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
            var given = false
            var error: NSError?
            converter.convert(to: converted, error: &error) { _, status in
                if given { status.pointee = .noDataNow; return nil }
                given = true
                status.pointee = .haveData
                return buffer
            }
            return error == nil && converted.frameLength > 0 ? converted : nil
        }
    }
    private struct Voice {
        let locale: Locale
        let format: AVAudioFormat
    }

    /// Everything below is touched on this queue only; the microphone's audio is handed to it.
    private let queue = DispatchQueue(label: "app.cascade.voice")
    private var engine: AVAudioEngine?
    private var voices: [Voice] = []
    private var events: (@Sendable (VoiceEvent) -> Void)?
    private var gate = VoiceGate()
    private var ears: [Ear] = []
    /// Phrases still being read: past two, a new one is let pass rather than pile up.
    private var reading = 0
    /// Until when no recogniser is made, after the system's failed.
    private var restingUntil = Date.distantPast
    /// The audio just before a voice was noticed, so a phrase keeps its first sound.
    private var lead: [AVAudioPCMBuffer] = []
    /// Whether phrases are recorded and sent rather than read, and the phrase being recorded.
    private var recording = false
    private var samples: [Float] = []
    private var sampleRate = 16_000.0
    /// The phrase's speech check, worked out while it is said (`LiveSpeech`).
    private var live: LiveSpeech?
    private var observers: [NSObjectProtocol] = []
    private var buffers = 0
    private var sinceLevel = 0.0
    private var peak: Float = 0

    /// The languages listened in: English, which the names on screen are in, and the person's own.
    static func languages(preferred: [String] = Locale.preferredLanguages) -> [Locale] {
        var seen: Set<String> = [], found: [Locale] = []
        for id in ["en-US"] + preferred {
            let locale = Locale(identifier: id)
            guard let code = locale.language.languageCode?.identifier, seen.insert(code).inserted else { continue }
            found.append(locale)
        }
        return Array(found.prefix(2))
    }

    func start(recording: Bool, _ events: @escaping @Sendable (VoiceEvent) -> Void) async throws {
        guard await AVCaptureDevice.requestAccess(for: .audio) else { throw VoiceUnavailable.microphone }
        guard let device = AVCaptureDevice.default(for: .audio) else { throw VoiceUnavailable.noMicrophone }

        // Recording: the model hears the phrase, and no recogniser is made at all.
        var voices: [Voice] = []
        for wanted in recording ? [] : Self.languages() {
            guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: wanted) else { continue }
            let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
            // The model is the system's, fetched once for every app.
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                try await request.downloadAndInstall()
            }
            guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else { continue }
            // Loaded now and kept for the process, so the first phrase is not the one that waits for it.
            let analyzer = SpeechAnalyzer(modules: [transcriber], options: Self.options)
            try? await analyzer.prepareToAnalyze(in: format)
            await analyzer.cancelAndFinishNow()
            voices.append(Voice(locale: locale, format: format))
        }
        voiceLog.notice("voice: \(recording ? "recording" : "languages \(voices.map(\.locale.identifier))", privacy: .public), microphone \(device.localizedName, privacy: .public)")
        guard recording || !voices.isEmpty else { throw VoiceUnavailable.noLanguage }

        let engine = AVAudioEngine()
        let node = engine.inputNode
        // Echo cancellation: what this Mac plays itself — a video, a call, music, any app's sound —
        // is taken out of what the microphone hears, as FaceTime does. Without it the speakers' speech
        // passes the gate and the speech check, as it is speech, and every line of a video went to
        // the model. Other apps' sound is turned down as little as it allows. Measured with another app speaking
        // aloud: the raw microphone at 0.072, cancelled at 0.0001, under a quiet room's level.
        do {
            try node.setVoiceProcessingEnabled(true)
            node.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        } catch {
            voiceLog.error("voice: no echo cancellation, the raw microphone is listened to: \(error.localizedDescription, privacy: .public)")
        }
        VoiceEcho.cancelled.withLock { $0 = node.isVoiceProcessingEnabled }
        let voicesFound = voices
        queue.sync {
            self.voices = voicesFound; self.events = events; self.engine = engine
            self.recording = recording; self.samples = []
            self.reading = 0; self.restingUntil = .distantPast
            self.gate = VoiceGate(); self.lead = []
        }
        do { try queue.sync { try listen(on: engine) }; try engine.start() } catch {
            node.removeTap(onBus: 0)
            engine.stop()
            // Some pairs of microphone and output (a Bluetooth headset, an aggregate device) take voice
            // processing and then fail to start with it: the raw microphone is listened to instead.
            var failure = error
            if node.isVoiceProcessingEnabled {
                voiceLog.error("voice: the microphone did not start with echo cancellation, trying without: \(error.localizedDescription, privacy: .public)")
                do {
                    try node.setVoiceProcessingEnabled(false)
                    try queue.sync { try listen(on: engine) }
                    try engine.start()
                    VoiceEcho.cancelled.withLock { $0 = false }
                    failure = CancellationError()
                } catch {
                    node.removeTap(onBus: 0)
                    engine.stop()
                    failure = error
                }
            }
            if !(failure is CancellationError) {
                queue.sync { if self.engine === engine { close() } }
                throw VoiceUnavailable(reason: String(localized: "The microphone could not be started: \(failure.localizedDescription)"))
            }
        }
        // Stopped while it started: `stop` found this engine not yet running, so it is stopped here,
        // or the microphone would stay on with nothing to turn it off.
        guard queue.sync(execute: { self.engine === engine }) else {
            engine.stop()
            return
        }
        // Another microphone chosen, or one unplugged, changes the engine's input under it: it is
        // started again on the new one, and listening ends, said once, when it cannot be. Watched only
        // once started, so the fallback's own change of configuration above starts nothing twice.
        queue.sync {
            guard self.engine === engine else { return }
            self.observers = [NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                guard let self else { return }
                queue.async { self.restart(engine) }
            }]
        }
        // Without echo cancellation what the Mac plays is heard as phrases again, and nothing is
        // dictated: said in the debug panel's log, not only the system's.
        if !node.isVoiceProcessingEnabled {
            events(.trace("No echo cancellation on this microphone: sound the Mac plays may be heard as phrases, and nothing is dictated"))
        }
        voiceLog.notice("voice: microphone running \(engine.isRunning, privacy: .public), echo cancellation \(node.isVoiceProcessingEnabled, privacy: .public), \(node.outputFormat(forBus: 0).description, privacy: .public)")
    }

    /// On the queue: taps the microphone in the form it has now: at start, and again after a change of microphone,
    /// whose rate and channels differ (a headset's 16 kHz mono against the built-in's 48 kHz, six channels).
    private func listen(on engine: AVAudioEngine) throws {
        let node = engine.inputNode
        node.removeTap(onBus: 0)
        let format = node.outputFormat(forBus: 0)
        tapped = format
        // Mono floats at speech's rate: what the gate measures and the recognisers convert from.
        // Echo cancellation hands six channels, the voice in the first (measured): that one is taken,
        // as a mix of all six would thin the voice under the gate's level.
        guard format.sampleRate > 0, format.channelCount > 0,
              let first = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
              let speech = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: first, to: speech) else { throw VoiceUnavailable.noMicrophone }
        // On the audio thread: converted there, then handed to the queue. Audio that cannot be read
        // is logged now and then, so a deaf microphone says why.
        // The tap takes the node's own format (nil): one named that the hardware has just left raises an
        // exception no `try` catches. A buffer at another rate is unreadable until the restart re-taps.
        node.installTap(onBus: 0, bufferSize: 1600 * AVAudioFrameCount(max(1, format.sampleRate / 16_000)), format: nil) { [weak self] buffer, _ in
            guard let self else { return }
            guard let mono = Self.firstChannel(buffer, as: first), let converted = Self.convert(mono, with: converter, to: speech) else {
                queue.async { self.unreadable(buffer.format) }
                return
            }
            queue.async { self.take(converted) }
        }
    }

    /// On the queue: a stretch of audio that could not be read.
    private func unreadable(_ format: AVAudioFormat) {
        if buffers % 200 == 0 { voiceLog.error("voice: could not read audio \(format.description, privacy: .public)") }
        buffers += 1
    }

    func stop() async {
        let engine: AVAudioEngine? = queue.sync {
            let engine = self.engine
            close()
            return engine
        }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    /// The format the microphone is tapped in, on the queue.
    private var tapped: AVAudioFormat?

    /// On the queue: the microphone changed; it goes on with the new one. The engine may have
    /// stopped, or kept running with another format under the tap: either way it is tapped anew.
    private func restart(_ engine: AVAudioEngine) {
        guard self.engine === engine else { return }
        guard !engine.isRunning || engine.inputNode.outputFormat(forBus: 0) != tapped else { return }
        do {
            try listen(on: engine)
            if !engine.isRunning { try engine.start() }
            VoiceEcho.cancelled.withLock { $0 = engine.inputNode.isVoiceProcessingEnabled }
            voiceLog.notice("voice: microphone changed, now \(engine.inputNode.outputFormat(forBus: 0).description, privacy: .public)")
        } catch {
            let input = engine.inputNode.outputFormat(forBus: 0)
            fail(input.channelCount == 0 ? String(localized: "The microphone was disconnected.")
                 : String(localized: "The microphone could not be started: \(error.localizedDescription)"))
        }
    }

    /// The first channel alone, as floats, whether the channels come apart or interleaved.
    private static func firstChannel(_ buffer: AVAudioPCMBuffer, as format: AVAudioFormat) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        guard buffer.format.sampleRate == format.sampleRate, buffer.frameLength > 0, let source = buffer.floatChannelData,
              let mono = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: buffer.frameLength),
              let target = mono.floatChannelData else { return nil }
        let count = Int(buffer.frameLength)
        if buffer.format.isInterleaved, buffer.stride > 1 {
            for index in 0..<count { target[0][index] = source[0][index * buffer.stride] }
        } else {
            target[0].update(from: source[0], count: count)
        }
        mono.frameLength = buffer.frameLength
        return mono
    }

    /// The microphone's audio as mono floats at 16 kHz.
    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let frames = AVAudioFrameCount(Double(buffer.frameLength) * format.sampleRate / buffer.format.sampleRate) + 32
        guard buffer.frameLength > 0, let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return nil }
        var given = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && converted.frameLength > 0 ? converted : nil
    }

    fileprivate static var options: SpeechAnalyzer.Options { .init(priority: .userInitiated, modelRetention: .processLifetime) }

    /// On the queue: nothing is listening after this.
    private func close() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        engine = nil; events = nil; lead = []; samples = []; live = nil
        VoiceEcho.cancelled.withLock { $0 = false }
        VoiceEcho.dictating.withLock { $0.open = false; $0.on = false }
        ears.forEach { $0.input.finish(); $0.words.cancel() }
        ears = []
    }

    private func fail(_ message: String) {
        guard let events, let engine else { return }
        close()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        events(.failed(message))
    }

    // MARK: Audio

    /// On the queue: the next stretch of the microphone, as mono floats at 16 kHz.
    private func take(_ buffer: AVAudioPCMBuffer) {
        guard events != nil else { return }
        buffers += 1
        let level = Self.rms(buffer)
        peak = max(peak, level)
        if buffers % 100 == 1 {
            voiceLog.notice("voice: audio \(buffer.format.description, privacy: .public) peak \(self.peak, privacy: .public)")
            peak = 0
        }
        let seconds = Double(buffer.frameLength) / buffer.format.sampleRate
        // The meter: decibels from a quiet room (-60) to a raised voice (-20), about 20 times a second.
        sinceLevel += seconds
        if sinceLevel >= 0.05 {
            sinceLevel = 0
            let decibels = 20 * log10(max(level, 1e-6))
            events?(.level(min(1, max(0, (decibels + 60) / 40))))
        }
        let dictating = VoiceEcho.dictating.withLock { $0.on }
        gate.splits = dictating
        gate.longest = dictating ? VoiceGate.dictatedPiece : VoiceGate.commandLongest
        switch gate.step(rms: level, seconds: seconds) {
        case .idle:
            // About half a second kept: the onset the gate waited through, and the sound before it.
            lead.append(buffer)
            var kept = 0.0
            lead = lead.reversed().prefix { kept += Double($0.frameLength) / $0.format.sampleRate; return kept <= 0.5 }.reversed()
        case .began:
            // Whether it may run long, asked of the app as it begins, read well before it could overrun.
            let phrase = VoiceEcho.dictating.withLock { state in
                state.phrase += 1; state.open = true; state.on = false
                return state.phrase
            }
            Task { @MainActor in
                let takes = await VoiceDictation.mayRunLong()
                VoiceEcho.dictating.withLock { if $0.phrase == phrase && $0.open { $0.on = takes } }
            }
            VoiceOnsets.began()
            begin()
            (lead + [buffer]).forEach(feed)
            lead = []
            voiceLog.notice("voice: phrase began")
            events?(.trace(String(format: "Voice began (level %.4f, room %.4f)", level, gate.floor)))
            events?(.speaking(true))
        case .speaking:
            feed(buffer)
        case .ended:
            feed(buffer)
            end()
            // Asked again as the next phrase begins; until then, a phrase is a command's.
            VoiceEcho.dictating.withLock { $0.open = false; $0.on = false }
        case .overran:
            drop()
            VoiceEcho.dictating.withLock { $0.open = false; $0.on = false }
        }
    }

    private func begin() {
        if recording { samples = []; live = nil; return }
        guard Date() >= restingUntil else {
            events?(.trace("Recogniser resting after a failure; phrase not read"))
            return
        }
        guard reading < 2 else {
            events?(.trace("Still reading two phrases; this one not read"))
            return
        }
        ears = voices.map { Ear(locale: $0.locale, format: $0.format) }
    }

    private func feed(_ buffer: AVAudioPCMBuffer) {
        if recording, let channel = buffer.floatChannelData?[0] {
            sampleRate = buffer.format.sampleRate
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
            // The speech check runs alongside, so it is all but done when the voice ends.
            if live == nil { live = LiveSpeech(format: buffer.format) }
            live?.feed(buffer)
            return
        }
        ears.forEach { $0.feed(buffer) }
    }

    /// A voice that ran past the longest phrase: nothing of it is read or sent.
    private func drop() {
        ears.forEach { $0.input.finish(); $0.words.cancel() }
        ears = []
        samples = []; live = nil
        voiceLog.notice("voice: phrase ran on; dropped")
        events?(.trace(String(format: "Voice ran past %.0f s: taken for dictation or a call, not sent", gate.longest)))
        events?(.speaking(false))
    }

    private func end() {
        let ears = self.ears, events = self.events
        self.ears = []
        voiceLog.notice("voice: phrase ended")
        events?(.trace(String(format: "Voice ended (loudest %.4f, room %.4f)", gate.phrasePeak, gate.floor)))
        events?(.speaking(false))
        if recording {
            let samples = self.samples, rate = sampleRate, live = self.live
            let ended = Date().addingTimeInterval(-gate.hangover)
            self.samples = []; self.live = nil
            Task { Self.send(samples, rate: rate, speech: live, ended: ended, events) }
            return
        }
        guard !ears.isEmpty else { return }
        ears.forEach { $0.input.finish() }
        reading += 1
        Task {
            var heard: [String] = [], failed: [String] = []
            for ear in ears {
                let (text, error) = await ear.words.value
                if !text.isEmpty { heard.append(text) }
                if let error { failed.append(error) }
            }
            queue.async {
                self.reading -= 1
                // The system's recogniser failing: none made for a minute, so as not to add to it.
                if !failed.isEmpty, heard.isEmpty { self.restingUntil = Date().addingTimeInterval(60) }
            }
            voiceLog.notice("voice: heard \(heard, privacy: .private)")
            for failure in failed {
                voiceLog.error("voice: recogniser failed \(failure, privacy: .public)")
                events?(.trace("Recogniser failed: \(failure)"))
            }
            if !heard.isEmpty { events?(.heard(heard)) }
            else if let first = failed.first { events?(.unreadable(first)) }
            else { events?(.trace("Heard no words")) }
        }
    }

    // MARK: Recording

    /// A voice scores near 1 (0.95 to 0.97 in English, Chinese and both), a hiss a quarter, taps nothing.
    static let speechNeeded = 0.6

    /// The phrase, if it is a voice, written out and handed on; a noise is told and dropped, so it
    /// costs the model nothing and is never written. The check was made while the phrase was said;
    /// only its last window is left to classify now.
    private static func send(_ samples: [Float], rate: Double, speech live: LiveSpeech?, ended: Date,
                             _ events: (@Sendable (VoiceEvent) -> Void)?) {
        guard let events else { return }
        do {
            // A classifier that could not be made says nothing about the phrase: it is sent.
            let speech = live?.finish() ?? 1
            guard speech >= speechNeeded else {
                events(.noise(speech))
                return
            }
            let file = try write(samples, rate: rate)
            events(.trace(String(format: "Voice recorded: %.1f s, speech %.2f", Double(samples.count) / rate, speech)))
            events(.recorded(file, ended: ended))
        } catch {
            events(.trace("The phrase could not be recorded: \(error.localizedDescription)"))
        }
    }

    /// A mono AAC recording (`.m4a`, 32 kbit/s) in a folder of voice control's own, removed once the
    /// phrase is answered. Astra hears it as well as a WAV and bills it the same (by its length), but
    /// it is a fifth of the size Codex reads, encodes and uploads: measured a few tenths of a second
    /// sooner a phrase.
    static func write(_ samples: [Float], rate: Double) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CascadeVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(UUID().uuidString).m4a")
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(1, samples.count))) else {
            throw VoiceUnavailable(reason: "No audio buffer")
        }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            buffer.floatChannelData?[0].update(from: source.baseAddress!, count: samples.count)
        }
        // Closed (and its header written) when it goes out of scope, before the file is handed on.
        do {
            let file = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                                                                   AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000],
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: buffer)
        }
        return url
    }

    /// How sure macOS's own sound classifier is that the recording is speech, 0 to 1. On this Mac,
    /// in about 50 ms, and apart from the speech recogniser.
    static func speechScore(_ url: URL) -> Double {
        // A classifier that fails says nothing about the phrase: it is sent.
        guard let request = LiveSpeech.request(), let analyzer = try? SNAudioFileAnalyzer(url: url) else { return 1 }
        let best = SpeechBest()
        guard (try? analyzer.add(request, withObserver: best)) != nil else { return 1 }
        analyzer.analyze()
        return best.speech
    }

    private static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let samples = buffer.floatChannelData?[0] else { return 0 }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
        return (sum / Float(buffer.frameLength)).squareRoot()
    }
}

/// The highest speech confidence the classifier reports for a phrase.
private final class SpeechBest: NSObject, SNResultsObserving, @unchecked Sendable {
    private let lock = NSLock()
    private var best = 0.0
    var speech: Double { lock.withLock { best } }
    func request(_ request: SNRequest, didProduce result: SNResult) {
        let confidence = (result as? SNClassificationResult)?.classification(forIdentifier: "speech")?.confidence ?? 0
        lock.withLock { best = max(best, confidence) }
    }
}

/// macOS's sound classifier fed a phrase as it is said, on a queue of its own, rather than read from
/// the file once it ends: when the voice stops, only the last window is left, and the phrase goes to
/// the model that much sooner.
final class LiveSpeech: @unchecked Sendable {
    private let analyzer: SNAudioStreamAnalyzer
    private let best = SpeechBest()
    private let queue = DispatchQueue(label: "cascade.voice.speech", qos: .userInitiated)
    private var position: AVAudioFramePosition = 0

    /// Half-second windows overlapping by half, as the file check's.
    static func request() -> SNClassifySoundRequest? {
        guard let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return nil }
        request.windowDuration = CMTime(seconds: 0.5, preferredTimescale: 1000)
        request.overlapFactor = 0.5
        return request
    }

    init?(format: AVAudioFormat) {
        guard let request = Self.request() else { return nil }
        analyzer = SNAudioStreamAnalyzer(format: format)
        guard (try? analyzer.add(request, withObserver: best)) != nil else { return nil }
    }

    /// Classifies `buffer` in turn, off the capture queue.
    func feed(_ buffer: AVAudioPCMBuffer) {
        queue.async { [self] in
            analyzer.analyze(buffer, atAudioFramePosition: position)
            position += AVAudioFramePosition(buffer.frameLength)
        }
    }

    /// The phrase's best speech score, once what was fed is classified.
    func finish() -> Double {
        queue.sync { analyzer.completeAnalysis() }
        return best.speech
    }
}
