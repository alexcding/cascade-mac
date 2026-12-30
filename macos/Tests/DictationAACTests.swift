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

/// A recording is written by Codex alone, a phrase at a time.
@MainActor @Suite struct RecognitionTests {
    private func packets(_ stretches: [(voice: Bool, seconds: Double)], loud: Double = 9_000) async throws -> [Data] {
        let encoder = try DictationAACEncoder()
        var packets = [Data]()
        for (voice, seconds) in stretches {
            for _ in 0..<Int(seconds * 10) {
                let samples = (0..<1_600).map { voice ? Int16(loud * sin(Double($0) * 0.12)) : 0 }
                packets += try await encoder.encode(samples.withUnsafeBytes { Data($0) })
            }
        }
        return packets + (try await encoder.encode(Data(), finishing: true))
    }

    private func recording(deadline: Duration = .seconds(20), _ transcribe: @escaping Recognition.Transcribe) throws -> Recognition {
        let recording = try Recognition(id: UUID(), target: nil, patience: .milliseconds(1), deadline: deadline, transcribe: transcribe)
        recording.ready = true
        recording.expiry = Task {}
        return recording
    }

    private func feed(_ packets: [Data], to recording: Recognition) async throws {
        for packet in packets { try recording.append([packet]) }
        for _ in 0..<200 where recording.text.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// A phone that did not hear an answer sends the same piece again.
    @Test func aPieceThatComesTwiceIsTakenOnce() async throws {
        let service = DictationService(), input = SessionInput(), id = UUID()
        let target = InputTarget(task: "task", run: "run", mode: .chat)
        service.resolve = { _ in input }
        var written = [Int]()
        service.transcribe = { written.append($0.count); return "Fix the test." }
        let said = try await packets([(true, 0.8)])
        let half = said.count / 2
        let pieces: [DictationFrame] = [
            .init(id: id, sequence: 0, action: .startAAC, target: target),
            .init(id: id, sequence: 1, action: .audio, target: target, packets: Array(said[..<half].prefix(16))),
            .init(id: id, sequence: 2, action: .finish, target: target, packets: Array(said[half...].prefix(16))),
        ]
        for piece in pieces {
            async let once = service.exchange(piece, client: "phone")
            async let again = service.exchange(piece, client: "phone")
            let (first, second) = try await (once, again)
            #expect(first == second)
            #expect(try await service.exchange(piece, client: "phone") == first)
        }
        #expect(written == [min(half, 16) + min(said.count - half, 16)])
        let words = InputRequest(target: target, recording: id, consume: true)
        #expect(try service.input(words, client: "phone") == "Fix the test.")
        #expect(try service.input(words, client: "phone") == "Fix the test.")
        #expect(throws: DictationFailure.self) { try service.input(words, client: "other") }
        // One that was missed is still told.
        await #expect(throws: DictationFailure.self) { _ = try await service.exchange(pieces[1], client: "phone") }
    }

    @Test func aPhraseIsWrittenAtItsPauseAndOnlyTheRestAtTheEnd() async throws {
        var sent = [Int]()
        let recording = try recording { sent.append($0.count); return sent.count == 1 ? "请帮我 review 一下。" : "Then merge it." }
        let all = try await packets([(false, 0.5), (true, 1), (false, 1), (true, 1)])
        try await feed(all, to: recording)
        #expect(recording.text == "请帮我 review 一下。")
        recording.ready = false
        #expect(try await recording.finish() == "请帮我 review 一下。Then merge it.")
        // Nothing is sent twice.
        #expect(sent.count == 2 && sent.reduce(0, +) <= all.count)
    }

    @Test func theSilenceAfterTheLastPhraseIsNotSent() async throws {
        var sent = 0
        let recording = try recording { _ in sent += 1; return "Run the tests." }
        try await feed(packets([(false, 0.5), (true, 1), (false, 2)]), to: recording)
        recording.ready = false
        #expect(try await recording.finish() == "Run the tests.")
        #expect(sent == 1)
    }

    @Test func aLongPauseEndsNothingAndIsNotSent() async throws {
        var sent = [Int]()
        let recording = try recording { sent.append($0.count); return sent.count == 1 ? "First." : "Second." }
        try await feed(packets([(false, 0.5), (true, 1), (false, 40), (true, 1)]), to: recording)
        recording.ready = false
        #expect(try await recording.finish() == "First. Second.")
        #expect(sent.count == 2 && sent[1] < 45)
    }

    @Test func theSoundOfTheRoomIsNotSent() async throws {
        var sent = 0
        let recording = try recording { _ in sent += 1; return "First." }
        let encoder = try DictationAACEncoder()
        var seed: UInt64 = 7
        // A room that is never the same twice, with one phrase said in it, for a minute after.
        for tenth in 0..<640 {
            let voice = (20..<30).contains(tenth), level = 60.0 + 25 * sin(Double(tenth) * 0.7)
            let samples = (0..<1_600).map { index -> Int16 in
                seed = seed &* 6_364_136_223_846_793_005 &+ 1
                let noise = (Double(seed >> 33) / Double(1 << 31) * 2 - 1) * level * 1.7
                return Int16(noise + (voice ? 9_000 * sin(Double(index) * 0.12) : 0))
            }
            let packets = try await encoder.encode(samples.withUnsafeBytes { Data($0) })
            if !packets.isEmpty { try recording.append(packets) }
            await Task.yield()
        }
        for _ in 0..<200 where recording.text.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(sent == 1)
    }

    @Test func wordsAlreadyWrittenOutliveAFailureAtTheEnd() async throws {
        var sent = 0
        let recording = try recording { _ in
            sent += 1
            if sent > 1 { throw DictationFailure("Codex did not answer.") }
            return "First."
        }
        try await feed(packets([(false, 0.5), (true, 1), (false, 1), (true, 1)]), to: recording)
        recording.ready = false
        do {
            _ = try await recording.finish()
            Issue.record("It cannot have been written.")
        } catch let failure as DictationFailure {
            #expect(failure.written == "First.")
        }
        // The last phrase was asked for twice.
        #expect(sent == 3)
    }

    @Test func aRecordingClosedWhileItsLastWordsAreWrittenEndsQuietly() async throws {
        var answer: CheckedContinuation<String, Never>?
        // As the embedded backend's: it answers whether or not it was cancelled.
        let recording = try recording { _ in await withCheckedContinuation { answer = $0 } }
        for packet in try await packets([(true, 1)]) { try recording.append([packet]) }
        recording.ready = false
        let finishing = Task { try await recording.finish() }
        while answer == nil { try await Task.sleep(for: .milliseconds(5)) }
        recording.close()
        answer?.resume(returning: "Too late.")
        await #expect(throws: CancellationError.self) { try await finishing.value }
    }

    @Test func theEndIsNotWaitedForPastItsTime() async throws {
        var answers = [CheckedContinuation<String, Never>]()
        let recording = try recording(deadline: .milliseconds(200)) { _ in await withCheckedContinuation { answers.append($0) } }
        for packet in try await packets([(true, 1)]) { try recording.append([packet]) }
        recording.ready = false
        await #expect(throws: DictationFailure.self) { try await recording.finish() }
        for answer in answers { answer.resume(returning: "Late.") }
    }

    @Test func phrasesThatEndWhileOneIsWrittenGoTogether() async throws {
        var first: CheckedContinuation<String, Never>?
        var sent = [Int]()
        let recording = try recording {
            sent.append($0.count)
            if sent.count == 1 { return await withCheckedContinuation { first = $0 } }
            return "The rest."
        }
        for packet in try await packets([(false, 0.5), (true, 1), (false, 1)]) { try recording.append([packet]) }
        while first == nil { try await Task.sleep(for: .milliseconds(5)) }
        // Three more, with waits between them that are not sent.
        for packet in try await packets(Array(repeating: [(false, 8), (true, 1), (false, 1)], count: 3).flatMap { $0 }) { try recording.append([packet]) }
        first?.resume(returning: "First.")
        recording.ready = false
        #expect(try await recording.finish() == "First. The rest.")
        #expect(sent.count == 2 && sent[1] < 150)
    }

    @Test func aPhraseStillBeingWrittenWhenTimeIsUpIsTold() async throws {
        var stuck: CheckedContinuation<String, Never>?
        let recording = try recording(deadline: .milliseconds(200)) { _ in
            if stuck == nil { return await withCheckedContinuation { stuck = $0 } }
            return "Last."
        }
        for packet in try await packets([(false, 0.5), (true, 1), (false, 1)]) { try recording.append([packet]) }
        while stuck == nil { try await Task.sleep(for: .milliseconds(5)) }
        for packet in try await packets([(true, 1)]) { try recording.append([packet]) }
        recording.ready = false
        do {
            _ = try await recording.finish()
            Issue.record("The first cannot have been written.")
        } catch let failure as DictationFailure {
            #expect(failure.written == "[…] Last.")
        }
        stuck?.resume(returning: "First.")
    }

    @Test func aPhraseAfterAFailedOneIsKept() async throws {
        var sent = 0
        let recording = try recording { packets in
            sent += 1
            if sent == 1 { return "First." }
            // The long one fails, the short one does not.
            if packets.count > 200 { throw DictationFailure("Codex did not answer.") }
            return "Last."
        }
        try await feed(packets([(false, 0.5), (true, 1), (false, 1)]), to: recording)
        recording.ready = false
        for packet in try await packets([(true, 15), (false, 1), (true, 8)]) { try recording.append([packet]) }
        do {
            _ = try await recording.finish()
            Issue.record("Some of it cannot have been written.")
        } catch let failure as DictationFailure {
            #expect(failure.written == "First. […] Last.")
        }
    }

    @Test func aVoiceTooQuietForTheGateIsStillWritten() async throws {
        var sent = 0
        let recording = try recording { _ in sent += 1; return sent == 1 ? "First." : "Softly." }
        try await feed(packets([(false, 0.5), (true, 1), (false, 1)]), to: recording)
        // Under the gate's least level, over silence.
        for packet in try await packets([(true, 1)], loud: 100) { try recording.append([packet]) }
        recording.ready = false
        let words = try await recording.finish()
        #expect(words == "First. Softly.")
    }

    @Test func noPieceIsLongerThanCodexCanAnswer() async throws {
        var sent = [Int]()
        let recording = try recording { sent.append($0.count); return "Words." }
        // A minute of syllables, with no breath between them long enough to cut at.
        for packet in try await packets(Array(repeating: [(true, 0.3), (false, 0.1)], count: 150).flatMap { $0 }) {
            try recording.append([packet])
            await Task.yield()
        }
        recording.ready = false
        _ = try await recording.finish()
        #expect(sent.count >= 3 && sent.allSatisfy { $0 <= 313 })
    }

    @Test func aCodexThatDoesNotAnswerIsToldWhileTheMicrophoneIsOn() async throws {
        let recording = try recording { _ in throw DictationFailure("Codex did not answer.") }
        await #expect(throws: DictationFailure.self) {
            for _ in 0..<8 {
                for packet in try await packets([(false, 0.5), (true, 1), (false, 1)]) { try recording.append([packet]) }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    @Test func aPhraseThatCouldNotBeWrittenGoesWithTheRest() async throws {
        var sent = [Int]()
        let recording = try recording {
            sent.append($0.count)
            if sent.count == 1 { throw DictationFailure("Codex did not answer.") }
            return "All of it."
        }
        let all = try await packets([(false, 0.5), (true, 1), (false, 1), (true, 1)])
        for packet in all { try recording.append([packet]) }
        for _ in 0..<200 where recording.text.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        recording.ready = false
        // Asked for again at once, and the rest after it.
        #expect(try await recording.finish() == "All of it. All of it.")
        #expect(sent.count == 3 && sent[0] == sent[1])
    }

    @Test func phrasesAreSpacedAsTheirLanguagesAre() {
        #expect(Recognition.joining("", "Hello.") == "Hello.")
        #expect(Recognition.joining("Hello.", "Open it.") == "Hello. Open it.")
        #expect(Recognition.joining("请看一下。", "谢谢") == "请看一下。谢谢")
        #expect(Recognition.joining("안녕하세요.", "고마워요") == "안녕하세요. 고마워요")
    }
}
