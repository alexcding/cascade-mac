import AVFoundation
import Testing

@Suite struct DictationAACTests {
    @Test func streamingAACPreviewsBeforeStopAndPackagesTheOriginalAudio() async throws {
        let encoder = try DictationAACEncoder()
        let decoder = try DictationAACDecoder()
        let samples = (0..<3200).map { Int16(12_000 * sin(Double($0) * 0.12)) }
        let input = samples.withUnsafeBytes { Data($0) }
        var decoded = Data()
        for _ in 0..<5 {
            let packets = try await encoder.encode(input)
            decoded.append(try decoder.append(packets))
        }
        #expect(decoded.count > 24_000 && decoded.contains { $0 != 0 })
        let tail = try await encoder.encode(Data(), finishing: true)
        decoded.append(try decoder.append(tail))
        #expect(decoded.count >= 32_000)
        let url = try await DictationAACDecoder.recording(decoder.packets)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
        #expect(file.fileFormat.sampleRate == 16_000 && file.fileFormat.channelCount == 1)
        #expect((15_900...17_024).contains(file.length))
        let bytes = try Data(contentsOf: url)
        #expect(bytes.range(of: decoder.packets.reduce(Data(), +)) != nil)
    }

    @Test func oversizedOrMissingPacketsAreRejectedBeforeDecode() throws {
        let decoder = try DictationAACDecoder()
        #expect(throws: DictationFailure.self) { try decoder.append([]) }
        #expect(throws: DictationFailure.self) { try decoder.append([Data()]) }
        #expect(throws: DictationFailure.self) { try decoder.append([Data(count: 769)]) }
        #expect(throws: DictationFailure.self) { try decoder.append(Array(repeating: Data(count: 20), count: 17)) }
        #expect(decoder.packets.isEmpty)
    }
}
