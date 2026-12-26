import AVFoundation
import Foundation
import Testing
import UIKit
@preconcurrency import WebRTC
@testable import Cascade

/// Codex's end of the connection: it hears silence and says a tone.
@MainActor private final class Voice: NSObject, RTCPeerConnectionDelegate {
    private let factory: RTCPeerConnectionFactory
    private var connection: RTCPeerConnection!
    private var channel: RTCDataChannel?

    override init() {
        nonisolated(unsafe) var at = 0.0
        factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil, audioDevice: PlaybackDevice { samples in
            for index in samples.indices { samples[index] = Int16(8_000 * sin(at)); at += 0.06 }
        })
        super.init()
        connection = factory.peerConnection(with: Self.config, constraints: .init(mandatoryConstraints: nil, optionalConstraints: nil), delegate: self)
        connection.add(factory.audioTrack(withTrackId: "voice"), streamIds: ["voice"])
    }
    static var config: RTCConfiguration { let config = RTCConfiguration(); config.sdpSemantics = .unifiedPlan; return config }

    func answer(_ offer: String) async throws -> String {
        try await connection.setRemoteDescription(.init(type: .offer, sdp: offer))
        try await connection.setLocalDescription()
        for _ in 0..<100 where connection.iceGatheringState != .complete { try await Task.sleep(for: .milliseconds(20)) }
        return try #require(connection.localDescription?.sdp)
    }
    func close() { connection.close() }

    nonisolated func peerConnection(_: RTCPeerConnection, didOpen channel: RTCDataChannel) { Task { @MainActor in self.channel = channel } }
    nonisolated func peerConnection(_: RTCPeerConnection, didChange _: RTCSignalingState) {}
    nonisolated func peerConnection(_: RTCPeerConnection, didAdd _: RTCMediaStream) {}
    nonisolated func peerConnection(_: RTCPeerConnection, didRemove _: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_: RTCPeerConnection) {}
    nonisolated func peerConnection(_: RTCPeerConnection, didChange _: RTCIceConnectionState) {}
    nonisolated func peerConnection(_: RTCPeerConnection, didChange _: RTCIceGatheringState) {}
    nonisolated func peerConnection(_: RTCPeerConnection, didGenerate _: RTCIceCandidate) {}
    nonisolated func peerConnection(_: RTCPeerConnection, didRemove _: [RTCIceCandidate]) {}
}

@MainActor struct SpeechTests {
    /// The whole way of the sound, with no microphone: the offer is answered at once, as Codex does, with this iPhone's addresses not in it.
    @Test func aReplyIsHeardWithoutTheMicrophone() async throws {
        let voice = Voice()
        var open = false
        let peer = try PlaybackDevice.peer { open = $0 }
        defer { peer.close(); voice.close() }
        try await peer.accept(voice.answer(peer.offer()))
        for _ in 0..<250 where !open { try await Task.sleep(for: .milliseconds(20)) }
        #expect(open)
        var level = 0.0
        for _ in 0..<250 where level < 0.01 { try await Task.sleep(for: .milliseconds(20)); level = await peer.loudness() }
        #expect(level >= 0.01)
        #expect(AVAudioSession.sharedInstance().category == .playback)
    }

    @Test func aMacIsDrawnAsItIs() {
        let symbols = ["Mac Studio (2025)": "macstudio", "Mac mini (2024)": "macmini", "MacBook Pro (14-inch, M4, 2024)": "macbook", "MacBook Air (13-inch, M4, 2025)": "macbook",
                       "iMac (24-inch, 2024)": "desktopcomputer", "Mac Pro (2023)": "macpro.gen3"]
        for (model, symbol) in symbols {
            #expect(MacReach.symbol(model) == symbol)
            #expect(UIImage(systemName: symbol) != nil, "\(symbol)")
        }
        #expect(MacReach.symbol(nil) == "desktopcomputer")
        // An older Mac says nothing of it but its name.
        #expect(MacReach.symbol(nil, name: "Chen’s Mac Studio") == "macstudio")
        #expect(MacReach.symbol(nil, name: "Home Mac mini") == "macmini")
        #expect(MacReach.symbol("MacBook Air (13-inch, M4, 2025)", name: "Mac mini") == "macbook")
        #expect((try? JSONDecoder().decode(MacReach.self, from: Data(#"{"addresses":["a:1"]}"#.utf8))) == MacReach(addresses: ["a:1"]))
    }
}
