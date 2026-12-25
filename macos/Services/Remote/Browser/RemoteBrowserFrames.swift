import CoreMedia
import Foundation

/// The host derives the viewer identity from the paired connection. No URLs,
/// website data, scripts or arbitrary native events are in this protocol.
struct RemoteBrowserRequest: Codable, Sendable {
    struct Input: Codable, Sendable {
        let x: Double
        let y: Double
        var scroll: Double?
    }
    let task: String
    var tab: String?
    let width: Int
    let height: Int
    var cursor: String?
    var input: Input?
    // Older clients require a full video sample on every read.
    var lowData: Bool?
    // A delayed close must never release a later visit from the same device.
    var stream: String?
    var close: Bool?

    static func viewport(_ size: CGSize) -> CGSize {
        guard size.width >= 64, size.height >= 64 else { return .zero }
        let scale = min(1, 2048 / max(size.width, size.height))
        return CGSize(width: floor(size.width * scale), height: floor(size.height * scale))
    }
}

struct RemoteBrowserFrame: Codable, Sendable {
    struct Tab: Codable, Identifiable, Sendable, Equatable {
        let id: String
        let title: String
    }

    let cursor: String
    let tab: String
    let tabs: [Tab]
    var document: String = ""
    var acceptsInput = false
    // HEVC length-prefixed access unit and VPS/SPS/PPS.
    var packet: Data?
    var parameters: [Data]?
    var unchanged: Bool?
    var missedTap: Bool?

    func sample() throws -> CMSampleBuffer {
        guard let packet, !packet.isEmpty, packet.count <= 4 * 1024 * 1024,
              let parameters, (3...8).contains(parameters.count),
              parameters.allSatisfy({ !$0.isEmpty && $0.count < 65536 }) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let format = try CMVideoFormatDescription(hevcParameterSets: parameters)
        let size = format.dimensions
        guard (1...2048).contains(size.width), (1...2048).contains(size.height) else {
            throw CocoaError(.coderReadCorrupt)
        }
        let buffer = try CMBlockBuffer(length: packet.count)
        try packet.withUnsafeBytes { try buffer.replaceDataBytes(with: $0) }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        let sample = try CMSampleBuffer(dataBuffer: buffer, formatDescription: format, numSamples: 1,
                                        sampleTimings: [timing], sampleSizes: [packet.count])
        sample.sampleAttachments[0][.displayImmediately] = true
        return sample
    }
}

typealias RemoteBrowserRead = @Sendable (RemoteBrowserRequest) async throws -> RemoteBrowserFrame
