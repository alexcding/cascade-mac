import AVFoundation

/// AAC-LC at 16 kHz mono. Each packet represents 1,024 samples (64 ms).
/// Each recording owns its converters so that adjacent packets share codec state.
enum DictationAAC {
    static let frames = 1_024
    static let maxPacket = 768
    static let bitRate = 24_000
    /// The person ends a recording. This many seconds only ends one that was forgotten.
    static let longest = 3_600

    static func formats() throws -> (pcm: AVAudioFormat, aac: AVAudioFormat) {
        guard let pcm = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false),
              let aac = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                                                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: bitRate]) else {
            throw DictationFailure("AAC audio is unavailable.")
        }
        return (pcm, aac)
    }

    static func encoder() throws -> AVAudioConverter {
        let (pcm, aac) = try formats()
        guard let encoder = AVAudioConverter(from: pcm, to: aac) else { throw DictationFailure("AAC encoding is unavailable.") }
        encoder.bitRateStrategy = AVAudioBitRateStrategy_Constant
        encoder.bitRate = bitRate
        return encoder
    }
}

/// Run conversion outside the microphone callback and the main actor. Feed each
/// converter exactly the samples it requests. Only Stop signals end of stream.
actor DictationAACEncoder {
    private let converter: AVAudioConverter
    private var hasInput = false

    init() throws { converter = try DictationAAC.encoder() }

    func encode(_ pcm: Data, finishing: Bool = false) throws -> [Data] {
        guard pcm.count.isMultiple(of: 2), pcm.count <= 32_000 else { throw DictationFailure("Invalid microphone audio.") }
        if !pcm.isEmpty { hasInput = true }
        guard hasInput else { return [] }
        let format = converter.inputFormat
        var offset = 0
        var packets = [Data]()
        while true {
            let output = AVAudioCompressedBuffer(format: converter.outputFormat, packetCapacity: 1,
                                                 maximumPacketSize: converter.maximumOutputPacketSize)
            var error: NSError?
            let result = converter.convert(to: output, error: &error) { requested, status in
                guard offset < pcm.count else {
                    status.pointee = finishing ? .endOfStream : .noDataNow
                    return nil
                }
                let size = min(Int(requested) * 2, pcm.count - offset)
                guard size > 0, let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(size / 2)),
                      let samples = input.int16ChannelData?[0] else {
                    status.pointee = .noDataNow
                    return nil
                }
                input.frameLength = input.frameCapacity
                pcm.copyBytes(to: UnsafeMutableRawBufferPointer(start: samples, count: size), from: offset..<(offset + size))
                offset += size
                status.pointee = .haveData
                return input
            }
            if let error { throw error }
            if output.packetCount == 1 {
                packets.append(Data(bytes: output.data, count: Int(output.byteLength)))
            }
            if result == .haveData && output.packetCount == 1 { continue }
            guard offset == pcm.count, result == (finishing ? .endOfStream : .inputRanDry) else {
                throw DictationFailure("Failed to encode microphone audio.")
            }
            return packets
        }
    }
}

#if os(macOS)
/// Decode once, to hear where the pauses are. Keep the original packets for
/// Astra so there is no second lossy encode when the person presses Send.
final class DictationAACDecoder {
    private let converter: AVAudioConverter
    private(set) var packets = [Data]()

    init() throws {
        let (pcm, aac) = try DictationAAC.formats()
        guard let converter = AVAudioConverter(from: aac, to: pcm) else { throw DictationFailure("AAC decoding is unavailable.") }
        self.converter = converter
    }

    func append(_ batch: [Data]) throws -> Data {
        let invalid = DictationFailure("Invalid or excessive AAC dictation audio.")
        guard (1...16).contains(batch.count),
              (packets.count + batch.count) * DictationAAC.frames <= (DictationAAC.longest + 5) * 16_000,
              batch.allSatisfy({ (1...DictationAAC.maxPacket).contains($0.count) }) else { throw invalid }
        var pcm = Data()
        for packet in batch {
            let input = AVAudioCompressedBuffer(format: converter.inputFormat, packetCapacity: 1,
                                                maximumPacketSize: DictationAAC.maxPacket)
            packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
            input.packetCount = 1
            input.byteLength = UInt32(packet.count)
            guard let description = input.packetDescriptions,
                  let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: UInt32(DictationAAC.frames)),
                  let samples = output.int16ChannelData?[0] else { throw invalid }
            description.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: input.byteLength)
            var supplied = false
            var error: NSError?
            let result = converter.convert(to: output, error: &error) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return input
            }
            guard result == .haveData, supplied, output.frameLength == DictationAAC.frames else { throw invalid }
            pcm.append(Data(bytes: samples, count: Int(output.frameLength) * 2))
        }
        packets.append(contentsOf: batch)
        return pcm
    }

    /// The stream format is fixed. Generate the AAC configuration locally
    /// instead of accepting a container header or codec settings from a peer.
    @concurrent static func recording(_ packets: [Data]) async throws -> URL {
        let invalid = DictationFailure("Could not package the AAC recording.")
        let encoder = try DictationAAC.encoder()
        guard !packets.isEmpty, let cookie = encoder.magicCookie, !cookie.isEmpty else { throw invalid }
        var format = encoder.outputFormat.streamDescription.pointee
        format.mFramesPerPacket = UInt32(DictationAAC.frames)
        format.mFormatFlags = 2 // MPEG-4 Audio Object Type 2, AAC-LC
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CascadeVoice", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("\(UUID().uuidString).m4a")
        var file: AudioFileID?
        var keep = false
        defer { if !keep { try? FileManager.default.removeItem(at: url) } }
        guard AudioFileCreateWithURL(url as CFURL, kAudioFileM4AType, &format, [], &file) == noErr, let file else { throw invalid }
        do {
            guard cookie.withUnsafeBytes({ AudioFileSetProperty(file, kAudioFilePropertyMagicCookieData,
                                                               UInt32(cookie.count), $0.baseAddress!) }) == noErr else { throw invalid }
            for (index, packet) in packets.enumerated() {
                var count: UInt32 = 1
                var description = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
                let status = packet.withUnsafeBytes {
                    AudioFileWritePackets(file, false, UInt32(packet.count), &description, Int64(index), &count, $0.baseAddress!)
                }
                guard status == noErr, count == 1 else { throw invalid }
            }
        } catch {
            AudioFileClose(file)
            throw error
        }
        guard AudioFileClose(file) == noErr else { throw invalid }
        keep = true
        return url
    }
}
#endif
