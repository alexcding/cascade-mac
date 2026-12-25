import AppKit
import AVFoundation
import Foundation
import SwiftUI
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
    var followUps: [Bool] = []
    func perform(voice command: VoiceCommand, unattended: Bool, followUp: Bool) async -> String? {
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
    /// What each turn said it finishes, a phrase that broke off before it.
    var continued: [String?] = []
    var wakeAnswer: (String) -> VoiceIntent = { _ in VoiceIntent(forApp: true, commands: [], understood: "") }
    var prepared = 0
    var runs: [VoiceRun] = []
    func understand(_ heard: [String], audio: URL?, step: String?, wake: String?, targets: VoiceTargets, agent: VoiceAgent, model: String?) async throws -> VoiceIntent {
        toldTasks.append(targets.tasks)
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
        let name = "voice-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }
    /// Five seconds at most: the whole suite running at once slows the main thread.
    private func settle(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<1000 where !condition() { try? await Task.sleep(nanoseconds: 5_000_000) }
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
        voice.host = host
        voice.setEnabled(true)
        await settle { voice.status == .listening }

        host.answer = { _ in VoiceIntent(forApp: false, commands: [], understood: "talking to someone") }
        listener.say(.heard(["what a lovely day"]))
        await settle { host.asked.count == 1 && voice.status == .listening }
        #expect(voice.miss == nil)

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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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

    /// An answer given early has no words yet: they are filled in when the turn ends.
    @Test func thePhraseOnTheCardIsFilledInWhenItsWordsCome() async {
        let listener = ScriptedListener(), host = Host()
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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

    @Test func onlyAClickOffTheMicrophoneAndItsCardIsOutside() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let region = VoiceCardRegion.RegionView(frame: NSRect(x: 10, y: 10, width: 50, height: 40))
        window.contentView?.addSubview(region)
        #expect(VoiceCardRegion.holds(NSPoint(x: 20, y: 20), in: window))
        #expect(!VoiceCardRegion.holds(NSPoint(x: 120, y: 20), in: window))
        region.removeFromSuperview()
        #expect(!VoiceCardRegion.holds(NSPoint(x: 20, y: 20), in: window))
    }

    /// The button as the sidebar has it, clicked by events of the app's own.
    @Test(.timeLimit(.minutes(1))) func aClickOnlySwitchesItAndARightClickOpensTheCard() async throws {
        let listener = ScriptedListener(), host = Host()
        let voice = VoiceControl(listener: listener, defaults: defaults())
        voice.host = host
        _ = NSApplication.shared
        let card = VoiceCardState()
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 250, height: 520), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: VStack(spacing: 0) {
            List(0..<14, id: \.self) { Text("session \($0)") }.listStyle(.sidebar)
            HStack(spacing: 0) { Spacer(); VoiceFooterButton(voice: voice, card: card) }
        }.voiceCard(voice, card))
        window.showAside()
        defer { card.close(); window.close() }
        try await Task.sleep(for: .milliseconds(300))
        func event(_ type: NSEvent.EventType, _ point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        func click(_ type: NSEvent.EventType, _ point: NSPoint) async throws {
            // The release is queued first: a control tracks the mouse until it comes.
            let release: NSEvent.EventType = type == .leftMouseDown ? .leftMouseUp : .rightMouseUp
            NSApp.postEvent(try event(release, point), atStart: false)
            NSApp.postEvent(try event(type, point), atStart: true)
            // The unit tests run no app, so nothing else takes events from the queue. On a busy machine it can say it
            // is empty with the release still to come, which would leave the button held: looked at again until that
            // is seen, the other tests let run in between.
            var released = false
            for _ in 0..<100 where !released {
                while let next = NSApp.nextEvent(matching: .any, until: Date(timeIntervalSinceNow: 0.05), inMode: .default, dequeue: true) {
                    NSApp.sendEvent(next)
                    if next.type == release, next.windowNumber == window.windowNumber { released = true }
                }
                if !released { try await Task.sleep(for: .milliseconds(50)) }
            }
            #expect(released, "The click was never delivered")
            try await Task.sleep(for: .milliseconds(500))
        }
        let microphone = NSPoint(x: 228, y: 21), list = NSPoint(x: 100, y: 480)

        try await click(.leftMouseDown, microphone)
        await settle { voice.status == .listening }
        #expect(voice.status == .listening)
        #expect(!card.shown)

        try await click(.rightMouseDown, microphone)
        #expect(card.shown)
        #expect(voice.enabled)
        // Its Stops are the person's: voice and `cascade-control` are never offered them.
        voice.applyTasks([VoiceTaskChange(op: "open", title: "answer with yes", wake: ["agent_finished"])])
        try await Task.sleep(for: .milliseconds(200))
        let offered = await AppControl().look().map(\.label)
        #expect(offered.contains { $0.contains("Voice Control") } && !offered.contains("Stop"), "\(offered)")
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

        try await click(.rightMouseDown, microphone)
        #expect(card.shown)
        try await click(.rightMouseDown, microphone)
        #expect(!card.shown)
    }

    @Test func aRightClickOpensTheCardAndAnotherClosesIt() {
        let card = VoiceCardState()
        card.toggle()
        #expect(card.shown)
        card.toggle()
        #expect(!card.shown)
    }

    @Test func phrasesAreReadInTheOrderSaid() async {
        let listener = ScriptedListener(), host = Host()
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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

    @Test func aRequestGoesOnStepByStepOnWhatItsActionsOpen() async throws {
        let listener = ScriptedListener(), host = Host()
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let voice = VoiceControl(listener: listener, defaults: defaults())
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
        let name = "voice-task-tests-\(UUID().uuidString)"
        let voice = VoiceControl(listener: ScriptedListener(), defaults: UserDefaults(suiteName: name)!)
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
        let voice = VoiceControl(listener: listener, defaults: UserDefaults(suiteName: "voice-task-\(UUID().uuidString)")!)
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
        let voice = VoiceControl(listener: listener, defaults: UserDefaults(suiteName: "voice-task-\(UUID().uuidString)")!)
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
        // A new tab's cards, which are read with what each is for.
        for tool in WorkspaceTool.allCases {
            #expect(!AppControl.needsPerson("\(tool.title), \(tool.detail)"), "\(tool)")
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
            for key in ["Settings", "New Tab", "Pull Requests", "Show Code", "Next session"] + WorkspaceTool.allCases.map(\.detail) + ["Open an address"] {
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
        let name = "voice-tests-\(UUID().uuidString)"
        let listener = ScriptedListener(), host = Host(), store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name) }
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
        let name = "voice-tests-\(UUID().uuidString)"
        let listener = ScriptedListener(), host = Host(), store = UserDefaults(suiteName: name)!
        defer { store.removePersistentDomain(forName: name) }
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
        final class GhosttySurfaceView: NSView {}
        let terminal = GhosttySurfaceView()
        let inside = NSView()
        terminal.addSubview(inside)
        #expect(AppControl.isTerminal(terminal))
        #expect(AppControl.isTerminal(inside))
        #expect(!AppControl.isTerminal(NSTextView()))
        #expect(!AppControl.isTerminal(nil))
    }

    @Test func aTerminalIsTypedIntoThroughItsShellTextFirstThenReturn() async throws {
        // A terminal takes no insertText from outside a key press: what is typed is written to it.
        final class GhosttySurfaceView: NSView {}
        let terminal = GhosttySurfaceView(), inside = NSView()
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
        let began = Date()
        try await control.choose("rename", inMenuOf: payments.id)
        #expect(picks.opened == 1)
        #expect(Date().timeIntervalSince(began) >= VoiceMenuPick.shown)
        #expect(picks.picked == ["rename"])
        // A submenu's item is chosen without opening the menu.
        try await control.choose("Reveal in Finder", inMenuOf: payments.id)
        #expect(picks.opened == 1)
        #expect(picks.picked == ["rename", "reveal"])
        // Opened alone, it is left to the person, and a phrase begun closes it with nothing chosen:
        // the microphone's queue counts the onset, which no main-actor code could while it is open.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { VoiceOnsets.began() }
        let opened = Date()
        try await control.choose("", inMenuOf: payments.id)
        #expect(picks.opened == 2)
        #expect(Date().timeIntervalSince(opened) >= 0.4)
        #expect(Date().timeIntervalSince(opened) < 5)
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
