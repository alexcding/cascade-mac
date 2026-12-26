import Foundation
@preconcurrency import WebRTC

/// The same connection plays Codex's replies in three modes. A conversation is started by hand. The pointer speaker and a
/// reply read aloud (`ReplyReader`) have a disabled outgoing track for the entire session.
struct CallRequest: Encodable, Sendable {
    let id: UUID
    var offer: String?
    var speaker = false
    var control = false
    var reading = false
    var text: String?
}

@MainActor protocol VoicePeer: AnyObject {
    var receive: ((Data) -> Void)? { get set }
    func setMicrophoneMuted(_ muted: Bool)
    func send(_ data: Data) -> Bool
    func offer() async throws -> String
    func accept(_ sdp: String) async throws
    func close()
    /// How loud what it plays is now, 0 to 1.
    func loudness() async -> Double
}
extension VoicePeer { func loudness() async -> Double { 0 } }

/// WebRTC owns audio capture, echo cancellation and playout. Codex asks for an events
/// channel alongside the audio. Its open event confirms the negotiated call is usable.
@MainActor final class CallPeer: NSObject, VoicePeer, RTCDataChannelDelegate {
    var receive: ((Data) -> Void)?

    func send(_ data: Data) -> Bool {
        events.sendData(RTCDataBuffer(data: data, isBinary: false))
    }
    struct Disconnected: LocalizedError {
        var errorDescription: String? { String(localized: "Codex voice disconnected. Try again.") }
    }
    private static let ssl = RTCInitializeSSL()
    private let factory: RTCPeerConnectionFactory
    private let connection: RTCPeerConnection
    private let events: RTCDataChannel
    private let microphone: RTCAudioTrack
    private let changed: @MainActor (Bool) -> Void

    func setMicrophoneMuted(_ muted: Bool) {
        microphone.isEnabled = !muted
    }

    /// `factory` with an audio device of its own has WebRTC touch neither the system's microphone nor its speaker.
    init(muted: Bool, factory make: () -> RTCPeerConnectionFactory = { RTCPeerConnectionFactory() }, changed: @escaping @MainActor (Bool) -> Void) throws {
        guard Self.ssl else { throw Disconnected() }
        let factory = make()
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let microphone = factory.audioTrack(withTrackId: "microphone")
        // Codex v3 advances playback on incoming RTP. A disabled sender supplies silent
        // frames. A receive-only transceiver connects but never plays the requested line.
        microphone.isEnabled = !muted
        guard let connection = factory.peerConnection(with: config, constraints: constraints, delegate: nil),
              connection.add(microphone, streamIds: ["voice"]) != nil,
              let events = connection.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
        else { throw Disconnected() }
        self.changed = changed
        self.factory = factory
        self.connection = connection
        self.events = events
        self.microphone = microphone
        super.init()
        events.delegate = self
    }

    func offer() async throws -> String {
        try await connection.setLocalDescription()
        guard let sdp = connection.localDescription?.sdp else { throw Disconnected() }
        return sdp
    }

    func accept(_ sdp: String) async throws {
        try await connection.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp))
    }

    func loudness() async -> Double {
        await withCheckedContinuation { told in
            connection.statistics { report in
                let levels = report.statistics.values.filter { $0.type == "inbound-rtp" }.compactMap { ($0.values["audioLevel"] as? NSNumber)?.doubleValue }
                told.resume(returning: levels.max() ?? 0)
            }
        }
    }

    func close() {
        microphone.isEnabled = false
        events.delegate = nil
        events.close()
        connection.close()
    }

    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        let state = dataChannel.readyState
        guard state == .open || state == .closed else { return }
        Task { @MainActor [weak self] in self?.changed(state == .open) }
    }

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        // Conversation content stays out of Cascade's voice journal.
        guard let event = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
              let type = event["type"] as? String else { return }
        switch type {
        case "error":
            Task { @MainActor [weak self] in self?.changed(false) }
        case "turn.created", "turn.done", "delegation.created":
            let data = buffer.data
            DispatchQueue.main.async { [weak self] in self?.receive?(data) }
        default: break
        }
    }
}
