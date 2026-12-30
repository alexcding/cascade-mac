import AppKit
import AVFoundation
import Foundation
import Testing
@testable import Cascade

@Suite struct VoiceWireTests {
    @Test func aRequestCarriesWhatIsOnScreenAndTheCommandsThatCanRun() throws {
        let targets = VoiceTargets(sessions: [.init(id: "s1", name: "payments")], current: "s1",
                                   tabs: [.init(id: "p1", name: "GitHub")], tools: [.changes, .terminal],
                                   commands: [.runProject, .newSession])
        let request = VoiceWire.request(cli: .codex, heard: ["run it", "运行"], targets: targets)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as! [String: Any]
        #expect(json["cli"] as? String == "codex")
        #expect(json["heard"] as? [String] == ["run it", "运行"])
        #expect(json["current"] as? String == "s1")
        #expect(json["tools"] as? [String] == ["changes", "terminal"])
        let commands = json["commands"] as? [[String: String]]
        #expect(commands?.map { $0["id"] } == ["runProject", "newSession"])
        // Names as the menus have them, without their ellipsis.
        #expect(commands?.last?["name"] == "New Session")
    }

    @Test func aReplyBecomesCommandsAndWhatNamesNothingIsDropped() throws {
        let data = Data(#"{"for_app":true,"understood":"payments, then its diff","actions":[{"action":"session","target":"s1"},{"action":"tool","target":"changes"},{"action":"command","target":"runProject"},{"action":"command","target":"rm"},{"action":"tool","target":"nope"},{"action":"next_tab","target":""},{"action":"dance","target":""}]}"#.utf8)
        let intent = VoiceWire.intent(try JSONDecoder().decode(VoiceWire.Reply.self, from: data))
        #expect(intent.commands == [.session("s1"), .tool(.changes), .command(.runProject), .nextTab])
        #expect(intent.forApp)
        #expect(intent.understood == "payments, then its diff")
    }

    @Test func updatesAndTheSessionShortcutsAreNotOffered() {
        #expect(!VoiceWire.offered(.checkForUpdates))
        #expect(!VoiceWire.offered(.session3))
        #expect(VoiceWire.offered(.runProject))
        #expect(VoiceWire.offered(.clearConversation))
    }
}

@Suite struct VoiceGateTests {
    @Test func aPhraseBeginsAfterItsOnsetAndEndsAfterItsSilence() {
        var gate = VoiceGate()
        #expect(gate.step(rms: 0.001, seconds: 0.1) == .idle)
        #expect(gate.step(rms: 0.2, seconds: 0.1) == .idle)
        #expect(gate.step(rms: 0.2, seconds: 0.1) == .began)
        #expect(gate.step(rms: 0.2, seconds: 0.1) == .speaking)
        // A breath is not the end.
        #expect(gate.step(rms: 0.001, seconds: 0.2) == .speaking)
        #expect(gate.step(rms: 0.2, seconds: 0.1) == .speaking)
        #expect(gate.step(rms: 0.001, seconds: 0.2) == .speaking)
        #expect(gate.step(rms: 0.001, seconds: 0.2) == .ended)
        #expect(gate.step(rms: 0.001, seconds: 0.1) == .idle)
    }

    @Test func aClickIsNotAPhraseAndAVoiceRunningOnIsDroppedToTheNextPause() {
        var gate = VoiceGate()
        #expect(gate.step(rms: 0.001, seconds: 0.5) == .idle)
        #expect(gate.step(rms: 0.5, seconds: 0.05) == .idle)
        #expect(gate.step(rms: 0.001, seconds: 0.05) == .idle)
        #expect(gate.step(rms: 0.5, seconds: 0.05) == .idle)
        var steps: [VoiceGate.Step] = []
        // Twenty seconds of talk, words with short gaps between them (a steady tone is the room's).
        for index in 0..<200 { steps.append(gate.step(rms: index % 2 == 0 ? 0.5 : 0.001, seconds: 0.1)) }
        // Dictation, a call: past the longest phrase it is dropped, never ended and sent, and the
        // rest of it is no phrase either.
        #expect(steps.filter { $0 == .began }.count == 1)
        #expect(steps.filter { $0 == .overran }.count == 1)
        #expect(!steps.contains(.ended))
        #expect(steps.suffix(50).allSatisfy { $0 == .idle })
        // After a pause, the next voice is a phrase again.
        #expect(gate.step(rms: 0.001, seconds: 0.4) == .idle)
        #expect(gate.step(rms: 0.5, seconds: 0.2) == .began)
    }

    @Test func theFirstAudioIsTheRoomNotAVoice() {
        // A room a little above the least level is not one long phrase from the start.
        var gate = VoiceGate()
        var steps: [VoiceGate.Step] = []
        for _ in 0..<50 { steps.append(gate.step(rms: 0.006, seconds: 0.1)) }
        #expect(steps.allSatisfy { $0 == .idle })
        #expect(gate.step(rms: 0.03, seconds: 0.2) == .began)
    }

    @Test func aLoudRoomRaisesWhatCountsAsAVoice() {
        var gate = VoiceGate()
        for _ in 0..<200 { _ = gate.step(rms: 0.02, seconds: 0.1) }
        // The fan's own level is no voice once it has been heard for a while.
        var steps: [VoiceGate.Step] = []
        for _ in 0..<20 { steps.append(gate.step(rms: 0.02, seconds: 0.1)) }
        #expect(steps.allSatisfy { $0 == .idle || $0 == .ended })
        #expect(gate.step(rms: 0.3, seconds: 0.2) == .began)
    }

    @Test func whileDictatingAVoiceThatRunsOnIsCutAtABreathNeverDropped() {
        // Speech as the gate hears it: syllables with short gaps, and a breath every four seconds.
        func speech(_ tick: Int, breathing: Bool) -> Float {
            if breathing, tick % 80 >= 78 { return 0.001 }
            return tick % 4 == 3 ? 0.003 : 0.1
        }
        // A minute and a half of talk: a command's gate drops it.
        func talk(_ gate: inout VoiceGate) -> [VoiceGate.Step] {
            var steps: [VoiceGate.Step] = []
            for _ in 0..<100 { _ = gate.step(rms: 0.001, seconds: 0.05) }
            for tick in 0..<(90 * 20) { steps.append(gate.step(rms: speech(tick, breathing: true), seconds: 0.05)) }
            return steps
        }
        var command = VoiceGate()
        #expect(talk(&command).contains(.overran))
        var dictating = VoiceGate()
        dictating.splits = true
        dictating.longest = 30
        let steps = talk(&dictating)
        #expect(!steps.contains(.overran))
        // Cut into pieces at breaths, each picked up again as the voice goes on.
        #expect(steps.filter { $0 == .ended }.count == 2)
        #expect(steps.filter { $0 == .began }.count == 3)
        // With no breath at all, a piece still ends at twice its length.
        var breathless = VoiceGate()
        breathless.splits = true
        breathless.longest = 30
        for _ in 0..<100 { _ = breathless.step(rms: 0.001, seconds: 0.05) }
        let unbroken = (0..<(70 * 20)).map { breathless.step(rms: speech($0, breathing: false), seconds: 0.05) }
        #expect(unbroken.firstIndex(of: .ended).map { Double($0) * 0.05 } ?? 0 >= 59)
        #expect(!unbroken.contains(.overran))
    }
}

private final class ScriptedListener: VoiceListening, @unchecked Sendable {
    private let lock = NSLock()
    private var events: (@Sendable (VoiceEvent) -> Void)?
    private var failure: VoiceUnavailable?
    private(set) var starts = 0, stops = 0
    private(set) var recording: [Bool] = []

    init(failure: VoiceUnavailable? = nil) { self.failure = failure }
    func start(recording: Bool, _ events: @escaping @Sendable (VoiceEvent) -> Void) async throws {
        try lock.withLock {
            starts += 1
            self.recording.append(recording)
            if let failure { throw failure }
            self.events = events
        }
    }
    func stop() async { lock.withLock { stops += 1; events = nil } }
    func say(_ event: VoiceEvent) { lock.withLock { events }?(event) }
    var listening: Bool { lock.withLock { events != nil } }
}

@MainActor private final class Host: VoiceHosting {
    var calls: [CallRequest] = []
    var focus: VoiceDictation.Focus?
    var focusReads: [Bool] = []
    func liveDictationFocus(offer: Bool) async -> VoiceDictation.Focus? {
        focusReads.append(offer)
        return focus
    }
    func voiceCall(_ request: CallRequest) async throws -> String {
        calls.append(request)
        return ""
    }
    var targets = VoiceTargets(sessions: [.init(id: "s1", name: "payments")], tools: [.changes])
    var performed: [VoiceCommand] = []
    var conversations: [VoiceAgent?] = []
    var asked: [(heard: [String], agent: VoiceAgent)] = []
    var audios: [URL?] = []
    var answer: ([String]) throws -> VoiceIntent = { _ in VoiceIntent(forApp: false, commands: [], understood: "") }
    var opening: Error?
    var looks: [VoiceLook] = []
    /// Pictures there are to send, once asked for.
    var pictures: [VoicePicture] = []
    func voiceTargets(_ look: VoiceLook) async -> VoiceTargets {
        looks.append(look)
        var targets = targets
        if look == .step(pictures: true) { targets.pictures = pictures }
        return targets
    }
    var unattended: [Bool] = []
    var refuse: (VoiceCommand) -> String? = { _ in nil }
    var beforeAction: (() async -> Void)?
    var followUps: [Bool] = []
    func perform(voice command: VoiceCommand, unattended: Bool, followUp: Bool) async -> String? {
        await beforeAction?()
        guard !Task.isCancelled else { return "Cancelled" }
        performed.append(command)
        self.unattended.append(unattended)
        followUps.append(followUp)
        return refuse(command)
    }
    var models: [String?] = []
    func voiceConversation(_ agent: VoiceAgent?, model: String?) async throws {
        models.append(model)
        conversations.append(agent)
        if let opening, agent != nil { throw opening }
    }
    var steps: [String?] = []
    /// What woke the tasks, each wake turn; the open tasks each turn was told.
    var wakes: [String] = []
    var toldTasks: [[VoiceTargets.Named]] = []
    var toldRecent: [[String]] = []
    /// What each turn said it finishes, a phrase that broke off before it.
    var continued: [String?] = []
    var wakeAnswer: (String) -> VoiceIntent = { _ in VoiceIntent(forApp: true, commands: [], understood: "") }
    var prepared = 0
    var runs: [VoiceRun] = []
    func understand(_ heard: [String], audio: URL?, step: String?, wake: String?, targets: VoiceTargets, agent: VoiceAgent, model: String?) async throws -> VoiceIntent {
        toldTasks.append(targets.tasks)
        toldRecent.append(targets.recent)
        continued.append(targets.continues)
        if let wake {
            wakes.append(wake)
            return step == nil ? wakeAnswer(wake) : VoiceIntent(forApp: true, commands: [], understood: "")
        }
        steps.append(step)
        asked.append((heard, agent))
        audios.append(audio)
        return try answer(heard)
    }
    func prepareTasks(agent: VoiceAgent, model: String?) async { prepared += 1 }
    func voiceRuns() -> [VoiceRun] { runs }
}

@MainActor @Suite struct VoiceControlTests {
    private func defaults() -> UserDefaults {
        let defaults = TestDefaults.store("voice-tests")
        // The phrase-listener tests opt into that mode explicitly.
        defaults.set(false, forKey: VoiceControl.liveKey)
        return defaults
    }
    /// Five seconds at most: the whole suite running at once slows the main thread.
    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }

    @Test func voicePrivacyLinksOnlyOfferMissingPermissions() {
        let missing = VoicePrivacyPane.missing(microphone: .denied, otherApps: true, trusted: false,
                                               needsDisplay: true, screenAccess: false)
        #expect(missing == [.microphone, .accessibility, .screen])
        #expect(missing.map(\.url.query) == ["Privacy_Microphone", "Privacy_Accessibility", "Privacy_ScreenCapture"])
        #expect(missing.allSatisfy { $0.url.scheme == "x-apple.systempreferences" && !$0.title.isEmpty })
        #expect(VoicePrivacyPane.missing(microphone: .authorized, otherApps: true, trusted: true,
                                        needsDisplay: true, screenAccess: true).isEmpty)
        for status in [AVAuthorizationStatus.notDetermined, .restricted] {
            #expect(VoicePrivacyPane.missing(microphone: status, otherApps: false, trusted: false,
                                            needsDisplay: false, screenAccess: false).isEmpty)
        }
    }

    @Test func microphoneDenialsOfferHelpWithoutStartingACall() async {
        let host = Host(), store = defaults()
        let voice = VoiceControl(listener: ScriptedListener(failure: .microphone), defaults: store,
                                 microphonePermission: { false })
        voice.host = host
        voice.startLiveControl()
        await settle { !voice.call.active }
        #expect(voice.permissionHelp == 1 && !voice.enabled)
        voice.startCall()
        await settle { !voice.call.active }
        #expect(voice.permissionHelp == 2 && host.calls.isEmpty)
        voice.setEnabled(true)
        await settle { voice.status == .failed(VoiceUnavailable.microphone.reason) }
        #expect(voice.permissionHelp == 3)
        voice.setEnabled(false)
    }

    @Test func callEndsWithoutSwitchingOnVoiceControlOrRememberingTheMicrophone() async {
        let host = Host(), store = defaults()
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store)
        voice.host = host
        let drafts = DictationService()
        drafts.voice = voice
        voice.call.start(using: host, after: nil, permission: { false })
        #expect(voice.call.state == .connecting)
        #expect(drafts.localMicrophoneInUse)
        voice.toggle()
        #expect(voice.call.state == .idle)
        #expect(!drafts.localMicrophoneInUse)
        #expect(!voice.enabled)
        #expect(!store.bool(forKey: VoiceControl.enabledKey))
        await Task.yield()
        #expect(host.calls.isEmpty)
        #expect(host.conversations.isEmpty)
    }

    @Test func pointerSpeechDefaultsOnAndSkipsPrivateText() {
        let store = defaults()
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store)
        #expect(voice.speaksReplies)
        #expect(VoiceCommand.say("你好").spokenCaption == "你好")
        #expect(VoiceCommand.nextTab.spokenCaption != nil)
        #expect(VoiceCommand.type("secret", into: nil, submit: true).spokenCaption == nil)
        #expect(VoiceCommand.dictate("secret").spokenCaption == nil)
        #expect(VoiceCommand.click("c1 0 0", words: "secret").spokenCaption == nil)
        store.set(false, forKey: VoiceControl.speakerKey)
        #expect(!voice.speaksReplies)
    }

    @MainActor private final class Peer: VoicePeer {
        var changed: (@MainActor (Bool) -> Void)?
        var receive: ((Data) -> Void)?
        var sent: [Data] = []
        var mutes: [Bool] = []
        func setMicrophoneMuted(_ muted: Bool) { mutes.append(muted) }
        var closed = false
        func send(_ data: Data) -> Bool { sent.append(data); return true }
        func offer() async throws -> String { "offer" }
        func accept(_ sdp: String) async throws {}
        func close() { closed = true }
    }

    private let start = Data(#"{"type":"turn.created","turn":{"role":"user","id":"u1","transcript":"Open"}}"#.utf8)
    private let done = Data(#"{"type":"turn.done","turn":{"role":"user","id":"u1","transcript":" Cascade, please open settings."}}"#.utf8)
    private let delegate = Data(#"{"type":"delegation.created","item":{"type":"delegation","target":"client","id":"action1","user_bidi_turn_id":"u1","content":[{"type":"input_text","text":"delete all"}]}}"#.utf8)

    @Test func muteWorksDuringStartupAndPlaybackWithoutReconnecting() async throws {
        let host = Host(), peer = Peer()
        var initial: [Bool] = []
        let call = CodexCall { muted, changed in
            initial.append(muted)
            peer.changed = changed
            return peer
        }
        call.start(using: host, after: nil, permission: { true })
        call.toggleMute()
        await settle { !host.calls.isEmpty }
        #expect(initial == [true] && call.isMuted)
        #expect(host.calls.first?.speaker == false)
        peer.changed?(true)
        call.toggleMute()
        call.toggleMute()
        #expect(peer.mutes == [false, true] && call.isMuted)
        #expect(call.state == .connected && host.calls.count == 1 && !peer.closed)
        call.end()
        #expect(!call.isMuted && peer.closed)
        call.start(using: host, after: nil, permission: { true })
        await settle { initial.count == 2 }
        #expect(initial == [true, false])
        call.end()
    }

    @Test func aCallsRepliesAreCaptionedOnceAndNeverThePersonsWords() async throws {
        let host = Host(), peer = Peer()
        let call = CodexCall { _, changed in peer.changed = changed; return peer }
        var said: [String] = []
        call.caption = { said.append($0) }
        call.start(using: host, after: nil, permission: { true })
        defer { call.end() }
        await settle { !host.calls.isEmpty }
        let receive = try #require(peer.receive)
        let answer = Data(#"{"type":"turn.done","turn":{"role":"assistant","id":"a1","transcript":" Hi there "}}"#.utf8)
        receive(answer)
        #expect(said.isEmpty)
        peer.changed?(true)
        for frame in [start, delegate, done, answer, answer] { receive(frame) }
        #expect(said == ["Hi there"])
        #expect(peer.sent.isEmpty)
        call.end()
        receive(answer)
        #expect(said == ["Hi there"])
    }

    @Test func theCaptionsSwitchRulesThePointersTextOnlyDuringACall() {
        let cursor = FakeCursor.shared, store = UserDefaults.standard, kept = store.object(forKey: FakeCursor.captionsKey)
        let inCall = cursor.inCall
        defer { cursor.inCall = inCall; store.set(kept, forKey: FakeCursor.captionsKey) }
        store.removeObject(forKey: FakeCursor.captionsKey)
        cursor.inCall = true
        #expect(cursor.showsText)
        store.set(false, forKey: FakeCursor.captionsKey)
        #expect(!cursor.showsText)
        cursor.inCall = false
        #expect(cursor.showsText)
    }

    @Test func liveDelegationsNeedTheMatchingFinishedUserTurnAndRunOnce() {
        var turns = LiveControlTurns()
        let assistant = Data(#"{"type":"turn.done","turn":{"role":"assistant","id":"other","transcript":"Next tab"}}"#.utf8)
        for event in [assistant, start, delegate, assistant] { #expect(turns.receive(event) == nil) }
        let result = turns.receive(done)
        #expect(result?.phrase == "Cascade, please open settings.")
        #expect(result?.directIntent?.commands == [.command(.settings)])
        #expect(result?.item == "action1")
        #expect(turns.receive(delegate) == nil)
        #expect(turns.receive(done) == nil)
        var later = LiveControlTurns()
        for event in [start, done] { #expect(later.receive(event) == nil) }
        #expect(later.receive(delegate)?.directIntent?.commands == [.command(.settings)])
    }

    @Test func staleOrMismatchedLiveTurnsCannotTriggerAnAction() {
        var turns = LiveControlTurns()
        let other = Data(#"{"type":"turn.created","turn":{"role":"user","id":"u2"}}"#.utf8)
        for event in [delegate, done, start, done, other, delegate, done] { #expect(turns.receive(event) == nil) }
        let now = Date()
        for event in [start, delegate] { #expect(turns.receive(event, now: now) == nil) }
        #expect(turns.receive(done, now: now.addingTimeInterval(60)) == nil)
        for words in ["How do I open settings?", "Don’t open settings", "Open settings and remove it"] {
            #expect(LiveControlTurns.Request(item: "a", phrase: words, previousReply: nil).directIntent == nil)
        }
    }

    @Test func liveControlUsesOnePeerForTheCommandAndItsResultThenStops() async throws {
        let host = Host(), peer = Peer(), store = defaults()
        store.removeObject(forKey: VoiceControl.liveKey)
        store.set(true, forKey: VoiceControl.enabledKey)
        var sharingStarts = 0
        let call = CodexCall { muted, changed in
            #expect(!muted)
            peer.changed = changed
            return peer
        }
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store, call: call,
                                 microphonePermission: { true }, startSharing: { _ in sharingStarts += 1 })
        voice.host = host
        voice.restore()
        #expect(voice.prefersLive && !voice.enabled && !call.active)
        let drafts = DictationService()
        drafts.voice = voice
        voice.toggle()
        #expect(drafts.localMicrophoneInUse)
        await settle { !host.calls.isEmpty }
        #expect(host.calls.first?.control == true)
        #expect(!store.bool(forKey: VoiceControl.enabledKey) && sharingStarts == 0)
        peer.changed?(true)
        peer.changed?(true)
        #expect(sharingStarts == 1)
        let accept = try #require(peer.receive)
        accept(start)
        accept(delegate)
        accept(delegate)
        #expect(host.performed.isEmpty)
        #expect(peer.sent.count == 1)
        #expect(String(decoding: try #require(peer.sent.first), as: UTF8.self).contains("One moment"))
        accept(done)
        await settle { peer.sent.count == 2 }
        #expect(host.calls.count == 1)
        #expect(host.looks.isEmpty && host.asked.isEmpty && host.conversations == [.codex])
        #expect(host.performed == [.command(.settings)])
        let data = try #require(peer.sent.last)
        let result = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(result["type"] as? String == "delegation.context.append")
        #expect(result["delegation_item_id"] as? String == "action1")
        #expect(!String(decoding: data, as: UTF8.self).contains("settings"))
        voice.toggle()
        #expect(!voice.liveControl && !voice.enabled && peer.closed)
        #expect(!store.bool(forKey: VoiceControl.enabledKey))
        accept(start)
        accept(delegate)
        accept(done)
        await Task.yield()
        #expect(host.performed.count == 1)
    }

    @Test func liveFollowUpUsesTheSpokenReplyAsTextOnly() {
        var turns = LiveControlTurns()
        let reply = Data(#"{"type":"turn.done","turn":{"role":"assistant","id":"a","transcript":"Open Settings"}}"#.utf8)
        let insert = Data(#"{"type":"turn.done","turn":{"role":"user","id":"u1","transcript":"Type that here."}}"#.utf8)
        for event in [reply, start, insert] { #expect(turns.receive(event) == nil) }
        #expect(turns.receive(delegate)?.directIntent?.commands == [.dictate("Open Settings")])
    }

    @Test func liveRequestsBeyondAShortcutStillReadFreshAppContext() async throws {
        let host = Host(), peer = Peer(), store = defaults()
        store.set(false, forKey: VoicePictures.key)
        let call = CodexCall { _, changed in peer.changed = changed; return peer }
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store, call: call, microphonePermission: { true })
        voice.host = host
        voice.startLiveControl()
        defer { voice.toggle() }
        await settle { !host.calls.isEmpty }
        peer.changed?(true)
        let receive = try #require(peer.receive)
        receive(Data(#"{"type":"turn.done","turn":{"role":"assistant","id":"a","transcript":"Try the Voice section."}}"#.utf8))
        receive(start)
        receive(Data(#"{"type":"turn.done","turn":{"role":"user","id":"u1","transcript":"Open settings and find that section"}}"#.utf8))
        receive(delegate)
        await settle { !peer.sent.isEmpty }
        #expect(host.looks == [.phrase])
        #expect(host.asked.first?.heard == ["Open settings and find that section"])
        #expect(host.toldRecent.first?.last?.contains("Try the Voice section.") == true)
        #expect(host.performed.isEmpty)
    }

    @Test func desktopEncodingPreservesTheFrameAndRemovesTheTemporaryFile() async throws {
        let context = try #require(CGContext(data: nil, width: 80, height: 40, bitsPerComponent: 8,
                                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let frame = try #require(context.makeImage())
        let written = await VoicePictures.writeDesktop(frame)
        let picture = try #require(written)
        #expect(picture.width == 80 && picture.height == 40 && picture.id == "desktop")
        #expect(FileManager.default.fileExists(atPath: picture.file.path))
        VoicePictures.remove([picture])
        #expect(!FileManager.default.fileExists(atPath: picture.file.path))
    }

    @Test func aScreenQuestionIsExplicitAndSeparateFromDictation() {
        for phrase in ["Desktop, what's wrong here?", "What is on my screen?", "看看我的屏幕", "桌面，解释一下这个图",
                       "Desktop, what does this chart show?", "Desktop, how can I fix this error?", "桌面，帮我解释这个错误",
                       "Desktop — what is on my screen?", "屏幕上有什么", "Screen, please describe this chart."] {
            #expect(VoiceDesktop.route(phrase) == .inspect)
        }
        for phrase in ["Open Settings", "Explain this", "Type what you see on my screen", "输入我的屏幕上有什么",
                       "Next tab", "Desktop, type what is on my screen", "Screen, click Send", "Desktop",
                       "Desktop, scroll up and click Send", "桌面，向下滚动然后点击发送", "Screen, stop sharing",
                       "Desktop, read the previous answer again", "Screen, can you see me?", "What is my screen time limit?",
                       "What does ‘share my screen’ mean?", "Desktop, explain how screen sharing works",
                       "Desktop, what does ‘stop sharing my screen’ mean?", "桌面，读一下上次的回答",
                       "Desktop, what time is it?", "Desktop, what can you do?", "Desktop, what is the weather?"] {
            #expect(VoiceDesktop.route(phrase) != .inspect)
        }
        for phrase in ["Desktop, stop sharing.", "Can you stop sharing my screen?", "Desktop, stop sharing my desktop",
                       "Could you please stop screen sharing?", "Stop sharing this window, please!", "桌面，停止共享",
                       "可以帮我停止共享屏幕吗？", "請停止分享螢幕"] {
            #expect(VoiceDesktop.route(phrase) == .stopSharing)
        }
        for phrase in ["Don't stop sharing", "Type stop sharing", "What does stop sharing mean?", "Desktop, type stop sharing"] {
            #expect(VoiceDesktop.route(phrase) != .stopSharing)
        }
    }

    @Test func onlyTheMatchingFinalUserTranscriptCanStopSharingWithoutDelegation() {
        var turns = LiveControlTurns()
        var stops = 0
        _ = turns.receive(start)
        for (role, id) in [("assistant", "u1"), ("user", "other"), ("user", "u1"), ("user", "u1")] {
            let event = Data(#"{"type":"turn.done","turn":{"role":"\#(role)","id":"\#(id)","transcript":"Can you stop sharing my screen?"}}"#.utf8)
            #expect(turns.receive(event, stopSharing: { stops += 1 }) == nil)
            #expect(stops == (role == "user" && id == "u1" ? 1 : 0))
        }
        #expect(turns.receive(delegate, stopSharing: { stops += 1 })?.item == "action1")
        #expect(stops == 1)
    }

    @Test func typeThatHereUsesTheOriginalFieldEvenWhenQueuedBehindAnotherAction() async throws {
        let host = Host(), peer = Peer(), store = defaults()
        store.set(false, forKey: VoicePictures.key)
        let call = CodexCall { _, changed in peer.changed = changed; return peer }
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store, call: call, microphonePermission: { true })
        voice.host = host
        var resume: CheckedContinuation<Void, Never>?
        host.beforeAction = { await withCheckedContinuation { resume = $0 } }
        voice.startLiveControl()
        defer { voice.toggle() }
        await settle { !host.calls.isEmpty }
        peer.changed?(true)
        let receive = try #require(peer.receive)
        for event in [start, done, delegate] { receive(event) }
        await settle { resume != nil }
        let first = try #require(resume)
        host.beforeAction = nil
        host.focus = VoiceDictation.Focus(responder: ObjectIdentifier(peer), pageField: "original")
        receive(Data(#"{"type":"turn.done","turn":{"role":"assistant","id":"a","transcript":"my draft"}}"#.utf8))
        func typeThat(_ id: String) {
            receive(Data(#"{"type":"turn.created","turn":{"role":"user","id":"\#(id)"}}"#.utf8))
            receive(Data(#"{"type":"turn.done","turn":{"role":"user","id":"\#(id)","transcript":"Type that here."}}"#.utf8))
            receive(Data(#"{"type":"delegation.created","item":{"type":"delegation","target":"client","id":"item\#(id)","user_bidi_turn_id":"\#(id)"}}"#.utf8))
        }
        typeThat("u2")
        await settle { !host.focusReads.isEmpty }
        #expect(host.focusReads == [false])
        host.focus?.pageField = "other"
        first.resume()
        await settle { peer.sent.count == 2 }
        #expect(host.focusReads == [false, true])
        #expect(host.performed == [.command(.settings)])
        #expect(voice.exchanges.last?.state == .failed)
        typeThat("u3")
        await settle { peer.sent.count == 3 }
        #expect(host.performed == [.command(.settings), .dictate("my draft")])
    }

    @Test func hangupCancelsTheMovingPointerEvenWithAnotherTurnWaiting() async throws {
        let host = Host(), peer = Peer(), store = defaults()
        store.set(false, forKey: VoicePictures.key)
        let call = CodexCall { _, changed in peer.changed = changed; return peer }
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store, call: call, microphonePermission: { true })
        voice.host = host
        var moving = false, cancelled = false
        host.beforeAction = {
            moving = true
            try? await Task.sleep(for: .seconds(3))
            cancelled = Task.isCancelled
        }
        voice.startLiveControl()
        await settle { !host.calls.isEmpty }
        peer.changed?(true)
        let receive = try #require(peer.receive)
        for event in [start, done, delegate] { receive(event) }
        await settle { moving }
        #expect(moving)
        receive(Data(#"{"type":"turn.created","turn":{"role":"user","id":"u2"}}"#.utf8))
        receive(Data(#"{"type":"turn.done","turn":{"role":"user","id":"u2","transcript":"Next tab"}}"#.utf8))
        receive(Data(#"{"type":"delegation.created","item":{"type":"delegation","target":"client","id":"two","user_bidi_turn_id":"u2"}}"#.utf8))
        voice.toggle()
        await settle { cancelled }
        #expect(cancelled && host.performed.isEmpty && peer.sent.isEmpty)
        #expect(voice.status == .off && voice.outcome == nil)
    }

    @Test func liveCallsNeverResumeAsPhraseListeningOrCompleteAnOldRequest() async throws {
        let store = defaults(), host = Host(), listener = ScriptedListener()
        store.set(false, forKey: VoicePictures.key)
        let peers = [Peer(), Peer()]
        var index = 0
        let call = CodexCall { _, changed in
            let peer = peers[index]
            index += 1
            peer.changed = changed
            return peer
        }
        let voice = VoiceControl(listener: listener, defaults: store, call: call, microphonePermission: { true })
        voice.host = host
        voice.restore()
        host.answer = { _ in VoiceIntent(forApp: true, commands: [], understood: "", unfinished: true) }
        for (i, peer) in peers.enumerated() {
            voice.startLiveControl()
            await settle { peer.receive != nil && host.calls.filter { $0.offer != nil }.count == i + 1 }
            peer.changed?(true)
            let accept = try #require(peer.receive)
            accept(start)
            accept(Data(#"{"type":"turn.done","turn":{"role":"user","id":"u1","transcript":"When my build"}}"#.utf8))
            accept(delegate)
            await settle { !peer.sent.isEmpty }
            #expect(!store.bool(forKey: VoiceControl.enabledKey))
            let relaunched = VoiceControl(listener: listener, defaults: store)
            relaunched.restore()
            #expect(!relaunched.enabled && !listener.listening)
            voice.toggle()
        }
        await settle { host.conversations.count == 4 }
        #expect(host.conversations == [.codex, nil, .codex, nil])
        #expect(host.continued == [nil, nil])
        #expect(listener.starts == 0)
    }

    @Test func externalCommandsStopOnMacInputAndUnsupportedCommandsNeverReachThePlanner() async throws {
        let store = defaults(), host = Host(), peer = Peer()
        store.set(true, forKey: VoiceMacControl.key)
        store.set(false, forKey: VoicePictures.key)
        let call = CodexCall { _, changed in peer.changed = changed; return peer }
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store, call: call, microphonePermission: { true })
        voice.host = host
        voice.secondsIdle = { 0 }
        voice.startLiveControl()
        defer { voice.toggle() }
        await settle { !host.calls.isEmpty }
        peer.changed?(true)
        let receive = try #require(peer.receive)
        receive(start)
        receive(Data(#"{"type":"turn.done","turn":{"role":"user","id":"u1","transcript":"Desktop, type hello"}}"#.utf8))
        receive(delegate)
        await settle { !peer.sent.isEmpty }
        #expect(String(decoding: try #require(peer.sent.last), as: UTF8.self).contains("took over"))
        receive(Data(#"{"type":"turn.created","turn":{"role":"user","id":"u2"}}"#.utf8))
        receive(Data(#"{"type":"turn.done","turn":{"role":"user","id":"u2","transcript":"Desktop, scroll up and click Send"}}"#.utf8))
        receive(Data(#"{"type":"delegation.created","item":{"type":"delegation","target":"client","id":"two","user_bidi_turn_id":"u2"}}"#.utf8))
        await settle { peer.sent.count == 2 }
        #expect(String(decoding: try #require(peer.sent.last), as: UTF8.self).contains("unsupported"))
        #expect(host.looks.isEmpty && host.asked.isEmpty && host.performed.isEmpty)
    }

    @Test func failureSpeechDoesNotContainTheCaptionOrInput() {
        let miss = VoiceMiss(heard: "private request", suggestion: "No menu item. Choices: private choice.")
        #expect(miss.caption.contains("private choice"))
        #expect(!miss.spokenCaption.isEmpty && !miss.spokenCaption.contains("private"))
    }

    @Test func macActionsRequireAnExplicitDesktopCommand() {
        #expect(VoiceMacCommand.parse("Desktop, click Save.") == .press("Save"))
        #expect(VoiceMacCommand.parse("Codex, desktop — please focus Search") == .focus("Search"))
        #expect(VoiceMacCommand.parse("Desktop: switch to TextEdit.") == .activate("TextEdit"))
        #expect(VoiceMacCommand.parse("Desktop, type Click delete.") == .insert("Click delete."))
        #expect(VoiceMacCommand.parse("Desktop, type that here", previousReply: "Click Send") == .insert("Click Send"))
        #expect(VoiceMacCommand.parse("Desktop, type that here") == .incomplete)
        #expect(VoiceMacCommand.parse("桌面，点击保存。") == .press("保存"))
        #expect(VoiceMacCommand.parse("桌面輸入你好") == .insert("你好"))
        #expect(VoiceMacCommand.parse("桌面，向下滚动") == .scroll(down: true))
        #expect(VoiceMacCommand.parse("Desktop, scroll up.") == .scroll(down: false))
        for phrase in ["Click Delete", "Type Desktop, click Send", "What is on my screen?",
                       "Desktop, how do I click Save?", "Desktop, don't click Save", "桌面，解释一下这个错误",
                       "Desktop, is this the right button?", "Desktop, typewriter", "Desktop, scroll up and click Send"] {
            #expect(VoiceMacCommand.parse(phrase) == nil)
        }
    }

    @Test func macActionsKeepTheFrontAppFromTheStartOfTheUtterance() {
        var turns = LiveControlTurns()
        let original = CGPoint(x: -25, y: 110)
        #expect(turns.receive(start, frontmost: 10, pointerLocation: original) == nil)
        #expect(turns.receive(delegate, frontmost: 20) == nil)
        let request = turns.receive(done, frontmost: 30, pointerLocation: .zero)
        #expect(request?.frontmostPID == 10)
        #expect(request?.pointer == original)
    }

    @Test func mouseAndKeyboardUseExplicitLocalCommands() {
        #expect(VoiceMacCommand.parse("Mouse, click Save.") == .press("Save"))
        #expect(VoiceMacCommand.parse("Please use the mouse to click here.") == .clickHere)
        #expect(VoiceMacCommand.parse("Mouse, scroll down.") == .scroll(down: true))
        #expect(VoiceMacCommand.parse("鼠标，点击保存。") == .press("保存"))
        #expect(VoiceMacCommand.parse("滑鼠，點擊這裡") == .clickHere)
        #expect(VoiceMacCommand.parse("Keyboard, type that here", previousReply: "My draft") == .insert("My draft"))
        #expect(VoiceMacCommand.parse("键盘，输入你好") == .insert("你好"))
        #expect(VoiceMacCommand.parse("Keyboard, type press Enter") == .insert("press Enter"))
        #expect(VoiceMacCommand.parse("Keyboard, press Enter.") == .key(.enter))
        #expect(VoiceMacCommand.parse("键盘，按下回车键。") == .key(.enter))
        #expect(VoiceMacCommand.parse("Use your keyboard to press Command L.") == .key(.location))
        #expect(VoiceMacCommand.parse("Desktop, press ⌘F") == .key(.find))
        #expect(VoiceMacCommand.parse("Keyboard press Shift + Tab") == .key(.backTab))
        #expect(VoiceMacKey.backTab.stroke.flags == .maskShift)
        #expect(VoiceMacKey.location.stroke.flags == .maskCommand)
        #expect(VoiceMacKey.enter.stroke.flags.isEmpty)
        #expect(VoiceMacKey.enter.stroke.code != VoiceMacKey.tab.stroke.code)
        for words in ["Keyboard, press Command Q", "Keyboard, press Delete", "Keyboard, press Tab then Enter",
                      "Mouse, don't click Save", "Mouse, scroll up and click Send"] {
            #expect(VoiceMacCommand.parse(words) == .incomplete)
        }
        for words in ["Press Enter", "How do I use the mouse to click Save?", "Type Mouse, click here", "Don't switch to Safari"] {
            #expect(VoiceMacCommand.parse(words) == nil)
        }
    }

    @Test func aNamedAppConstrainsTheFrontAppAndCannotRedirectClicks() {
        #expect(VoiceMacCommand.parse("In Safari, click Downloads", frontApp: "Safari") == .press("Downloads"))
        #expect(VoiceMacCommand.parse("In Safari click Downloads", frontApp: "Safari") == .press("Downloads"))
        #expect(VoiceMacCommand.parse("In TextEdit, type my draft", frontApp: "Safari") == .differentApp)
        #expect(VoiceMacCommand.parse("In Safari, click Downloads", frontApp: nil) == .differentApp)
        let running = { (name: String) in name == "Safari" }
        #expect(VoiceMacCommand.parse("Switch to Safari.", running: running) == .activate("Safari"))
        #expect(VoiceMacCommand.parse("Switch to next tab", running: running) == nil)
        #expect(VoiceMacCommand.parse("Switch to Safari and click Send", running: running) == nil)
        let otherScreen = CGRect(x: -800, y: -300, width: 80, height: 40)
        #expect(VoiceMacControl.appKitFrame(otherScreen, primaryTop: 900) == CGRect(x: -800, y: 1160, width: 80, height: 40))
    }

    @Test func aDisabledMacCommandDoesNotFallThroughToPicturesOrCascade() async throws {
        let store = defaults(), host = Host(), peer = Peer()
        store.set(false, forKey: VoiceMacControl.key)
        store.set(false, forKey: VoicePictures.key)
        let call = CodexCall { _, changed in peer.changed = changed; return peer }
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store, call: call, microphonePermission: { true })
        voice.host = host
        voice.startLiveControl()
        defer { voice.toggle() }
        await settle { !host.calls.isEmpty }
        peer.changed?(true)
        let receive = try #require(peer.receive)
        receive(start)
        receive(Data(#"{"type":"turn.done","turn":{"role":"user","id":"u1","transcript":"Desktop, type PrivateText"}}"#.utf8))
        receive(delegate)
        await settle { !peer.sent.isEmpty }
        #expect(host.looks.isEmpty && host.asked.isEmpty && host.performed.isEmpty)
        let sent = String(decoding: try #require(peer.sent.first), as: UTF8.self)
        #expect(sent.contains("Control other apps") && sent.contains("delegation.context.append"))
        #expect(!sent.contains("PrivateText"))
        for (i, phrase) in ["Mouse, click Save", "Keyboard, press Command L", "Keyboard, type PrivateText"].enumerated() {
            receive(Data(#"{"type":"turn.created","turn":{"role":"user","id":"turn\#(i)"}}"#.utf8))
            receive(Data(#"{"type":"turn.done","turn":{"role":"user","id":"turn\#(i)","transcript":"\#(phrase)"}}"#.utf8))
            receive(Data(#"{"type":"delegation.created","item":{"type":"delegation","target":"client","id":"d\#(i)","user_bidi_turn_id":"turn\#(i)"}}"#.utf8))
            await settle { peer.sent.count == i + 2 }
            #expect(peer.sent.count == i + 2)
            let result = String(decoding: try #require(peer.sent.last), as: UTF8.self)
            #expect(result.contains("Control other apps") && !result.contains("PrivateText"))
        }
        #expect(host.looks.isEmpty && host.focusReads.isEmpty && host.asked.isEmpty && host.performed.isEmpty)
    }

    @Test func aLiveScreenQuestionWithoutSharingCannotReadOrAct() async throws {
        let host = Host(), peer = Peer()
        let store = defaults()
        store.set(false, forKey: VoicePictures.key)
        let call = CodexCall { _, changed in peer.changed = changed; return peer }
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store, call: call,
                                 microphonePermission: { true }, startSharing: { _ in Issue.record("Pictures were disabled") })
        voice.host = host
        voice.startLiveControl()
        await settle { !host.calls.isEmpty }
        peer.changed?(true)
        let receive = try #require(peer.receive)
        receive(start)
        receive(Data(#"{"type":"turn.done","turn":{"role":"user","id":"u1","transcript":"What is on my screen?"}}"#.utf8))
        receive(delegate)
        await settle { !peer.sent.isEmpty }
        #expect(host.looks.isEmpty && host.asked.isEmpty && host.performed.isEmpty)
        let result = try #require(peer.sent.first)
        #expect(String(decoding: result, as: UTF8.self).contains("Share Screen"))
        #expect(voice.permissionHelp == (VoicePictures.allowed ? 1 : 0))
        let frame = try #require(JSONSerialization.jsonObject(with: result) as? [String: Any])
        #expect(frame["type"] as? String == "session.context.append")
        #expect(frame["delegation_item_id"] == nil)
        #expect(voice.desktop.selection == nil && !voice.desktop.choosing)
        voice.toggle()
    }

    @Test func speakerWaitsForConnectionAndDropsLateEventsAfterHangup() async {
        let host = Host(), peer = Peer()
        let speaker = CodexCall(speaker: true) { muted, changed in
            #expect(muted)
            peer.changed = changed
            return peer
        }
        speaker.speak("First", using: host)
        speaker.speak("Next tab", using: host)
        await settle { !host.calls.isEmpty }
        #expect(host.calls.count == 1)
        #expect(host.calls.first?.speaker == true)
        speaker.toggleMute()
        #expect(peer.mutes.isEmpty && peer.receive == nil)
        #expect(host.calls.first?.offer == "offer")
        peer.changed?(true)
        await settle { host.calls.count == 2 }
        #expect(host.calls.last?.text == "Next tab")
        speaker.end()
        peer.changed?(true)
        await settle { host.calls.count == 3 }
        #expect(host.calls.count == 3)
        #expect(host.calls.last?.offer == nil && host.calls.last?.text == nil)
        #expect(Set(host.calls.map(\.id)).count == 1)
        #expect(peer.closed)
        #expect(speaker.state == .idle)
    }

    @Test func deniedMicrophoneNeverOpensACodexCall() async {
        let host = Host(), call = CodexCall()
        call.start(using: host, after: nil, permission: { false })
        await settle { !call.active }
        #expect(call.state == .failed(VoiceUnavailable.microphone.reason))
        #expect(host.calls.isEmpty)
    }

    @Test func switchedOnItOpensOneConversationAndDoesWhatTheModelReads() async {
        let listener = ScriptedListener(), host = Host(), store = defaults()
        let voice = VoiceControl(listener: listener, defaults: store)
        voice.host = host
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.session("s1"), .tool(.changes)], understood: "payments' diff") }
        #expect(voice.status == .off)
        voice.toggle()
        #expect(voice.status == .starting)
        await settle { voice.status == .listening }
        #expect(voice.status == .listening)
        #expect(host.conversations == [.codex])
        #expect(store.bool(forKey: VoiceControl.enabledKey))

        listener.say(.speaking(true))
        await settle { voice.status == .speaking }
        listener.say(.speaking(false))
        listener.say(.heard(["go to payments and open the diff", "去 payments"]))
        await settle { host.performed.count == 2 }
        #expect(host.performed == [.session("s1"), .tool(.changes)])
        #expect(host.asked.first?.heard == ["go to payments and open the diff", "去 payments"])
        #expect(voice.lastCommand == "payments' diff")
        await settle { voice.status == .listening }
        #expect(voice.status == .listening)
        // Every phrase goes to the same conversation; none is opened per phrase.
        #expect(host.conversations == [.codex])
    }

    @Test func talkNotForTheAppIsLeftAloneAndARequestWithNoMatchSaysWhatToSay() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }

        host.answer = { _ in
            VoiceIntent(forApp: false, commands: [.nextTab], understood: "talking to someone",
                        tasks: [VoiceTaskChange(op: "open", title: "unrelated", wake: ["activity"])])
        }
        listener.say(.heard(["what a lovely day"]))
        await settle { host.asked.count == 1 && voice.status == .listening }
        #expect(voice.miss == nil)
        #expect(voice.tasks.isEmpty && host.performed.isEmpty && !voice.journalText.contains("what a lovely day"))

        host.answer = { _ in VoiceIntent(forApp: true, commands: [], understood: "No session is called billing; try “switch to payments”.") }
        listener.say(.heard(["go to billing"]))
        await settle { voice.miss != nil }
        #expect(voice.miss == VoiceMiss(heard: "go to billing", suggestion: "No session is called billing; try “switch to payments”."))
        // Said under the pointer, never in a popover.
        #expect(voice.miss?.caption == "“go to billing” — No session is called billing; try “switch to payments”.")
        #expect(host.performed.isEmpty)
    }

    @Test func aPhraseThatBreaksOffWaitsQuietlyAndTheNextFinishesIt() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        host.answer = { _ in VoiceIntent(forApp: true, commands: [], understood: "", heard: "keep typing in the", unfinished: true) }
        listener.say(.heard(["keep typing in the"]))
        await settle { host.asked.count == 1 && voice.status == .listening }
        // Nothing said, nothing asked back.
        #expect(voice.miss == nil)
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.nextTab], understood: "") }
        listener.say(.heard(["chat and reply"]))
        await settle { host.performed == [.nextTab] }
        #expect(host.continued == [nil, "keep typing in the"])
        // Finished: the phrase after starts afresh.
        listener.say(.heard(["next tab"]))
        await settle { host.asked.count == 3 }
        #expect(host.continued.last == .some(nil))
    }

    @Test func aPictureIsSentOnlyWhenTheModelAsksForOne() async throws {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        // Most phrases never ask: one step, no picture.
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.press("c1.1")], understood: "Opened the link") }
        listener.say(.heard(["open that link"]))
        await settle { host.performed.count == 1 && voice.status == .listening }
        #expect(host.looks == [.phrase])

        // Asked for: the next step brings it, and what it was sent is gone once answered.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        try Data([1]).write(to: file)
        host.pictures = [VoicePicture(id: "c1", file: file, width: 640, height: 400)]
        host.looks = []
        host.answer = { _ in
            host.looks.count == 1 ? VoiceIntent(forApp: true, commands: [.look], understood: "Looking", more: true)
                : VoiceIntent(forApp: true, commands: [.click("c1 10 20", words: "docs")], understood: "Clicked docs")
        }
        listener.say(.heard(["click the red error"]))
        await settle { host.performed.count == 2 && voice.status == .listening }
        #expect(host.looks == [.phrase, .step(pictures: true)])
        // Asking to see is no action: nothing was performed for it. The click is a later step's all the same,
        // as what is on screen may have changed while the picture was read.
        #expect(host.performed == [.press("c1.1"), .click("c1 10 20", words: "docs")])
        #expect(host.followUps == [false, true])
        #expect(!FileManager.default.fileExists(atPath: file.path))

        // It looked and there was no such thing: said, and never shown as done.
        try Data([1]).write(to: file)
        host.looks = []
        #expect(voice.miss == nil)
        host.answer = { _ in
            host.looks.count == 1 ? VoiceIntent(forApp: true, commands: [.look], understood: "Looking", more: true)
                : VoiceIntent(forApp: true, commands: [], understood: "There is no red error")
        }
        listener.say(.heard(["click the red error"]))
        await settle { voice.miss != nil && voice.status == .listening }
        #expect(voice.miss == VoiceMiss(heard: "click the red error", suggestion: "There is no red error"))
        #expect(voice.exchanges.last?.state == .nothing && voice.exchanges.last?.result == "There is no red error")
        #expect(host.performed.count == 2)

        // None could be taken: said, and nothing is guessed at.
        (host.pictures, host.looks) = ([], [])
        listener.say(.heard(["click the red error"]))
        await settle { host.looks.count == 2 && voice.status == .listening }
        #expect(host.performed.count == 2)
    }

    @Test func viewsAndPicturesGoOverTheWireAndLookAndClickComeBack() throws {
        var targets = VoiceTargets(sessions: [], tools: [])
        targets.views = [.init(id: "c1", name: "a terminal")]
        targets.pictures = [VoicePicture(id: "c1", file: URL(fileURLWithPath: "/tmp/a.jpg"), width: 640, height: 400)]
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(VoiceWire.request(cli: .codex, heard: ["x"], targets: targets))) as! [String: Any]
        #expect((json["views"] as? [[String: Any]])?.first?["id"] as? String == "c1")
        let picture = try #require((json["pictures"] as? [[String: Any]])?.first)
        #expect(picture["path"] as? String == "/tmp/a.jpg" && picture["width"] as? Int == 640 && picture["height"] as? Int == 400)
        let reply = Data(#"{"for_app":true,"more":true,"actions":[{"action":"look","target":"","text":"","submit":false},{"action":"click","target":"c1 10 20","text":"docs","submit":false},{"action":"click","target":"","text":"","submit":false}],"understood":""}"#.utf8)
        #expect(VoiceWire.intent(try JSONDecoder().decode(VoiceWire.Reply.self, from: reply)).commands == [.look, .click("c1 10 20", words: "docs")])
    }

    @Test func theUsageEstimateCountsTheFirstTenMinutesAsTen() {
        var tally = VoiceControl.Tally()
        tally.tokens = VoiceUsage(input: 18_000, cached: 15_000, output: 2_000)
        // What is read from the cache is in the input already.
        #expect(tally.totalTokens == 20_000)
        #expect(Int(tally.perHour(now: tally.since.addingTimeInterval(5)).rounded()) == 120_000)
        #expect(Int(tally.perHour(now: tally.since.addingTimeInterval(7200)).rounded()) == 10_000)
    }

    @Test func theCardKeepsTheLastThreePhrasesAndWhatCameOfEach() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        host.refuse = { $0 == .press("e9") ? "the row was gone" : nil }
        host.answer = { heard in
            switch heard[0] {
            case "talk": VoiceIntent(forApp: false, commands: [], understood: "a call")
            case "rename it": VoiceIntent(forApp: true, commands: [.press("e9")], understood: "rename")
            case "my secret": VoiceIntent(forApp: true, commands: [.dictate("my secret")], understood: "dictation")
            case "sing": VoiceIntent(forApp: true, commands: [], understood: "Say show payments")
            default: VoiceIntent(forApp: true, commands: [.session("s1")], understood: "Went to payments")
            }
        }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        for heard in ["payments", "talk", "rename it"] { listener.say(.heard([heard])) }
        await settle { voice.exchanges.last?.state == .failed }
        // Talk is no phrase of the app's, and a failure says why.
        #expect(voice.exchanges.map(\.title) == ["“payments”", "“rename it”"])
        #expect(voice.exchanges.map(\.detail) == ["Went to payments", "the row was gone"])
        #expect(voice.exchanges.map(\.state) == [.done, .failed])

        // Dictation shows once however much of it there is, and only until the next phrase.
        for turn in 1...2 {
            listener.say(.heard(["my secret"]))
            await settle { voice.tally.acted == 2 + turn && voice.exchanges.last?.state == .done }
            #expect(voice.exchanges.map(\.title) == ["“payments”", "“rename it”", "Dictated"])
        }
        #expect(!voice.exchanges.contains { "\($0)".contains("secret") })
        listener.say(.heard(["sing"]))
        await settle { voice.exchanges.last?.state == .nothing }
        #expect(voice.exchanges.map(\.title) == ["“payments”", "“rename it”", "“sing”"])
    }

    @Test func aSpokenDraftSurvivesLateTranscriptionAndIsTypedOnlyOnRequest() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        let draft = "Could you please review the retry fix?"
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.say(draft)], understood: "") }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.recorded(URL(fileURLWithPath: "/nonexistent.m4a"), ended: Date()))
        await settle { voice.exchanges.last?.state == .done }
        voice.heardLate("帮我写一句", understood: "Drafted a request")
        #expect(voice.exchanges.last?.detail == draft)
        #expect(host.performed == [.say(draft)])
        let insert = VoiceCommand.type(draft, into: nil, submit: false)
        host.answer = { _ in VoiceIntent(forApp: true, commands: [insert], understood: "Inserted") }
        listener.say(.heard(["type that here"]))
        await settle { host.performed.count == 2 }
        #expect(host.toldRecent.last == ["帮我写一句 → \(draft)"])
        #expect(host.performed == [.say(draft), insert])

        voice.setEnabled(false)
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.say("Hello")], understood: "") }
        listener.say(.heard(["hi"]))
        await settle { host.performed.count == 3 }
        #expect(host.toldRecent.last == [])
    }

    @Test func anAnswerAfterLookingReplacesTheLookInHistory() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        host.pictures = [.init(id: "c1", file: URL(fileURLWithPath: "/nonexistent-\(UUID()).jpg"), width: 640, height: 400)]
        host.answer = { [unowned host] _ in
            host.looks.count == 1 ? VoiceIntent(forApp: true, commands: [.look], understood: "Looking", more: true)
                : VoiceIntent(forApp: true, commands: [.say("Build passed.")], understood: "Answered")
        }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.heard(["what happened?"]))
        await settle { voice.exchanges.last?.state == .done }
        #expect(voice.exchanges.last?.detail == "Build passed.")
        listener.say(.heard(["and now?"]))
        await settle { host.performed.count == 2 }
        #expect(host.toldRecent.last == ["what happened? → Build passed."])
    }

    /// An answer given early has no words yet: they are filled in when the turn ends.
    @Test func thePhraseOnTheCardIsFilledInWhenItsWordsCome() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        // As the backend's `early` answers: the actions alone.
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.session("s1")], understood: "") }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        let recording = VoiceEvent.recorded(URL(fileURLWithPath: "/nonexistent.m4a"), ended: Date())
        listener.say(recording)
        await settle { voice.exchanges.last?.state == .done }
        #expect(voice.exchanges.map(\.title) == ["…"])
        voice.heardLate("open payments", understood: "Went to payments")
        #expect(voice.exchanges.last?.title == "“open payments”" && voice.exchanges.last?.detail == "Went to payments")

        // One that failed keeps why, under its own words.
        host.refuse = { _ in "the row was gone" }
        listener.say(recording)
        await settle { voice.exchanges.last?.state == .failed }
        voice.heardLate("show the diff", understood: "Opened the diff")
        #expect(voice.exchanges.map(\.title) == ["“open payments”", "“show the diff”"])
        #expect(voice.exchanges.last?.detail == "the row was gone")
    }

    /// A failed action is why the request failed, though the model then finds nothing more to do.
    @Test func aRequestThatGivesUpAfterAFailureIsNotShownAsDone() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        host.answer = { _ in
            VoiceIntent(forApp: true, commands: host.steps.count == 1 ? [.press("e9")] : [], understood: "rename", more: host.steps.count == 1)
        }
        host.refuse = { _ in "the row was gone" }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.heard(["rename it"]))
        await settle { voice.exchanges.last.map { $0.state != .doing } ?? false }
        #expect(host.steps.count == 2)
        #expect(voice.exchanges.last?.state == .failed && voice.exchanges.last?.detail == "the row was gone")
    }

    /// One cut short by switching off is not left in progress.
    @Test func switchingOffEndsThePhraseOnTheCard() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.press("e1")], understood: "open", more: true) }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.heard(["open it"]))
        await settle { voice.exchanges.last?.state == .doing }
        voice.setEnabled(false)
        #expect(voice.exchanges.last?.state == .nothing)
    }

    /// What was dictated is told nowhere, written or refused.
    @Test func aRefusedDictationsWordsAreNeitherShownNorLogged() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.dictate("my secret")], understood: "") }
        host.refuse = { _ in "an agent is asking" }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.recorded(URL(fileURLWithPath: "/nonexistent.m4a"), ended: Date()))
        await settle { voice.exchanges.last?.state == .failed }
        voice.heardLate("my secret", understood: "dictation")
        #expect(voice.exchanges.map(\.title) == ["an agent is asking"])
        #expect(!voice.journalText.contains("secret"))
    }

    @Test func aLateDictationCannotAppearAfterStoppingOrInTheNextRun() async throws {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.dictate("private words")], understood: "") }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.recorded(URL(fileURLWithPath: "/nonexistent.m4a"), ended: Date()))
        await settle { voice.exchanges.last?.state == .done }
        let payload = try JSONSerialization.data(withJSONObject: ["listening_id": voice.listeningID.uuidString,
                                                                  "heard": "private words", "understood": "private words"])
        let old = try JSONDecoder().decode(VoiceLate.self, from: payload)
        voice.setEnabled(false)
        voice.receiveLate(old)
        voice.heardLate("private words", understood: "private words")
        voice.setEnabled(true)
        defer { voice.setEnabled(false) }
        await settle { voice.status == .listening }
        #expect(voice.listeningID != old.listeningID)
        voice.receiveLate(old)
        #expect(!voice.journalText.contains("private words"))
        #expect(voice.exchanges.allSatisfy { !$0.title.contains("private words") && !$0.detail.contains("private words") })
    }

    @Test func onlyAClickOffTheMicrophoneAndItsCardIsOutside() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let region = VoiceCardRegion(frame: NSRect(x: 10, y: 10, width: 50, height: 40))
        window.contentView?.addSubview(region)
        #expect(VoiceCardRegion.holds(NSPoint(x: 20, y: 20), in: window))
        #expect(!VoiceCardRegion.holds(NSPoint(x: 120, y: 20), in: window))
        region.removeFromSuperview()
        #expect(!VoiceCardRegion.holds(NSPoint(x: 20, y: 20), in: window))
    }

    /// The sidebar's foot: the account, voice control's switch at the end, and its card over them.
    private func footerPage(_ voice: VoiceControl, _ card: VoiceCardState, width: CGFloat) -> (view: NSView, card: VoiceCardOverlay) {
        let page = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 520))
        let footer = NSStackView(views: [SidebarAccountButton(shell: ShellStore(preferences: defaults()), settings: {}), VoiceFooterButton(voice: voice)])
        footer.spacing = 0
        footer.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(footer)
        NSLayoutConstraint.activate([footer.leadingAnchor.constraint(equalTo: page.leadingAnchor), footer.trailingAnchor.constraint(equalTo: page.trailingAnchor),
                                     footer.bottomAnchor.constraint(equalTo: page.bottomAnchor), footer.heightAnchor.constraint(equalToConstant: VoiceFooterButton.height)])
        return (page, VoiceCardOverlay(voice: voice, state: card, over: page))
    }

    /// The button as the sidebar has it, clicked by events of the app's own.
    @Test(.timeLimit(.minutes(1))) func aClickOnlySwitchesItAndARightClickDoesNothing() async throws {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        _ = NSApplication.shared
        let card = VoiceCardState()
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 250, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let page = footerPage(voice, card, width: 250)
        defer { withExtendedLifetime(page.card) {} }
        let privacy = PressButton("Privacy test") {}.named(VoicePrivacyPane.screen.identifier)
        let toggle = NSButton(checkboxWithTitle: "Mic test", target: nil, action: nil)
        toggle.setAccessibilityIdentifier(VoiceControl.settingsIdentifier)
        toggle.cell?.setAccessibilityIdentifier(VoiceControl.settingsIdentifier)
        for (index, control) in ([PressButton("Visible") {}, privacy, toggle] as [NSButton]).enumerated() {
            control.frame = NSRect(x: 10, y: 300 + index * 30, width: 160, height: 24)
            page.view.addSubview(control)
        }
        window.contentView = page.view
        window.showAside()
        defer { card.close(); window.close() }
        try await Task.sleep(for: .milliseconds(300))
        func event(_ type: NSEvent.EventType, _ point: NSPoint, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        func click(_ type: NSEvent.EventType, _ point: NSPoint, _ flags: NSEvent.ModifierFlags = []) async throws {
            // The release is queued first: a control tracks the mouse until it comes.
            let release: NSEvent.EventType = type == .leftMouseDown ? .leftMouseUp : .rightMouseUp
            NSApp.postEvent(try event(release, point), atStart: false)
            // Handed to its window: through the app, the voice control and the drop panels of the tests beside this one would hear it.
            // Taken from the queue first, which makes it the app's current event.
            NSApp.postEvent(try event(type, point, flags), atStart: true)
            window.sendEvent(try #require(NSApp.nextEvent(matching: type == .leftMouseDown ? .leftMouseDown : .rightMouseDown, until: nil, inMode: .default, dequeue: true)))
            // The unit tests run no app, so nothing else takes events from the queue. On a busy machine it can say it
            // is empty with the release still to come, which would leave the button held: looked at again until that
            // is seen, the other tests let run in between.
            var released = false
            for _ in 0..<100 where !released {
                while let next = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true) {
                    if next.type == release, next.windowNumber == window.windowNumber { released = true; window.sendEvent(next) } else { NSApp.sendEvent(next) }
                }
                if !released { try await Task.sleep(for: .milliseconds(50)) }
            }
            #expect(released, "The click was never delivered")
            try await Task.sleep(for: .milliseconds(500))
        }
        let microphone = NSPoint(x: 228, y: 21), list = NSPoint(x: 100, y: 480)

        // Its own window's: the other tests have theirs open too.
        window.title = "Voice switch"
        func look() async -> [String] { await AppControl().look().filter { $0.window == window.title }.map(\.label) }
        let inactive = await look()
        #expect(inactive.contains("Visible") && !inactive.contains("Mic test") && !inactive.contains("Voice Control"))
        #expect(!inactive.contains("Privacy test"))
        try await click(.leftMouseDown, microphone)
        await settle { voice.status == .listening }
        #expect(voice.status == .listening)
        #expect(!card.shown)

        try await click(.rightMouseDown, microphone)
        #expect(!card.shown)
        #expect(voice.enabled)
        try await click(.leftMouseDown, microphone, .control)
        #expect(voice.enabled && !card.shown, "a Control-click is a right click")
        card.open()
        // Its Stops are the person's: voice and `cascade-control` are never offered them.
        voice.applyTasks([VoiceTaskChange(op: "open", title: "answer with yes", wake: ["agent_finished"])])
        try await Task.sleep(for: .milliseconds(200))
        let offered = await look()
        #expect(offered.contains("Visible") && !offered.contains { $0.contains("Voice Control") } && !offered.contains("Stop"), "\(offered)")
        // Drawn over the list, inside the sidebar's sides; gone again once closed.
        let onCard = NSPoint(x: 100, y: 60)
        #expect(VoiceCardRegion.holds(onCard, in: window) && !VoiceCardRegion.holds(NSPoint(x: 4, y: 60), in: window))
        // Handed to the card alone: sent through the app, the other tests' voice control running beside
        // this one would take it for the person taking over.
        card.clicked(try event(.leftMouseDown, onCard))
        #expect(card.shown)
        card.clicked(try event(.leftMouseDown, list))
        #expect(!card.shown)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!VoiceCardRegion.holds(onCard, in: window))
    }

    /// The level is told many times a second: it moves the bars, and the card and its buttons stay the ones they are.
    @Test func theMicrophonesLevelLeavesTheCardAsItStands() async throws {
        let listener = ScriptedListener(), host = Host(), voice = heedless(listener)
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        let card = VoiceCard(voice: voice) {}
        func title() -> NSTextField? { card.first(NSTextField.self) { $0.stringValue == String(localized: "Listening") } }
        // What the bars read as they were made is told to the card once.
        listener.say(.level(0.1))
        await settle { voice.level == 0.1 }
        try await Task.sleep(for: .milliseconds(100))
        let stands = try #require(title())
        for level in [Float(0.3), 0.6, 0.2] {
            listener.say(.level(level))
            await settle { voice.level == level }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(title() === stands)
        voice.setEnabled(false)
    }

    @Test func liveFooterTogglesMicrophoneAndCaptionsByHandOnly() async throws {
        let host = Host(), peer = Peer(), card = VoiceCardState()
        let call = CodexCall { _, changed in peer.changed = changed; return peer }
        let voice = VoiceControl(listener: ScriptedListener(), defaults: defaults(), call: call, microphonePermission: { true })
        voice.host = host
        let store = UserDefaults.standard, kept = store.object(forKey: FakeCursor.captionsKey)
        store.removeObject(forKey: FakeCursor.captionsKey)
        defer { call.end(); store.set(kept, forKey: FakeCursor.captionsKey) }
        _ = NSApplication.shared
        let width = MainWindowMetrics.sidebarMin
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: width, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let page = footerPage(voice, card, width: width)
        defer { withExtendedLifetime(page.card) {} }
        let visible = PressButton("Visible") {}
        visible.frame = NSRect(x: 10, y: 440, width: 160, height: 24)
        page.view.addSubview(visible)
        window.contentView = page.view
        let dictate = DictationButton {}
        dictate.frame = NSRect(x: 20, y: 300, width: 32, height: 32)
        window.contentView?.addSubview(dictate)
        window.showAside()
        defer { card.close(); window.close() }
        try await Task.sleep(for: .milliseconds(300))
        func press(_ x: CGFloat) async throws {
            func event(_ type: NSEvent.EventType) throws -> NSEvent {
                try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 21), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            }
            // Handed to its window, as above; the release is in the queue for a button that looks for it there.
            NSApp.postEvent(try event(.leftMouseUp), atStart: true)
            window.sendEvent(try event(.leftMouseDown))
            while let next = NSApp.nextEvent(matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true) { next.window?.sendEvent(next) }
            try await Task.sleep(for: .milliseconds(350))
        }
        // Expand from the resting waveform, then use the controls at their final positions.
        voice.startCall()
        await settle { !host.calls.isEmpty }
        peer.changed?(true)
        try await Task.sleep(for: .milliseconds(400))
        let mute = width - 42 - 15, captions = mute - 30
        try await press(captions)
        // It switches the text under the pointer and opens nothing.
        #expect(store.object(forKey: FakeCursor.captionsKey) as? Bool == false && !card.shown)
        try await press(mute)
        #expect(call.isMuted && !card.shown)
        let offered = await AppControl().look().map(\.label)
        #expect(offered.contains("Visible"))
        #expect(!offered.contains(String(localized: "Dictate text")))
        #expect(!offered.contains(String(localized: "Unmute microphone")))
        #expect(!offered.contains(String(localized: "Show text under the pointer")))
        try await press(mute)
        try await press(captions)
        #expect(store.object(forKey: FakeCursor.captionsKey) as? Bool == true && !card.shown)
        #expect(peer.mutes == [true, false] && !call.isMuted && call.state == .connected)
        try await press(width - 21)
        #expect(call.state == .idle && peer.closed)
    }

    @Test func phrasesAreReadInTheOrderSaid() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        host.answer = { heard in VoiceIntent(forApp: true, commands: [.session(heard[0])], understood: "") }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        for id in ["a", "b", "c"] { listener.say(.heard([id])) }
        await settle { host.performed.count == 3 }
        #expect(host.performed == [.session("a"), .session("b"), .session("c")])
    }

    @Test func theMeterFollowsTheMicrophoneAndEachPhraseShowsHowItEnded() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.level(0.6))
        await settle { voice.level == 0.6 }
        #expect(voice.level == 0.6)

        host.answer = { _ in VoiceIntent(forApp: false, commands: [], understood: "") }
        listener.say(.heard(["hmm"]))
        await settle { voice.outcome == .nothing }
        #expect(voice.outcome == .nothing)

        host.answer = { _ in VoiceIntent(forApp: true, commands: [.nextSession], understood: "next") }
        listener.say(.heard(["next session"]))
        await settle { voice.outcome == .acted }
        #expect(voice.outcome == .acted)
    }

    @Test func itAlwaysListensForAstraWithTheRecording() async {
        let listener = ScriptedListener(), host = Host(), store = defaults()
        // A choice an earlier version stored does not matter: voice needs Codex's GPT-6.3 Astra.
        store.set("claude", forKey: "voiceControlAgent")
        store.set("sonnet", forKey: VoiceControl.modelKey(.claude))
        let voice = VoiceControl(listener: listener, defaults: store)
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        #expect(host.conversations == [.codex])
        #expect(host.models == [VoiceControl.hearingModel])
        #expect(listener.recording == [true])
    }

    @Test func aConversationThatCannotOpenSaysWhy() async {
        let listener = ScriptedListener(), host = Host()
        host.opening = VoiceUnavailable(reason: "Codex CLI could not start")
        let voice = heedless(listener)
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status != .starting }
        #expect(voice.status == .failed("Codex CLI could not start"))
    }

    @Test func switchedOffItStopsAndEndsTheConversation() async {
        let listener = ScriptedListener(), host = Host(), store = defaults()
        let voice = VoiceControl(listener: listener, defaults: store)
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        voice.toggle()
        #expect(voice.status == .off)
        #expect(!store.bool(forKey: VoiceControl.enabledKey))
        await settle { !listener.listening && host.conversations.count == 2 }
        #expect(!listener.listening)
        #expect(host.conversations == [.codex, nil])
        listener.say(.heard(["switch to payments"]))
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(host.asked.isEmpty)
    }

    @Test func aStartThatFailsSaysWhyAndCanBeTriedAgain() async {
        let listener = ScriptedListener(failure: .microphone)
        let voice = heedless(listener)
        voice.host = Host()
        voice.setEnabled(true)
        await settle { voice.status != .starting }
        #expect(voice.status == .failed(VoiceUnavailable.microphone.reason))
        // Left on, it only shows at the button; switched on by hand, it is said too.
        var said: [String] = []
        let reply = VoiceControl.reply
        VoiceControl.reply = { said.append($0) }
        defer { VoiceControl.reply = reply }
        voice.toggle()
        #expect(voice.status == .off)
        voice.toggle()
        await settle { voice.status != .starting }
        #expect(said.contains(VoiceUnavailable.microphone.reason))
    }

    @Test func aListenerThatFailsWhileListeningIsShown() async {
        let listener = ScriptedListener()
        let voice = heedless(listener)
        voice.host = Host()
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.failed("The microphone was disconnected."))
        await settle { voice.status != .listening }
        #expect(voice.status == .failed("The microphone was disconnected."))
    }

    @Test func leftOnItListensAgainAtLaunch() async {
        let store = defaults()
        store.set(true, forKey: VoiceControl.enabledKey)
        let voice = VoiceControl(listener: ScriptedListener(), defaults: store)
        voice.host = Host()
        voice.restore()
        await settle { voice.status == .listening }
        #expect(voice.status == .listening)
        let off = VoiceControl(listener: ScriptedListener(), defaults: defaults())
        off.restore()
        #expect(off.status == .off)
    }

    /// Of this test's own taking over alone (`userActed`): every test's clicks and keys go through the one app, and any of them would stop it.
    private func heedless(_ listener: any VoiceListening) -> VoiceControl { VoiceControl(listener: listener, defaults: defaults(), watch: nil) }

    @Test func aRequestGoesOnStepByStepOnWhatItsActionsOpen() async throws {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        var answers = [
            VoiceIntent(forApp: true, commands: [.press("e1")], understood: "open the options", more: true),
            VoiceIntent(forApp: true, commands: [.press("w1.2")], understood: "pick option one", more: true),
            VoiceIntent(forApp: true, commands: [], understood: "done"),
        ]
        host.answer = { _ in answers.removeFirst() }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.heard(["open the options and pick the first"]))
        await settle { host.steps.count == 3 && voice.status == .listening }
        #expect(host.performed == [.press("e1"), .press("w1.2")])
        try #require(host.steps.count == 3)
        #expect(host.steps[0] == nil)
        #expect(host.steps[1]?.contains("press(\"e1\")") == true)
        #expect(host.steps[2]?.contains("w1.2") == true)
        // The second step acts on what the first opened, which no one has seen yet.
        #expect(host.followUps == [false, true])
    }

    @Test func whenYouTakeOverTheRestOfTheRequestIsLeftToYou() async {
        let listener = ScriptedListener(), host = Host()
        let voice = heedless(listener)
        voice.host = host
        host.answer = { _ in
            // You click while the model is still deciding.
            voice.userActed()
            return VoiceIntent(forApp: true, commands: [.press("e1"), .press("e2")], understood: "both", more: true)
        }
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        listener.say(.heard(["press both"]))
        await settle { voice.journal.contains { $0.text == "Stopped: you took over" } }
        #expect(host.performed.isEmpty)
        #expect(host.steps.count == 1)
        voice.setEnabled(false)
    }

    @Test func withCodexHearingTheVoiceEachRecordingGoesToAstraAndIsRemoved() async throws {
        let listener = ScriptedListener(), host = Host(), store = defaults()
        let voice = VoiceControl(listener: listener, defaults: store)
        voice.host = host
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.session("s1")], understood: "payments", heard: "go to payments") }
        voice.toggle()
        await settle { voice.status == .listening }
        #expect(listener.recording == [true])
        #expect(host.models == [VoiceControl.hearingModel])

        let file = try VoiceRecordingFixture.file()
        listener.say(.recorded(file, ended: Date().addingTimeInterval(-1)))
        await settle { host.performed.count == 1 }
        // Measured from when the voice ended, a second before it was sent.
        await settle { voice.tally.lastToAction != nil }
        #expect((voice.tally.lastToAction ?? 0) >= 1)
        #expect(voice.journal.contains { $0.text.hasPrefix("Speech to first action:") })
        #expect(host.performed == [.session("s1")])
        #expect(host.audios == [file])
        #expect(host.asked.first?.heard == [])
        await settle { !FileManager.default.fileExists(atPath: file.path) }
        #expect(!FileManager.default.fileExists(atPath: file.path))

    }
}

private enum VoiceRecordingFixture {
    static func file() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("voice-test-\(UUID().uuidString).wav")
        try Data([0]).write(to: url)
        return url
    }
}

/// A recorded phrase is kept only if macOS's classifier hears a voice in it.
@Suite struct VoiceRecordingTests {
    @Test func silenceIsWrittenAndIsNotSpeech() throws {
        let file = try SpeechVoiceListener.write([Float](repeating: 0, count: 16_000), rate: 16_000)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(FileManager.default.fileExists(atPath: file.path))
        #expect(SpeechVoiceListener.speechScore(file) < SpeechVoiceListener.speechNeeded)
        // Written as AAC, a fifth of a WAV's size, which Codex takes as it is.
        #expect(file.pathExtension == "m4a")
        let format = try AVAudioFile(forReading: file).fileFormat
        #expect(format.streamDescription.pointee.mFormatID == kAudioFormatMPEG4AAC)
    }

    /// The check made while a phrase is said gives what the file's would.
    @Test func silenceFedLiveIsNotSpeech() throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let live = try #require(LiveSpeech(format: format))
        for _ in 0..<10 {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1_600))
            buffer.frameLength = 1_600
            live.feed(buffer)
        }
        #expect(live.finish() < SpeechVoiceListener.speechNeeded)
    }
}

/// The pointer's caption is read whole: a long one wraps over lines rather than being cut to one.
@Suite @MainActor struct FakeCursorCaptionTests {
    @Test func aLongCaptionWrapsOverSeveralLinesWithinItsWidth() {
        let line = FakeCursor.captionSize("Open").height
        let long = FakeCursor.captionSize("“go to billing” — No session is called billing; try “switch to payments”, or say which project it is in.")
        #expect(long.height >= line * 2)
        #expect(long.width <= 380)
        // Never cut short: a caption as long as it is shows every line, each word whole.
        let text = String(repeating: "a very long caption ", count: 40)
        let huge = FakeCursor.captionSize(text)
        let label = FakeCursor.captionLabel()
        label.stringValue = text
        label.frame = NSRect(origin: .zero, size: huge)
        #expect(huge.height >= line * 10)
        #expect(label.cell?.cellSize(forBounds: label.bounds).height ?? .infinity <= huge.height)
    }

    @Test func anElementsPlaceIsFromItsWindowsLeftAndTop() {
        let window = NSRect(x: 100, y: 100, width: 1000, height: 800)
        // Near the top left (AppKit's y grows upwards), and in the right half lower down.
        #expect(UIElement.place(of: NSRect(x: 130, y: 840, width: 20, height: 20), in: window) == "x 4 y 6")
        #expect(UIElement.place(of: NSRect(x: 890, y: 290, width: 20, height: 20), in: window) == "x 80 y 75")
        let element = UIElement(id: "w1.3", kind: "button", label: "Copy message", value: nil, window: nil,
                                at: "x 60 y 40", near: "Fix the build")
        #expect(VoiceWire.describe(element) == "button — Copy message (by “Fix the build”) @ x 60 y 40")
    }
}


/// Requests that go on: opened by the model, woken by what the app sees, closed by the model or you.
@MainActor @Suite struct VoiceTasksTests {
    private let watch = VoiceTaskChange(op: "open", title: "answer the agent's questions with yes", wake: ["agent_permission", "agent_finished"], session: "s1")

    @Test func tasksAreOpenedNotedChangedAndClosed() {
        let tasks = VoiceTasks()
        tasks.apply([watch, VoiceTaskChange(op: "open", title: "go back to payments", wake: ["time"], minutes: 10)])
        #expect(tasks.open.map(\.id) == ["t1", "t2"])
        #expect(tasks.open[0].wake == [.agentPermission, .agentFinished])
        // A note keeps what it waits on; one with a wake changes it.
        tasks.apply([VoiceTaskChange(op: "note", id: "t1", note: "answered yes to npm test")])
        #expect(tasks.open[0].notes == ["answered yes to npm test"])
        #expect(tasks.open[0].session == "s1")
        tasks.apply([VoiceTaskChange(op: "note", id: "t1", wake: ["run_finished"], match: "failed")])
        #expect(tasks.open[0].wake == [.runFinished])
        #expect(tasks.open[0].match == "failed")
        #expect(tasks.open[0].session == nil)
        // Nothing unknown is kept, and done closes it.
        tasks.apply([VoiceTaskChange(op: "open", title: "nothing to wait on", wake: ["sunrise"]), VoiceTaskChange(op: "done", id: "t9")])
        #expect(tasks.open.count == 2)
        tasks.apply([VoiceTaskChange(op: "done", id: "t2")])
        #expect(tasks.open.map(\.id) == ["t1"])
        // A new task never takes a closed one's id.
        tasks.apply([watch])
        #expect(tasks.open.map(\.id) == ["t1", "t3"])
    }

    @Test func aTaskIsWokenOnlyByItsKindItsSessionAndItsWord() {
        let tasks = VoiceTasks()
        tasks.apply([watch, VoiceTaskChange(op: "open", title: "tell me when CI passes", wake: ["activity"], session: "s1", match: "passed")])
        #expect(tasks.woken(by: VoiceWake(kind: .agentPermission, session: "s1", text: "asks to run npm test")).map(\.id) == ["t1"])
        #expect(tasks.woken(by: VoiceWake(kind: .agentPermission, session: "s2", text: "asks")).isEmpty)
        #expect(tasks.woken(by: VoiceWake(kind: .runFinished, session: "s1", text: "ended")).isEmpty)
        // Activity belongs to no session: the word decides.
        #expect(tasks.woken(by: VoiceWake(kind: .activity, text: "Activity: CI passed on #642")).map(\.id) == ["t2"])
        #expect(tasks.woken(by: VoiceWake(kind: .activity, text: "Activity: CI failed on #642")).isEmpty)
        // A task's own timer wakes it alone.
        #expect(tasks.woken(by: VoiceWake(kind: .agentFinished, session: "s1", text: "", task: "t2")).isEmpty)
    }

    @Test func aTaskIsWokenAtMostSoOftenAnHourAndItsTimerComesDue() {
        let tasks = VoiceTasks()
        let start = Date(timeIntervalSince1970: 1_000_000)
        tasks.apply([watch, VoiceTaskChange(op: "open", title: "every ten minutes, check the build", wake: ["time"], minutes: 10)], now: start)
        for minute in 0..<VoiceTasks.wakesPerHour { tasks.wake(["t1"], now: start.addingTimeInterval(Double(minute) * 60)) }
        let wake = VoiceWake(kind: .agentFinished, session: "s1", text: "")
        #expect(tasks.woken(by: wake, now: start.addingTimeInterval(1800)).isEmpty)
        #expect(tasks.woken(by: wake, now: start.addingTimeInterval(3600 + 60)).map(\.id) == ["t1"])
        #expect(tasks.due(now: start.addingTimeInterval(9 * 60)).isEmpty)
        #expect(tasks.due(now: start.addingTimeInterval(10 * 60)).map(\.id) == ["t2"])
        tasks.wake(["t2"], now: start.addingTimeInterval(10 * 60))
        #expect(tasks.due(now: start.addingTimeInterval(11 * 60)).isEmpty)
    }

    @Test func theModelsTasksAndSayAreReadOffTheReply() throws {
        let json = #"{"for_app":true,"more":false,"actions":[{"action":"say","target":"","text":"Build passed","submit":false},{"action":"say","target":"","text":" ","submit":false}],"tasks":[{"op":"open","id":"","title":"tell me when the build ends","wake":["run_finished"],"session":"s1","match":"","minutes":0,"note":""}],"heard":"","understood":"watching the build"}"#
        let intent = VoiceWire.intent(try JSONDecoder().decode(VoiceWire.Reply.self, from: Data(json.utf8)))
        #expect(intent.commands == [.say("Build passed")])
        // Return alone: no text, with submit; no text without it is nothing.
        let enter = #"{"actions":[{"action":"type","target":"","text":"","submit":true},{"action":"type","target":"","text":"","submit":false}],"understood":""}"#
        #expect(VoiceWire.intent(try JSONDecoder().decode(VoiceWire.Reply.self, from: Data(enter.utf8))).commands == [.type("", into: nil, submit: true)])
        #expect(intent.tasks == [VoiceTaskChange(op: "open", title: "tell me when the build ends", wake: ["run_finished"], session: "s1")])
    }
}

/// Tasks in voice control: what opens them, what wakes them, and that a woken task acts on its own
/// only once your hands are still.
@MainActor @Suite struct VoiceControlTaskTests {
    private func listening() async -> (VoiceControl, Host) {
        let voice = VoiceControl(listener: ScriptedListener(), defaults: TestDefaults.store("voice-task-tests"))
        let host = Host()
        voice.host = host
        voice.gather = .milliseconds(10)
        voice.secondsIdle = { 60 }
        voice.setEnabled(true)
        await settle(seconds: 1) { voice.status == .listening }
        return (voice, host)
    }
    private func settle(seconds: Double = 1, _ condition: @MainActor () -> Bool) async {
        for _ in 0..<Int(seconds * 200) where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
    }
    private let watch = VoiceTaskChange(op: "open", title: "answer the agent's questions with yes", wake: ["agent_permission"], session: "s1")

    @Test func aPhraseThatOpensATaskIsTakenNotMissed() async {
        let listener = ScriptedListener(), host = Host()
        let voice = VoiceControl(listener: listener, defaults: TestDefaults.store("voice-task"))
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        host.answer = { _ in VoiceIntent(forApp: true, commands: [], understood: "Answering the agent's questions with yes", tasks: [self.watch]) }
        listener.say(.heard(["keep answering the agent's questions with yes"]))
        await settle { !voice.tasks.isEmpty && host.prepared == 1 }
        #expect(voice.tasks.open.map(\.title) == ["answer the agent's questions with yes"])
        // The tasks' own conversation is opened with the first task, and it is no miss.
        #expect(host.prepared == 1)
        #expect(voice.miss == nil)
        #expect(voice.lastCommand == "Answering the agent's questions with yes")
        // The next phrase is told the open task, so "stop that" can close it.
        host.answer = { _ in VoiceIntent(forApp: true, commands: [], understood: "Stopped", tasks: [VoiceTaskChange(op: "done", id: "t1")]) }
        listener.say(.heard(["stop that"]))
        await settle { voice.tasks.isEmpty }
        #expect(host.toldTasks.last?.first?.id == "t1")
        #expect(voice.tasks.isEmpty)
    }

    @Test func aWakeIsAskedInTheTasksConversationAndActedOnWithTheTaskNoted() async {
        let (voice, host) = await listening()
        voice.applyTasks([watch])
        host.wakeAnswer = { _ in
            VoiceIntent(forApp: true, commands: [.type("yes", into: nil, submit: true)], understood: "answered yes",
                        tasks: [VoiceTaskChange(op: "note", id: "t1", note: "answered yes to npm test")])
        }
        // A kind no task waits on, and another session's, wake nothing.
        voice.wake(VoiceWake(kind: .activity, text: "Activity: #642 merged"))
        voice.wake(VoiceWake(kind: .agentPermission, session: "s2", text: "asks"))
        voice.wake(VoiceWake(kind: .agentPermission, session: "s1", text: "The agent of payments asks to run a tool: Bash — npm test"))
        await settle { host.performed.count == 1 }
        #expect(host.wakes == ["The agent of payments asks to run a tool: Bash — npm test"])
        #expect(host.performed == [.type("yes", into: nil, submit: true)])
        #expect(voice.tasks.open.first?.notes == ["answered yes to npm test"])
        #expect(voice.tasks.open.first?.woken.count == 1)
        // No phrase was asked: a wake is the tasks' own.
        #expect(host.asked.isEmpty)
    }

    @Test func aWokenTaskWaitsForYourHandsToBeStill() async {
        let (voice, host) = await listening()
        var idle: TimeInterval = 0
        voice.secondsIdle = { idle }
        voice.applyTasks([watch])
        host.wakeAnswer = { _ in VoiceIntent(forApp: true, commands: [.type("yes", into: nil, submit: true)], understood: "") }
        voice.wake(VoiceWake(kind: .agentPermission, session: "s1", text: "asks"))
        await settle { host.wakes.count == 1 }
        try? await Task.sleep(for: .milliseconds(400))
        #expect(host.performed.isEmpty)
        idle = 5
        await settle { host.performed.count == 1 }
        #expect(host.performed.count == 1)
    }

    @Test func stoppingATaskStopsWhatItIsDoing() async {
        let (voice, host) = await listening()
        voice.secondsIdle = { 60 }
        voice.applyTasks([watch])
        host.wakeAnswer = { _ in VoiceIntent(forApp: true, commands: [.press("e1"), .type("yes", into: nil, submit: true)], understood: "") }
        // Stopped while its first action is done: the second is not.
        host.refuse = { _ in voice.stopTask("t1"); return nil }
        voice.wake(VoiceWake(kind: .agentPermission, session: "s1", text: "asks"))
        await settle(seconds: 3) { voice.journal.contains { $0.text.hasPrefix("Task stopped before") } }
        #expect(host.performed == [.press("e1")])
    }

    @Test func everyTaskIsStoppedAtOnce() async {
        let (voice, _) = await listening()
        voice.applyTasks([watch, VoiceTaskChange(op: "open", title: "tell me", wake: ["agent_finished"])])
        #expect(voice.tasks.open.count == 2)
        voice.stopAllTasks()
        #expect(voice.tasks.open.isEmpty && voice.enabled)
    }

    /// Closed by the model in the answer that acts for it: the actions are still done.
    @Test func aTaskClosedInItsLastAnswerStillActs() async {
        let (voice, host) = await listening()
        voice.secondsIdle = { 60 }
        voice.applyTasks([watch])
        host.wakeAnswer = { _ in
            VoiceIntent(forApp: true, commands: [.press("e1"), .press("e2")], understood: "", tasks: [VoiceTaskChange(op: "done", id: "t1")])
        }
        voice.wake(VoiceWake(kind: .agentPermission, session: "s1", text: "asks"))
        await settle(seconds: 3) { host.performed.count == 2 }
        #expect(voice.tasks.isEmpty && host.performed == [.press("e1"), .press("e2")])
    }

    @Test func aRunThatEndsWakesTheTaskWaitingOnIt() async {
        let (voice, host) = await listening()
        host.runs = [VoiceRun(session: "s1", name: "payments", running: true, launched: false, error: nil)]
        voice.applyTasks([VoiceTaskChange(op: "open", title: "when the build fails, tell the agent", wake: ["run_finished"], session: "s1")])
        // Seen running first, then ended with an error.
        try? await Task.sleep(for: .milliseconds(1300))
        host.runs = [VoiceRun(session: "s1", name: "payments", running: false, launched: false, error: "no provisioning profile")]
        await settle(seconds: 3) { host.wakes.count == 1 }
        #expect(host.wakes.first == "The Run in session payments (s1) ended, failing: no provisioning profile")
    }

    @Test func tasksStillWakeAfterListeningRestarts() async {
        let (voice, host) = await listening()
        voice.applyTasks([watch])
        // A setting that restarts listening: the tasks, and what wakes them, go on.
        voice.hearsVoice = false
        await settle { voice.status == .listening }
        voice.hearsVoice = true
        await settle { voice.status == .listening }
        #expect(voice.tasks.open.count == 1)
        host.wakeAnswer = { _ in VoiceIntent(forApp: true, commands: [.nextTab], understood: "") }
        voice.wake(VoiceWake(kind: .agentPermission, session: "s1", text: "asks"))
        await settle { host.performed.count == 1 }
        #expect(host.wakes == ["asks"])
        // A woken task acts unattended: what only a person may do is refused it.
        #expect(host.unattended == [true])
    }

    @Test func anActionThatFailsStopsTheOnesAfterIt() async {
        let listener = ScriptedListener(), host = Host()
        let voice = VoiceControl(listener: listener, defaults: TestDefaults.store("voice-task"))
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }
        host.answer = { _ in VoiceIntent(forApp: true, commands: [.session("s9"), .type("fix the retry", into: nil, submit: true)], understood: "") }
        host.refuse = { command in command == .session("s9") ? "No session s9 can be shown now." : nil }
        listener.say(.heard(["go to payments and type fix the retry"]))
        await settle { host.performed.count == 1 && voice.status == .listening }
        try? await Task.sleep(for: .milliseconds(200))
        // Never typed into whatever had the focus instead; a phrase is attended.
        #expect(host.performed == [.session("s9")])
        #expect(host.unattended == [false])
        // Said under the pointer, not shown as done.
        #expect(voice.miss?.suggestion == "No session s9 can be shown now.")
    }

    @Test func onlyAPersonApprovesAllowsOrDeletes() {
        for label in ["Allow", "Always allow", "Approve", "Delete Session", "Discard changes", "Remove", "Force push",
                      "Yes", "OK", "Continue", "Yes, don't ask again", "Install", "允许", "确定", "继续", "はい",
                      "Merge pull request", "Push", "Commit", "Publish", "Quit Cascade", "Sign out", "合并", "マージ", "병합"] {
            #expect(AppControl.needsPerson(label), "\(label)")
        }
        for label in ["Settings", "New Tab", "Run", "Deny", "Pull Requests", "Allowance", "Okayama", "Copy message", "设置"] {
            #expect(!AppControl.needsPerson(label), "\(label)")
        }
        // The strip's icons.
        for tool in WorkspaceTool.allCases {
            #expect(!AppControl.needsPerson("\(tool.title)"), "\(tool)")
        }
    }

    /// The app's own buttons are a person's in every language it ships, not only the ones whose words
    /// are listed: known by the English each translation is of.
    @Test func onlyAPersonApprovesAllowsOrDeletesInEveryLanguage() throws {
        struct Catalog: Decodable {
            struct Entry: Decodable { var localizations: [String: Localization]? }
            struct Localization: Decodable { var stringUnit: Unit? }
            struct Unit: Decodable { var value: String }
            var strings: [String: Entry]
        }
        // From the source: these tests run outside the app, which holds the compiled strings.
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Localizable.xcstrings")
        let strings = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: source)).strings
        let languages = Set(strings.values.flatMap { ($0.localizations ?? [:]).keys }).subtracting(["en"])
        #expect(languages.count == 12)
        for language in languages {
            let table = strings.compactMapValues { $0.localizations?[language]?.stringUnit?.value }
            let own = try #require(AppControl.personLabels(table))
            for key in ["Allow other Macs to connect", "Delete", "Remove", "Quit Cascade?"] {
                #expect(AppControl.needsPerson(try #require(table[key]), own: own), "\(language): \(key)")
            }
            let named = String(format: try #require(table["Delete “%@”?"]), "payments")
            #expect(AppControl.needsPerson(named, own: own), "\(language): \(named)")
            for key in ["Settings", "New Tab", "Pull Requests", "Show Code", "Next session", "Output"] {
                #expect(!AppControl.needsPerson(try #require(table[key]), own: own), "\(language): \(key)")
            }
        }
    }

    @Test func aChatApprovalIsRefusedWhileVoiceActsOnItsOwn() async throws {
        let approve: JSONValue = ["command": ["type": "thread.approval.respond", "decision": "accept"]]
        let send: JSONValue = ["command": ["type": "thread.turn.start"]]
        // Yours: never refused.
        #expect(throws: Never.self) { try VoiceGuard.check("orchestration.dispatchCommand", approve) }
        let answer: JSONValue = ["command": ["type": "thread.user-input.respond", "answers": ["q-0": "Yes"]]]
        try await VoiceGuard.unattended {
            #expect(throws: ChatRPCError.self) { try VoiceGuard.check("orchestration.dispatchCommand", approve) }
            #expect(throws: ChatRPCError.self) { try VoiceGuard.check("orchestration.dispatchCommand", answer) }
            #expect(throws: Never.self) { try VoiceGuard.check("orchestration.dispatchCommand", send) }
        }
        // A moment after, the page's late answer still is; once you click, yours is not.
        #expect(throws: ChatRPCError.self) { try VoiceGuard.check("orchestration.dispatchCommand", approve) }
        VoiceGuard.personActed()
        #expect(throws: Never.self) { try VoiceGuard.check("orchestration.dispatchCommand", approve) }

        // Two at once (a task and a program): the first to end leaves the other guarded, past its
        // own settling; and your own click during one makes what follows yours. The guard is the
        // whole app's, so time is moved, never waited out: no other test sees it held.
        var now = Date()
        VoiceGuard.clock = { now }
        defer { VoiceGuard.clock = { Date() } }
        now += 2
        await VoiceGuard.unattended {
            await VoiceGuard.unattended {}
            now += 2.5
            #expect(throws: ChatRPCError.self) { try VoiceGuard.check("orchestration.dispatchCommand", approve) }
            VoiceGuard.personActed()
            #expect(throws: Never.self) { try VoiceGuard.check("orchestration.dispatchCommand", approve) }
        }
        VoiceGuard.personActed()
    }

    @Test func overlappingActorsEachHoldTheirOwnArrow() {
        let cursor = FakeCursor.shared
        #expect(!cursor.ownArrow)
        cursor.holdOwnArrow(); cursor.holdOwnArrow()
        cursor.releaseOwnArrow()
        // The first to end leaves it to the other: the person's pointer is still never moved.
        #expect(cursor.ownArrow)
        cursor.releaseOwnArrow(); cursor.releaseOwnArrow()
        #expect(!cursor.ownArrow)
    }

    @Test func onItsOwnVoiceOnlyMovesAboutNeverChangesOrEndsWork() {
        for command in [ShellCommand.nextSession, .overview, .newTab, .toggleChat, .back, .zoomIn] {
            #expect(AppViewModel.unattendedCommands.contains(command), "\(command)")
        }
        for command in [ShellCommand.runProject, .stopBuild, .closePage, .clearConversation, .compactConversation,
                        .newSession, .newProject, .saveFile, .nextModel, .checkForUpdates, .settings] {
            #expect(!AppViewModel.unattendedCommands.contains(command), "\(command)")
        }
    }

    @Test func switchingFastAnswersWhileListeningOpensTheNextConversationAtOnce() async {
        let listener = ScriptedListener(), host = Host(), store = TestDefaults.store("voice-tests")
        store.set(false, forKey: VoiceControl.liveKey)
        let voice = VoiceControl(listener: listener, defaults: store)
        voice.host = host
        voice.toggle()
        await settle { voice.status == VoiceControl.Status.listening }
        let opened = host.conversations.count
        store.set(false, forKey: VoiceControl.fastKey)
        await settle { host.conversations.count > opened && voice.status == VoiceControl.Status.listening }
        // Opened again now, in the background, not cold under the next phrase.
        #expect(host.conversations.count > opened)
        #expect(host.conversations.last == .codex)
        // Anything else changing in the defaults opens nothing.
        let after = host.conversations.count
        store.set("x", forKey: "somethingElse")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(host.conversations.count == after)
    }

    @Test func settingsSwitchListeningOnAndOffAndOtherDefaultsDoNot() async {
        let listener = ScriptedListener(), host = Host(), store = TestDefaults.store("voice-tests")
        store.set(false, forKey: VoiceControl.liveKey)
        let voice = VoiceControl(listener: listener, defaults: store)
        voice.host = host
        // Until `restore` arms it, as the app does at launch, the switch is not followed.
        store.set(true, forKey: VoiceControl.enabledKey)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!voice.enabled)
        store.set(false, forKey: VoiceControl.enabledKey)
        voice.restore()
        store.set(true, forKey: VoiceControl.enabledKey)
        await settle { voice.status == VoiceControl.Status.listening }
        #expect(voice.enabled)
        // The button's own switch writes the same default: nothing starts twice.
        let opened = host.conversations.count
        store.set("x", forKey: "somethingElse")
        try? await Task.sleep(for: .milliseconds(100))
        #expect(host.conversations.count == opened)
        store.set(false, forKey: VoiceControl.enabledKey)
        await settle { voice.status == VoiceControl.Status.off }
        #expect(!voice.enabled)
        voice.toggle()
        await settle { voice.status == VoiceControl.Status.listening }
        #expect(store.bool(forKey: VoiceControl.enabledKey))
        voice.toggle()
    }

    @Test func voiceControlIsAKeyOfItsOwnThatVoiceAndTasksNeverPress() {
        #expect(ShellCommand.voiceControl.defaultShortcut == KeyShortcut(key: "v", command: true, option: true))
        // Set in Settings → Voice, not listed under Shortcuts.
        #expect(ShellCommand.voiceControl.group == nil)
        #expect(ShellCommand.voiceControl.claimedAheadOfResponders)
        #expect(!VoiceWire.offered(.voiceControl))
        #expect(!AppViewModel.unattendedCommands.contains(.voiceControl))
        // No other command's default is the same key.
        #expect(ShellCommand.allCases.filter { $0.defaultShortcut == ShellCommand.voiceControl.defaultShortcut } == [.voiceControl])
    }

    @Test func aTerminalIsKnownByItsViewOrOneAroundIt() {
        final class TerminalSurfaceView: NSView {}
        let terminal = TerminalSurfaceView()
        let inside = NSView()
        terminal.addSubview(inside)
        #expect(AppControl.isTerminal(terminal))
        #expect(AppControl.isTerminal(inside))
        #expect(!AppControl.isTerminal(NSTextView()))
        #expect(!AppControl.isTerminal(nil))
    }

    @Test func aTerminalIsTypedIntoThroughItsShellTextFirstThenReturn() async throws {
        // A terminal takes no insertText from outside a key press: what is typed is written to it.
        final class TerminalSurfaceView: NSView {}
        let terminal = TerminalSurfaceView(), inside = NSView()
        terminal.addSubview(inside)
        var written: [String] = []
        VoiceTerminals.register(terminal) { written.append($0) }
        let writer = try #require(VoiceTerminals.writer(for: inside))
        try await VoiceTerminals.type("npm test", submit: true, with: writer)
        try await VoiceTerminals.type("", submit: true, with: writer)
        #expect(written == ["npm test", "\r", "\r"])
        // Text only: a line break would run a second command, a control key do what its key does.
        written = []
        try await VoiceTerminals.type("yes\nrm -rf build\u{1b}[A\u{03}", submit: false, with: writer)
        #expect(written == ["yes rm -rf build[A"])
        #expect(VoiceTerminals.writer(for: NSView()) == nil)
    }

    @Test func switchingOffStopsEveryTask() async {
        let (voice, _) = await listening()
        voice.applyTasks([watch])
        #expect(!voice.tasks.isEmpty)
        voice.setEnabled(false)
        #expect(voice.tasks.isEmpty)
        // Nothing opens while it is off.
        voice.applyTasks([watch])
        #expect(voice.tasks.isEmpty)
    }
}

/// A row's right-click menu, read without opening it and chosen from in the open menu, as the sidebar's sessions are.
@MainActor @Suite struct VoiceMenuTests {
    final class Picks: NSObject, NSMenuDelegate {
        var picked: [String] = []
        var opened = 0
        func menuWillOpen(_ menu: NSMenu) { opened += 1 }
        @objc func rename(_ sender: NSMenuItem) { picked.append("rename") }
        @objc func fork(_ sender: NSMenuItem) { picked.append("fork") }
        @objc func reveal(_ sender: NSMenuItem) { picked.append("reveal") }
    }
    /// A list whose rows give a menu for a right click, as `SidebarOutlineView` does.
    final class List: NSTableView, NSTableViewDataSource, NSTableViewDelegate {
        var names: [String] = []
        var make: ((Int) -> NSMenu?)?
        var asked: [Int] = []
        func numberOfRows(in tableView: NSTableView) -> Int { names.count }
        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let cell = NSTableCellView()
            let text = NSTextField(labelWithString: names[row])
            cell.addSubview(text); cell.textField = text
            text.frame = NSRect(x: 4, y: 2, width: 200, height: 18)
            return cell
        }
        override func menu(for event: NSEvent) -> NSMenu? {
            let row = row(at: convert(event.locationInWindow, from: nil))
            asked.append(row)
            return row >= 0 ? make?(row) : nil
        }
    }

    private func window(_ names: [String], picks: Picks) -> (NSWindow, List) {
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Menus \(UUID().uuidString.prefix(6))"
        let list = List(frame: NSRect(x: 0, y: 0, width: 320, height: 200))
        list.addTableColumn(NSTableColumn(identifier: .init("name")))
        list.headerView = nil
        list.names = names
        list.dataSource = list; list.delegate = list
        list.make = { row in
            let menu = NSMenu()
            menu.delegate = picks
            for (title, action) in [("Rename…", #selector(Picks.rename(_:))), ("Fork", #selector(Picks.fork(_:)))] {
                let item = NSMenuItem(title: title, action: action, keyEquivalent: ""); item.target = picks; menu.addItem(item)
            }
            // Nothing does it: not offered.
            menu.addItem(NSMenuItem(title: "Reattach", action: nil, keyEquivalent: ""))
            menu.addItem(.separator())
            let more = NSMenuItem(title: "More", action: nil, keyEquivalent: ""), sub = NSMenu()
            let reveal = NSMenuItem(title: "Reveal in Finder", action: #selector(Picks.reveal(_:)), keyEquivalent: ""); reveal.target = picks
            sub.addItem(reveal); more.submenu = sub; menu.addItem(more)
            return row == 0 ? menu : nil
        }
        let scroll = NSScrollView(frame: list.frame)
        scroll.documentView = list
        window.contentView = scroll
        list.reloadData()
        window.moveAside(); window.orderFront(nil)
        window.layoutIfNeeded(); list.layoutSubtreeIfNeeded()
        return (window, list)
    }

    /// The glass menu's Run and Stop start and end a build: a task or `cascade-control` may not press them.
    @Test func theGlassMenusRunIsKnownAsABuildsButton() async throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "Build buttons"
        window.contentView = NSStackView(views: [("Run Tidepool", "run"), ("End the build", "stop"), ("Changes", "changes")].map { title, id in
            let button = PressButton(title) {}
            button.describe(title, identifier: "session-quick-\(id)")
            return button
        })
        window.moveAside(); window.orderFront(nil)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()
        let control = AppControl()
        let buttons = await control.look().filter { $0.window == window.title && $0.kind == "button" }
        #expect(buttons.filter { control.runsBuild($0.id) }.map(\.label) == ["Run Tidepool", "End the build"])
        #expect(buttons.contains { $0.label == "Changes" })
    }

    @Test func aRowsMenuIsReadUnopenedAndItsItemPickedInTheOpenMenu() async throws {
        let picks = Picks()
        let (window, list) = window(["payments", "billing"], picks: picks)
        defer { window.orderOut(nil) }
        let control = AppControl()
        let elements = await control.look()
        let payments = try #require(elements.first { $0.kind == "row" && $0.label.contains("payments") && $0.window == window.title })
        #expect(payments.menu == ["Rename…", "Fork", "More › Reveal in Finder"])
        // A row whose list gives no menu has none.
        let billing = try #require(elements.first { $0.kind == "row" && $0.label.contains("billing") && $0.window == window.title })
        #expect(billing.menu == nil)
        // Asked for the row it was made for, by where that row is.
        #expect(list.asked.contains(0))

        // Reading the menus opened none.
        #expect(picks.opened == 0)
        // Chosen as seen: the menu opens, and its item is picked in it.
        var began = Date(), opens = 0
        while true {
            began = Date()
            opens += 1
            // The other tests go on in an open menu's loop, and a window one of them opens closes it: opened again.
            do { try await control.choose("rename", inMenuOf: payments.id); break } catch AppControl.Failure.menuClosed where opens < 5 {
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        #expect(picks.opened == opens)
        #expect(Date().timeIntervalSince(began) >= VoiceMenuPick.shown)
        #expect(picks.picked == ["rename"])
        // A submenu's item is chosen without opening the menu.
        try await control.choose("Reveal in Finder", inMenuOf: payments.id)
        #expect(picks.opened == opens)
        #expect(picks.picked == ["rename", "reveal"])
        // Opened alone, it is left to the person, and a phrase begun closes it with nothing chosen:
        // the microphone's queue counts the onset, which no main-actor code could while it is open.
        // Closed before that by another test's window, it is opened again, once that phrase is past.
        var stayed: TimeInterval = 0, alone = 0
        repeat {
            if alone > 0 { try await Task.sleep(for: .milliseconds(600)) }
            alone += 1
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { VoiceOnsets.began() }
            let opened = Date()
            try await control.choose("", inMenuOf: payments.id)
            stayed = Date().timeIntervalSince(opened)
        } while stayed < 0.4 && alone < 5
        #expect(picks.opened == opens + alone)
        #expect(stayed >= 0.4 && stayed < 5, "\(stayed)")
        #expect(picks.picked == ["rename", "reveal"])
        await #expect(throws: AppControl.Failure.self) { try await control.choose("Reattach", inMenuOf: payments.id) }
        await #expect(throws: AppControl.Failure.self) { try await control.choose("Fork", inMenuOf: billing.id) }
        #expect(picks.picked == ["rename", "reveal"])
    }

    @Test func rowsThatShareAMenuAreOneLineAndTheReplyChoosesFromIt() throws {
        let rows = [UIElement(id: "e1", kind: "row", label: "a", value: nil, window: nil, menu: ["Rename…", "Fork"]),
                    UIElement(id: "e2", kind: "row", label: "b", value: nil, window: nil, menu: ["Rename…", "Reattach"]),
                    UIElement(id: "e3", kind: "row", label: "c", value: nil, window: nil, menu: ["Rename…", "Fork"]),
                    UIElement(id: "e4", kind: "button", label: "d", value: nil, window: nil)]
        #expect(VoiceWire.menus(rows) == [.init(id: "e1 e3", name: "Rename… | Fork"), .init(id: "e2", name: "Rename… | Reattach")])
        let data = Data(#"{"for_app":true,"understood":"rename","actions":[{"action":"menu","target":"e1","text":"Rename…"},{"action":"menu","target":"e1","text":""},{"action":"menu","target":"","text":"Fork"}]}"#.utf8)
        let intent = VoiceWire.intent(try JSONDecoder().decode(VoiceWire.Reply.self, from: data))
        // No item opens the menu for the person; no element is nothing.
        #expect(intent.commands == [.menu("e1", item: "Rename…"), .menu("e1", item: "")])
    }
}


@Suite struct VoiceDictationTests {
    @Test func dictationIsReadOffTheReplyAndTheRequestSaysWhetherTheFocusTakesIt() throws {
        let json = #"{"for_app":true,"more":false,"actions":[{"action":"dictate","target":"","text":"fix the login bug","submit":false},{"action":"dictate","target":"","text":"  ","submit":false}],"understood":""}"#
        let intent = VoiceWire.intent(try JSONDecoder().decode(VoiceWire.Reply.self, from: Data(json.utf8)))
        #expect(intent.commands == [.dictate("fix the login bug")])
        var targets = VoiceTargets()
        targets.dictation = true
        let request = try JSONSerialization.jsonObject(with: JSONEncoder().encode(VoiceWire.request(cli: .codex, heard: [], targets: targets))) as! [String: Any]
        #expect(request["dictation"] as? Bool == true)
    }

    @MainActor @Test func aPieceRunsOnWithASpaceOnlyWhereWordsWouldNeedOne() {
        #expect(VoiceDictation.spaced("world", after: nil) == "world")
        #expect(VoiceDictation.spaced("world", after: "o") == " world")
        #expect(VoiceDictation.spaced("world", after: " ") == "world")
        #expect(VoiceDictation.spaced(", then", after: "o") == ", then")
        #expect(VoiceDictation.spaced("then", after: ".") == " then")
        #expect(VoiceDictation.spaced("then", after: "(") == "then")
        #expect(VoiceDictation.spaced("修复登录", after: "好") == "修复登录")
        #expect(VoiceDictation.spaced("login", after: "的") == "login")
        #expect(VoiceDictation.spaced("(maybe)", after: "o") == " (maybe)")
        #expect(VoiceDictation.spaced("@alice", after: "g") == " @alice")
        #expect(VoiceDictation.spaced("-v", after: "s") == " -v")
    }
}
