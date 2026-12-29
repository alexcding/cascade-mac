import Foundation
import SwiftUI
import Testing
@testable import Cascade

@MainActor final class Microphone: DictationMicrophone {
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

    /// An iPhone goes back to the list while it listens: the last words are waited for, not dropped.
    @Test func goingBackToTheListKeepsTheLastWords() async throws {
        let remote = Remote(), (_, composer) = try await box(on: remote)
        composer.draft = "Fix"
        composer.dictate()
        try await waitFor { composer.voice.phase == .listening }
        composer.voice.receivePreview("the")
        composer.covered()
        #expect(composer.voice.phase == .finishing && !composer.focused)
        try await waitFor { !composer.voice.active }
        #expect(composer.draft == "Fix final" && composer.voice.failure == nil)
        #expect(!composer.focused, "no keyboard over the chat when it is gone back to")
        #expect(await remote.dictationFrames.last?.action == .finish)
        // At rest there is nothing to end.
        composer.covered()
        #expect(!composer.voice.active && composer.draft == "Fix final")
    }

    /// Another task is picked before those are written: what was heard by then is in the first one's draft.
    @Test func anotherTaskPickedKeepsWhatWasHeard() async throws {
        let remote = Remote(), session = try #require(await remote.tasks.first)
        let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token")
        let container = AppContainer(remote: remote, store: Store(), discovery: Discovery(), reach: ReachStore(),
                                     makeDictation: { DictationCapture(microphone: Microphone()) })
        let workspace = SessionCoordinator(container: container, mac: mac)
        let other = Session(id: "other", projectId: "p", name: "Other", title: "", branch: "", worktree: "", cli: "codex")
        workspace.select(session, run: "live")
        let composer = try #require(workspace.composer)
        composer.dictate()
        try await waitFor { composer.voice.phase == .listening }
        composer.voice.receivePreview("Fix the test")
        composer.covered()
        workspace.select(other, run: "live")
        #expect(!composer.voice.active && workspace.conversation?.draft == "")
        workspace.select(session, run: "live")
        #expect(workspace.conversation?.draft == "Fix the test")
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

    /// Typing goes on over a network that loses answers: what the Mac has then is this device's own, and nothing is asked.
    @Test func aLostAnswerDoesNotStopTyping() async throws {
        let remote = Remote(), (conversation, composer) = try await box(on: remote)
        func reaches(_ text: String) async throws {
            for _ in 0..<500 where await remote.sharedDraft != text { try await Task.sleep(for: .milliseconds(10)) }
            #expect(await remote.sharedDraft == text)
        }
        await remote.loseAnswers(1)
        composer.draft = "Fix"
        let syncing = Task { await composer.synchronize() }
        defer { syncing.cancel() }
        try await reaches("Fix")
        composer.draft = "Fix the test"
        try await reaches("Fix the test")
        #expect(composer.conflict == nil && composer.draft == "Fix the test" && composer.canSend)

        // Sent at once after another that was lost, it goes as written.
        await remote.loseAnswers(1)
        composer.draft = "Fix the test now"
        try await reaches("Fix the test now")
        composer.draft = "Fix the test now, please"
        await conversation.send(run: "live")
        #expect(await remote.messages == ["Fix the test now, please"])
        #expect(conversation.sendError == nil && composer.draft.isEmpty && composer.conflict == nil)

        // What was written on the Mac itself is still asked about.
        #expect(composer.sync.lastSynced.isEmpty)
        await remote.setDraft("From the Mac")
        composer.draft = "From the phone"
        // A while is waited after an answer that did not come.
        for _ in 0..<500 where composer.conflict == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(composer.conflict == "From the Mac" && composer.draft == "From the phone")
    }

    private func box(on remote: Remote) async throws -> (ConversationViewModel, ComposerViewModel) {
        let session = try #require(await remote.tasks.first)
        let mac = PairedMac(id: "host", name: "Studio", address: "studio.local:8010", token: "token")
        let conversation = ConversationViewModel(mac: mac, session: session, remote: remote)
        return (conversation, ComposerViewModel(mac: mac, target: InputTarget(task: session.id, run: "live", mode: .chat), remote: remote,
                                                suggestions: ComposerSuggestions(mac: mac, task: session.id, remote: remote),
                                                conversation: conversation, voice: DictationCapture(microphone: Microphone())))
    }

    private func eventually(_ holds: () async -> Bool) async throws {
        for _ in 0..<500 { if await holds() { return }; try await Task.sleep(for: .milliseconds(5)) }
        Issue.record("It never came to that.")
    }

    @Test func editsGoAsTheyAreMadeAndTheMacsComeAsTheyAre() async throws {
        let remote = Remote(), (_, composer) = try await box(on: remote)
        await remote.update()
        let syncing = Task { await composer.synchronize() }
        defer { syncing.cancel() }
        let started = ContinuousClock.now
        for text in ["F", "Fi", "Fix", "Fix it"] {
            composer.draft = text
            try await eventually { await remote.sharedDraft == text }
        }
        await remote.setDraft("Fix it on the Mac")
        try await eventually { composer.draft == "Fix it on the Mac" }
        // On a timer it was half a second for each.
        #expect(ContinuousClock.now - started < .seconds(1))
        #expect(composer.conflict == nil)
    }

    @Test func editsInDifferentPlacesAreBothKept() {
        let sync = DraftSync()
        sync.resolveConflict(with: "Fix the test, please")
        // The Mac wrote before the caret, and after it.
        let before = sync.join("Fix the test, please 👍 now", caret: 27, with: "Do fix the test, please")
        #expect(before?.text == "Do fix the test, please 👍 now")
        #expect(before?.caret == before?.text.utf16.count)
        let after = sync.join("Now fix the test, please", caret: 3, with: "Fix the test, please. Thanks")
        #expect(after?.text == "Now fix the test, please. Thanks" && after?.caret == 3)
        // The caret was in what the Mac took out.
        sync.resolveConflict(with: "abcdefghij")
        let inside = sync.join("Xabcdefghij", caret: 8, with: "abc")
        #expect(inside?.text == "Xabc" && inside?.caret == 4)
        sync.resolveConflict(with: "Fix the test, please")
        #expect(sync.join("Fix the tests, please", caret: nil, with: "Fix the testing, please") == nil)
        #expect(sync.join("Fix the test, please!", caret: nil, with: "Fix the test, please?") == nil)
        #expect(sync.join("", caret: nil, with: "Fix the test, please?") == nil)
    }

    /// Every edit tried while nothing gets through is one the Mac may have, and a message with all of them would be refused.
    @Test func aMessageCarriesOnlyWhatFits() async throws {
        let sync = DraftSync(), target = InputTarget(task: "task", run: "live", mode: .chat)
        let long = String(repeating: "a", count: 6 * 1024)
        for edit in 0..<40 {
            _ = try? await sync.exchange(.init(target: target, previous: "", replacement: "\(long)\(edit)")) { _ in throw RemoteError(message: "Lost", unreachable: true) }
        }
        let known = sync.known(beside: long)
        #expect(known.first == "" && known.dropFirst().first == "\(long)39" && known.count > 5)
        #expect(known.reduce(0) { $0 + $1.utf8.count } < 100 * 1024)
    }

    @Test func anotherDraftOnTheMacDoesNotHoldUpSend() async throws {
        let remote = Remote(), (conversation, composer) = try await box(on: remote)
        await remote.update()
        await remote.setDraft("From the Mac")
        composer.draft = "From the phone"
        let syncing = Task { await composer.synchronize() }
        try await eventually { composer.conflict != nil }
        composer.draft = "From the phone too"
        #expect(composer.canSend && composer.draft == "From the phone too")
        #expect(await remote.sharedDraft == "From the Mac")
        composer.send()
        try await eventually { await remote.messages.count == 1 && !conversation.sending }
        #expect(await remote.edits.isEmpty && composer.conflict == nil)
        syncing.cancel()
        #expect(await remote.messages == ["From the phone too"])
        #expect(await remote.sharedDraft == "From the Mac")
        #expect(conversation.sendError == nil)

        // The Mac's own goes, and there is nothing left to choose.
        composer.draft = "Another"
        composer.sync.resolveConflict(with: "")
        let again = Task { await composer.synchronize() }
        defer { again.cancel() }
        try await eventually { composer.conflict == "From the Mac" }
        await remote.setDraft("")
        try await eventually { await remote.sharedDraft == "Another" }
        #expect(composer.conflict == nil && composer.draft == "Another")
    }

    /// Sent from the Mac while this device was away with more written: only that is left.
    @Test func whatTheMacSentDoesNotComeBack() async throws {
        let remote = Remote(), (_, composer) = try await box(on: remote)
        await remote.update()
        composer.sync.select("live")
        composer.sync.lastSynced = "Fix the test"
        composer.draft = "Fix the test and the docs"
        let syncing = Task { await composer.synchronize() }
        defer { syncing.cancel() }
        try await eventually { await remote.sharedDraft == "and the docs" }
        #expect(composer.draft == "and the docs" && composer.conflict == nil)
        #expect(await remote.edits == ["and the docs"])
        // One that was written anew stays whole, and so does one whose send failed.
        composer.sync.resolveConflict(with: "Fix the test")
        #expect(composer.sync.rest(of: "Fix a bug") == "Fix a bug")
        composer.sync.chatSendFailed()
        #expect(composer.sync.rest(of: "Fix the test and more") == "Fix the test and more")
    }

    /// Whether it was typed is not known, so its words are not written to the Mac again.
    @Test func filesWhoseAnswerIsLostAreNotSentAgain() async throws {
        let remote = Remote(), (conversation, composer) = try await box(on: remote)
        await remote.update()
        composer.sync.select("live")
        composer.sync.lastSynced = "something else"
        let file = DraftFile(name: "a.txt") { Data("a".utf8) }
        conversation.attach([file])
        await remote.loseSends(1)
        await conversation.send(run: "live")
        #expect(await remote.messages == [""])
        #expect(await remote.edits.isEmpty)
        #expect(conversation.sendError != nil && composer.files.count == 1)
    }

    /// The box is emptied as it is sent, with its sync still running.
    @Test func sendingDoesNotEmptyTheMacsDraftFirst() async throws {
        let remote = Remote(), (conversation, composer) = try await box(on: remote)
        await remote.setDraft("")
        composer.draft = "Fix the test"
        let syncing = Task { await composer.synchronize() }
        defer { syncing.cancel() }
        try await eventually { await remote.sharedDraft == "Fix the test" }
        try await eventually { composer.sync.lastSynced == "Fix the test" }
        let gate = await remote.pauseSends()
        let send = Task { await conversation.send(run: "live") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(await remote.edits == ["Fix the test"])
        gate.finish()
        await send.value
        #expect(await remote.messages == ["Fix the test"])
        #expect(conversation.sendError == nil && composer.draft.isEmpty)
    }

    @Test func theDraftThatIsKeptGoesAtOnce() async throws {
        let remote = Remote(), (_, composer) = try await box(on: remote)
        await remote.update()
        await remote.setDraft("From the Mac")
        composer.draft = "From the phone"
        let syncing = Task { await composer.synchronize() }
        defer { syncing.cancel() }
        try await eventually { composer.conflict != nil }
        // Its read is held for ten seconds by then.
        try await Task.sleep(for: .milliseconds(50))
        let started = ContinuousClock.now
        composer.resolveConflict(keepingThis: true)
        try await eventually { await remote.sharedDraft == "From the phone" }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test func aMessageWhoseAnswerIsLostIsTypedOnce() async throws {
        let remote = Remote(), (conversation, composer) = try await box(on: remote)
        await remote.update()
        await remote.loseSends(2)
        composer.draft = "Fix the test"
        await conversation.send(run: "live")
        #expect(await remote.messages == ["Fix the test"])
        #expect(conversation.sendError == nil && composer.draft.isEmpty && !conversation.sending)
    }

    /// An edit that came after the message would leave its words in the Mac's box.
    @Test func sendWaitsForTheEditOnItsWay() async throws {
        let remote = Remote(), (conversation, composer) = try await box(on: remote)
        await remote.update()
        let gate = await remote.slowEdits()
        composer.draft = "Fix the test"
        let syncing = Task { await composer.synchronize() }
        try await Task.sleep(for: .milliseconds(50))
        let send = Task { await conversation.send(run: "live") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await remote.messages.isEmpty)
        gate.finish()
        await send.value
        syncing.cancel()
        #expect(await remote.messages == ["Fix the test"])
        #expect(await remote.sharedDraft.isEmpty)
    }

    @Test func aRecordingGoesOnOverANetworkLostForAMoment() async throws {
        let remote = Remote(), (_, composer) = try await box(on: remote)
        await remote.losePieces(2)
        let id = UUID()
        _ = try await composer.exchange(.init(id: id, sequence: 0, action: .startAAC))
        _ = try await composer.exchange(.init(id: id, sequence: 1, action: .audio, packets: [Data([1])]))
        #expect(try await composer.exchange(.init(id: id, sequence: 2, action: .finish)) == "final")
        #expect(await remote.dictationFrames.map(\.sequence) == [0, 0, 0, 1, 2])
        // One that is given up on is not asked again.
        await remote.losePieces(1)
        await #expect(throws: RemoteError.self) { _ = try await composer.exchange(.init(id: id, sequence: 3, action: .cancel)) }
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
