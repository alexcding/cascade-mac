import AVFoundation
@preconcurrency import WebRTC

/// What WebRTC has for a microphone and a speaker while a reply is read aloud. Codex speaks only for as long as it is sent sound,
/// so this one sends silence, and never opens the microphone nor asks for it; what comes back is played as any spoken audio is.
final class PlaybackDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
    @MainActor static func peer(changed: @escaping @MainActor (Bool) -> Void) throws -> any VoicePeer {
        try CallPeer(muted: true, factory: { RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil, audioDevice: PlaybackDevice()) }, changed: changed)
    }

    private static let rate = 48_000.0, beat = 0.01
    /// Fills what is sent instead of silence, in a test.
    private let voice: (@Sendable (UnsafeMutableBufferPointer<Int16>) -> Void)?
    private var delegate: (any RTCAudioDeviceDelegate)?
    private var engine: AVAudioEngine?
    private var sender: Thread?
    private var watches: [any NSObjectProtocol] = []

    init(voice: (@Sendable (UnsafeMutableBufferPointer<Int16>) -> Void)? = nil) { self.voice = voice }

    var deviceInputSampleRate: Double { Self.rate }
    var inputIOBufferDuration: TimeInterval { Self.beat }
    var inputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { 0 }
    var deviceOutputSampleRate: Double { Self.rate }
    var outputIOBufferDuration: TimeInterval { Self.beat }
    var outputNumberOfChannels: Int { 1 }
    var outputLatency: TimeInterval { AVAudioSession.sharedInstance().outputLatency }
    var isInitialized: Bool { delegate != nil }
    private(set) var isPlayoutInitialized = false
    private(set) var isRecordingInitialized = false
    var isPlaying: Bool { engine != nil }
    var isRecording: Bool { sender != nil }

    func initialize(with delegate: any RTCAudioDeviceDelegate) -> Bool {
        self.delegate = delegate
        return true
    }
    func terminateDevice() -> Bool {
        _ = stopRecording()
        _ = stopPlayout()
        delegate = nil
        return true
    }

    func initializePlayout() -> Bool { isPlayoutInitialized = true; return true }
    func startPlayout() -> Bool {
        guard engine == nil, let play = delegate?.getPlayoutData,
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Self.rate, channels: 1, interleaved: true) else { return engine != nil }
        let session = AVAudioSession.sharedInstance()
        let engine = AVAudioEngine()
        let source = AVAudioSourceNode(format: format) { silent, time, frames, output in
            var flags = AudioUnitRenderActionFlags()
            let status = play(&flags, time, 0, frames, output)
            silent.pointee = ObjCBool(flags.contains(.unitRenderAction_OutputIsSilence))
            return status
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: nil)
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
            try session.setActive(true)
            try engine.start()
        } catch { return false }
        self.engine = engine
        // Headphones put in or taken out stop the engine, and so does a phone call: it goes on after either.
        let resume: @Sendable (Notification) -> Void = { [weak self, weak engine] note in
            if let kind = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, kind != AVAudioSession.InterruptionType.ended.rawValue { return }
            DispatchQueue.main.async {
                guard let engine, self?.engine === engine, !engine.isRunning else { return }
                try? AVAudioSession.sharedInstance().setActive(true)
                try? engine.start()
            }
        }
        let center = NotificationCenter.default
        watches = [center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil, using: resume),
                   center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil, using: resume)]
        return true
    }
    func stopPlayout() -> Bool {
        isPlayoutInitialized = false
        guard let engine else { return true }
        watches.forEach(NotificationCenter.default.removeObserver)
        watches = []
        engine.stop()
        self.engine = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return true
    }

    func initializeRecording() -> Bool { isRecordingInitialized = true; return true }
    /// WebRTC wants all of it from one thread, ten milliseconds at a time.
    func startRecording() -> Bool {
        guard sender == nil, let deliver = delegate?.deliverRecordedData else { return sender != nil }
        let thread = Thread { [voice] in
            let count = Int(Self.rate * Self.beat)
            let samples = UnsafeMutableBufferPointer<Int16>.allocate(capacity: count)
            samples.initialize(repeating: 0)
            defer { samples.deallocate() }
            var due = Date.now, sent = 0.0
            while !Thread.current.isCancelled {
                voice?(samples)
                var flags = AudioUnitRenderActionFlags(), time = AudioTimeStamp()
                time.mSampleTime = sent
                time.mHostTime = mach_absolute_time()
                time.mFlags = [.sampleTimeValid, .hostTimeValid]
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(count * 2), mData: samples.baseAddress))
                _ = deliver(&flags, &time, 0, UInt32(count), &list, nil, nil)
                sent += Double(count)
                due += Self.beat
                // Held up for long, as while the app was away: it goes on from now.
                if due.timeIntervalSinceNow < -1 { due = .now }
                Thread.sleep(until: due)
            }
        }
        thread.qualityOfService = .userInteractive
        sender = thread
        thread.start()
        return true
    }
    func stopRecording() -> Bool {
        isRecordingInitialized = false
        sender?.cancel()
        sender = nil
        return true
    }
}
