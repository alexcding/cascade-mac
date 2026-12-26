import Foundation
import SwiftUI
import Testing
@testable import Cascade

@MainActor private final class Microphone: DictationMicrophone {
    let audio = AsyncThrowingStream<Data, Error>.makeStream()
    var allowed = true
    var stopped = false
    func permission() async -> Bool { allowed }
    func start() throws -> AsyncThrowingStream<Data, Error> { audio.stream }
    func stop() {
        stopped = true
        audio.continuation.finish()
    }
}

@MainActor @Suite(.serialized) struct DictationTests {
    @Test func mobileCaptureUploadsOnlyAACAndFlushesTheLastPacketOnSend() async throws {
        let source = Microphone(), capture = DictationCapture(microphone: source)
        var frames = [DictationFrame]()
        var sent = [String]()
        capture.start { frame in
            frames.append(frame)
            return frame.action == .finish ? "done" : ""
        } insert: { if capture.shouldSend { sent.append($0) } }
        let samples = (0..<3200).map { Int16(12_000 * sin(Double($0) * 0.12)) }
        for _ in 0..<5 { source.audio.continuation.yield(samples.withUnsafeBytes { Data($0) }) }
        try await waitFor { frames.count >= 2 || capture.failure != nil }
        capture.finish(send: true)
        try await waitFor { !capture.active }
        #expect(capture.failure == nil)
        #expect(frames.first?.action == .startAAC && frames.last?.action == .finish)
        #expect(frames.last?.packets.isEmpty == false)
        #expect(frames.map(\.sequence) == Array(frames.indices))
        let bytes = try JSONEncoder().encode(frames)
        #expect(bytes.count < 8_000)
        #expect(sent == ["done"])
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !ready(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(ready())
    }

    /// What is said before the Mac takes the recording is kept, and a slow network is sent several pieces at once.
    @Test func recordingStartsAtOnceAndKeepsUpWithASlowNetwork() async throws {
        let source = Microphone(), bytes = Data(count: 6400)
        let capture = DictationCapture(microphone: source)
        var frames = [DictationFrame]()
        var held = [CheckedContinuation<Void, Never>]()
        capture.start { frame in
            frames.append(frame)
            await withCheckedContinuation { held.append($0) }
            return frame.action == .finish ? "all of it" : ""
        } insert: { _ in }
        try await waitFor { capture.phase == .listening && held.count == 1 }
        #expect(capture.previewID == nil, "the Mac knows of no recording yet")
        for _ in 0..<10 { source.audio.continuation.yield(bytes) }
        try await waitFor { capture.wave.bars.count >= 40 }
        #expect(frames.map(\.action) == [.startAAC])
        held.removeFirst().resume()
        try await waitFor { held.count == 1 }
        #expect(capture.previewID == capture.recordingID && frames[1].packets.count == 16)
        capture.finish()
        while capture.active {
            if held.isEmpty { try await Task.sleep(for: .milliseconds(5)) } else { held.removeFirst().resume() }
        }
        #expect(capture.failure == nil && frames.last?.action == .finish)
        #expect(frames.map(\.sequence) == Array(frames.indices))
        #expect(frames.count < 6 && frames.allSatisfy { $0.packets.count <= 16 })
        #expect(frames.map(\.packets.count).reduce(0, +) >= 2 * 16_000 / 1024)
    }

    @Test func aRecordingTheMacRefusesSaysWhy() async throws {
        let source = Microphone(), capture = DictationCapture(microphone: source)
        capture.start { frame in
            if frame.action == .startAAC { throw DictationFailure("The Mac is busy transcribing.") }
            return ""
        } insert: { _ in Issue.record("Nothing was heard") }
        try await waitFor { capture.phase == .listening || !capture.active }
        source.audio.continuation.yield(Data(count: 6400))
        try await waitFor { !capture.active }
        #expect(source.stopped && capture.failure == "The Mac is busy transcribing.")
    }

    @Test func onlyTheFinalTranscriptEntersTheDraft() async throws {
        let source = Microphone(), bytes = Data(count: 6400)
        let capture = DictationCapture(microphone: source)
        var frames = [DictationFrame]()
        var draft = "existing"
        capture.start { frame in
            frames.append(frame)
            return frame.action == .finish ? "run\ntests" : "run"
        } insert: { draft += " " + $0 }
        source.audio.continuation.yield(bytes)
        try await waitFor { capture.preview == "run" }
        #expect(draft == "existing")
        capture.finish()
        try await waitFor { !capture.active }
        #expect(source.stopped && draft == "existing run tests")
        #expect(frames.map(\.action) == [.startAAC, .audio, .finish])
        #expect(frames.map(\.sequence) == [0, 1, 2])
        #expect(Set(frames.map(\.id)).count == 1)
        #expect(!frames[1].packets.isEmpty)
    }

    @Test func aRecordingLeftWithItsTaskIsStillCancelledOnTheMac() async throws {
        let remote = Remote(), session = try #require(await remote.tasks.first)
        let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token")
        let target = InputTarget(task: session.id, run: "live", mode: .chat)
        weak var left: ComposerViewModel?
        do {
            let conversation = ConversationViewModel(mac: mac, session: session, remote: remote)
            let composer = ComposerViewModel(mac: mac, target: target, remote: remote,
                                             suggestions: ComposerSuggestions(mac: mac, task: session.id, remote: remote),
                                             conversation: conversation, voice: DictationCapture(microphone: Microphone()))
            left = composer
            composer.dictate()
            try await waitFor { composer.voice.phase == .listening }
            composer.voice.cancel()
        }
        #expect(left == nil)
        for _ in 0..<200 where await remote.dictationFrames.last?.action != .cancel { try await Task.sleep(for: .milliseconds(10)) }
        let last = await remote.dictationFrames.last
        #expect(last?.action == .cancel && last?.target == target)
    }

    /// Begun with the cursor in the box it goes on there; begun at rest and sent, it brings up no keyboard.
    @Test(arguments: [true, false]) func dictationGoesOnWhereTheCursorWas(typing: Bool) async throws {
        let remote = Remote(), session = try #require(await remote.tasks.first)
        let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token")
        let conversation = ConversationViewModel(mac: mac, session: session, remote: remote)
        let composer = ComposerViewModel(mac: mac, target: InputTarget(task: session.id, run: "live", mode: .chat), remote: remote,
                                         suggestions: ComposerSuggestions(mac: mac, task: session.id, remote: remote),
                                         conversation: conversation, voice: DictationCapture(microphone: Microphone()))
        composer.focused = typing
        composer.dictate()
        #expect(composer.dictatesInline == typing && composer.focused == typing)
        try await waitFor { composer.voice.phase == .listening }
        composer.voice.cancel()
        #expect(!composer.voice.active && composer.focused == typing)
    }

    /// The words come in where the cursor was, with the rest of the draft around them, and cancelled nothing has moved.
    @Test func wordsHeardGoWhereTheCursorWas() async throws {
        let remote = Remote(), session = try #require(await remote.tasks.first)
        let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token")
        let conversation = ConversationViewModel(mac: mac, session: session, remote: remote)
        let composer = ComposerViewModel(mac: mac, target: InputTarget(task: session.id, run: "live", mode: .chat), remote: remote,
                                         suggestions: ComposerSuggestions(mac: mac, task: session.id, remote: remote),
                                         conversation: conversation, voice: DictationCapture(microphone: Microphone()))
        func caret() -> Int? {
            guard case .selection(let range)? = composer.cursor?.indices, range.isEmpty else { return nil }
            return range.lowerBound.utf16Offset(in: composer.text)
        }
        composer.draft = "Fix the test"
        composer.selection = TextSelection(insertionPoint: String.Index(utf16Offset: 7, in: composer.draft))
        composer.focused = true
        composer.dictate()
        #expect(composer.text == "Fix the test" && caret() == 7, "Nothing moves before a word is heard")
        try await waitFor { composer.voice.phase == .listening }
        composer.voice.receivePreview("login")
        #expect(composer.text == "Fix the login test" && caret() == 13)
        composer.text = "Fix the sign-in test"
        #expect(composer.voice.preview == "sign-in" && composer.text == "Fix the sign-in test")
        composer.text = "Break the sign-in test"
        #expect(composer.text == "Fix the sign-in test", "Only what was heard is edited")
        #expect(composer.draft == "Fix the test")
        composer.voice.cancel()
        #expect(composer.text == "Fix the test" && caret() == 7)
    }

    @Test func theWaveCountsEveryBarItEverHad() {
        var wave = DictationWave()
        for _ in 0..<30 { wave.append(Data(count: 32_000)) }
        #expect(wave.said == 600 && wave.bars.count == 400)
    }

    @Test func cancellationDiscardsALateResponse() async throws {
        let source = Microphone(), capture = DictationCapture(microphone: source)
        var reply: CheckedContinuation<String, Never>?
        var cancelled = false
        capture.start { frame in
            if frame.action == .cancel { cancelled = true }
            if frame.action == .finish { return await withCheckedContinuation { reply = $0 } }
            return ""
        } insert: { _ in Issue.record("Cancelled recording edited a draft") }
        try await waitFor { capture.phase == .listening }
        capture.finish()
        try await waitFor { reply != nil }
        capture.cancel()
        reply?.resume(returning: "too late")
        try await waitFor { cancelled }
        #expect(!capture.active && capture.preview.isEmpty && capture.failure == nil)
    }

    @Test func sendStopsCaptureOnceAndKeepsCorrections() async throws {
        let source = Microphone(), capture = DictationCapture(microphone: source)
        var sent = [String]()
        capture.start { frame in
            if frame.action == .finish {
                #expect(source.stopped)
                return "Review the code and add tests."
            }
            return ""
        } insert: { if capture.shouldSend { sent.append($0) } }
        try await waitFor { capture.phase == .listening }
        capture.receivePreview("review the code")
        capture.preview = "Review the CLI"
        capture.finish(send: true)
        capture.finish(send: true)
        try await waitFor { !capture.active }
        #expect(sent == ["Review the CLI and add tests."])
    }

    @Test func ambiguousMacCorrectionRequiresReviewOnThePhone() async throws {
        let capture = DictationCapture(microphone: Microphone())
        var restored = ""
        capture.start { frame in
            guard frame.action == .finish else { return "" }
            let result = DictationResult(text: "both versions", needsReview: true)
            return capture.finalTranscript(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
        } insert: { words in
            #expect(!capture.shouldSend)
            restored = words
        }
        try await waitFor { capture.phase == .listening }
        capture.finish(send: true)
        try await waitFor { !capture.active }
        #expect(restored == "both versions" && capture.failure != nil)
    }

    @Test func aFailedModelTurnRestoresPreviewWithoutSendingIt() async throws {
        let source = Microphone(), capture = DictationCapture(microphone: source)
        var restored = ""
        capture.start { frame in
            if frame.action == .finish { throw DictationFailure("No model") }
            return ""
        } insert: {
            #expect(!capture.shouldSend)
            restored = $0
        }
        try await waitFor { capture.phase == .listening }
        capture.receivePreview("correct this")
        capture.finish(send: true)
        try await waitFor { !capture.active }
        #expect(restored == "correct this" && capture.failure == "No model")
    }

    @Test func aDeletedSuffixStaysDeletedThroughPreviewAndFinalization() {
        var draft = DictationDraft()
        draft.receive("Review the code now")
        draft.edit("Review the code")
        draft.receive("Review the code now and add tests")
        #expect(draft.text == "Review the code and add tests")
        draft.receive("Review the code now, and add tests.")
        #expect(draft.text == "Review the code, and add tests.")
    }

    @Test func anAcknowledgedCorrectionIsNotAddedAgain() {
        let capture = DictationCapture(microphone: Microphone())
        capture.receivePreview("Check the code")
        capture.preview = "Check the Swift code"
        #expect(capture.editBase == "Check the code")
        capture.receivePreview("Check the Swift code", acknowledging: "Check the Swift code")
        #expect(capture.editBase == nil)
        capture.receivePreview("Check the Swift code and tests.")
        #expect(capture.preview == "Check the Swift code and tests.")
    }

    @Test func aPreviewConflictStaysPrivateAndBlocksSendEvenAfterALateAcknowledgement() async throws {
        let capture = DictationCapture(microphone: Microphone())
        var restored = ""
        capture.start { frame in
            frame.action == .finish ? "delete old output" : ""
        } insert: { words in
            #expect(!capture.shouldSend && capture.requiresReview)
            restored = words
        }
        try await waitFor { capture.phase == .listening }
        capture.receivePreview("check old output")
        capture.preview = "keep old output"
        capture.receivePreview("delete old output", acknowledging: "keep old output")
        #expect(capture.editBase == nil)
        let combined = capture.preview
        capture.receivePreview(combined, acknowledging: combined)
        #expect(capture.editBase == nil)
        capture.finish(send: true)
        try await waitFor { !capture.active }
        #expect(restored == "keep old output delete old output")
    }

    @Test func permissionDenialDoesNotContactTheMac() async throws {
        let source = Microphone(), capture = DictationCapture(microphone: source)
        source.allowed = false
        capture.start { _ in Issue.record("Unexpected remote request"); return "" }
            insert: { _ in Issue.record("Unexpected insertion") }
        try await waitFor { !capture.active }
        #expect(capture.failure != nil)
    }
}

@MainActor @Test func editsDuringASyncCannotSilentlyReplaceNewMacText() {
    let sync = DraftSync()
    sync.select("run")
    let first = sync.merge(sent: "", current: "", remote: "start")
    #expect(first)
    let race = sync.merge(sent: "start", current: "typing", remote: "Mac changed")
    #expect(!race)
    #expect(sync.lastSynced == "start")
    let ack = sync.merge(sent: "typing", current: "typing more", remote: "typing")
    #expect(ack)
    sync.select("run")
    #expect(sync.lastSynced == "typing")
    let collision = sync.merge(sent: "typing more", current: "typing more", remote: "concurrent")
    #expect(!collision)
    sync.select("new run")
    #expect(sync.lastSynced.isEmpty)
}

@Test func correctedSpeechKeepsTheContinuationAcrossChangedBoundaries() {
    var draft = DictationDraft()
    draft.receive("今天开会")
    draft.edit("明天开会")
    draft.receive("今天，开会后检查代码")
    #expect(draft.text == "明天开会后检查代码")
    #expect(!draft.needsReview)
    draft = DictationDraft()
    draft.receive("check the data base")
    draft.edit("check staging")
    draft.receive("Check the database and send the report")
    #expect(draft.text == "check staging and send the report")
    draft.receive("Look up the records before publishing")
    #expect(draft.needsReview && draft.text.hasSuffix("before publishing"))
}

@MainActor @Test func chatSendWaitsForAnEditAlreadyOnTheWire() async throws {
    let target = InputTarget(task: "task", run: "live", mode: .chat)
    let sync = DraftSync()
    sync.select(target.run)
    let gate = AsyncStream<Void>.makeStream()
    var started = false
    var shared = ""
    let input: DraftSync.Input = { request in
        if request.replacement == "part" {
            started = true
            for await _ in gate.stream {}
        }
        if let text = request.replacement, request.previous == shared { shared = text }
        return shared
    }
    let edit = Task {
        try await sync.exchange(.init(target: target, previous: "", replacement: "part"), using: input)
    }
    while !started { await Task.yield() }
    edit.cancel()
    let flush = Task { try await sync.flushChat("part two", target: target, using: input) }
    gate.continuation.finish()
    try await flush.value
    #expect(shared == "part two" && sync.lastSynced == shared)
}

@MainActor @Test func dictatedSendRequiresTheUnderlyingSharedDraftToStillMatch() async throws {
    let target = InputTarget(task: "task", run: "run", mode: .chat)
    let sync = DraftSync()
    sync.select(target.run)
    sync.lastSynced = "old draft"
    for value in ["", "Mac edit", "old draft"] {
        let conflict = try await sync.checkBeforeSending("old draft", target: target) { request in
            #expect(request.recording == nil && request.replacement == nil && request.previous == nil)
            return value
        }
        #expect(conflict == (value == "old draft" ? nil : value))
    }
}
