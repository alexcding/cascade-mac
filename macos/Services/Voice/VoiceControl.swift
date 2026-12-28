import AppKit
import Observation

/// What voice control asks of the app: what can be done now, the model's reading of a phrase, and
/// doing what it read.
@MainActor protocol VoiceHosting: AnyObject {
    func voiceCall(_ request: CallRequest) async throws -> String
    /// Peek while queueing. Only offer the field once this turn is executing.
    func liveDictationFocus(offer: Bool) async -> VoiceDictation.Focus?
    func voiceTargets(_ look: VoiceLook) async -> VoiceTargets
    /// Does it; nil when done, or why it could not be. `unattended`: nobody asked for it just then
    /// (a woken task), so what only a person may do is refused. `followUp`: a step after a phrase's
    /// first, on what its own actions opened, so no one has seen it yet: a dialog's button that
    /// removes or deletes then waits for the person's next phrase.
    func perform(voice command: VoiceCommand, unattended: Bool, followUp: Bool) async -> String?
    /// Opens the conversation with `agent` that every phrase goes to while listening; nil ends it.
    func voiceConversation(_ agent: VoiceAgent?, model: String?) async throws
    /// `audio`: the phrase's recording, sent in place of the words when the model hears it.
    /// `step`: for a step after the first, what the steps before did.
    /// `wake`: what woke the open tasks, when no one spoke; asked in the tasks' own conversation.
    func understand(_ heard: [String], audio: URL?, step: String?, wake: String?, targets: VoiceTargets, agent: VoiceAgent, model: String?) async throws -> VoiceIntent
    /// Opens the tasks' own conversation in the background, when the first task is opened.
    func prepareTasks(agent: VoiceAgent, model: String?) async
    /// Each session's Run as it stands: what a task waiting on a Run's end watches.
    func voiceRuns() -> [VoiceRun]
}

/// Voice control: on or off, by the button beside Settings. While it is on the microphone is
/// listened to all the time, on this Mac, and each phrase heard goes to the person's chosen CLI —
/// one conversation kept open while listening — which picks what to do from what the app offers.
/// Nothing is kept.
@MainActor @Observable final class VoiceControl {
    enum Status: Equatable {
        case off, starting, listening, speaking, thinking
        case failed(String)
    }

    private(set) var status: Status = .off
    let call: CodexCall
    let desktop = VoiceDesktop()
    private(set) var liveControl = false
    static let liveKey = "voiceControlLiveByDefault"
    var prefersLive: Bool { defaults.object(forKey: Self.liveKey) as? Bool ?? true }
    @ObservationIgnored private let microphonePermission: @MainActor () async -> Bool
    /// Show the card on each blocked attempt, including a retry after dismissal.
    private(set) var permissionHelp = 0

    private func requestMicrophone() async -> Bool {
        let granted = await microphonePermission()
        if !granted, !Task.isCancelled { permissionHelp += 1 }
        return granted
    }
    @ObservationIgnored private let startSharing: @MainActor (VoiceDesktop) -> Void
    let speaker = CodexCall(speaker: true)
    static let speakerKey = "voiceControlSpeakReplies"
    var speaksReplies: Bool { defaults.object(forKey: Self.speakerKey) as? Bool ?? true }

    func speakPointer(_ text: String) {
        // The speaker can only run alongside a live, echo-cancelled listener. It must
        // never turn the microphone on or let a spoken reply trigger another command.
        guard followsSwitch, listens, speaksReplies, !call.active, let host else { return }
        guard VoiceEcho.cancelled.withLock({ $0 }) else {
            note("Pointer reply kept silent because echo cancellation is unavailable")
            return
        }
        speaker.speak(text, using: host)
    }

    func startCall() {
        guard !enabled, let host else { return }
        call.start(using: host, after: lifecycle, ended: { [weak self] in self?.sayFailedCall() }, permission: requestMicrophone)
    }

    /// Why a call did not start or ended by itself, under the pointer: the sidebar may be hidden.
    private func sayFailedCall() {
        if case .failed(let reason) = call.state { Self.reply(reason) }
    }

    /// A live microphone is always started by hand. It owns both audio directions
    /// until hangup, with no phrase recorder or separate pointer speaker.
    func startLiveControl() {
        guard let host, !call.active, tasks.isEmpty, pending == 0 else { return }
        if enabled { setEnabled(false) }
        speaker.end()
        liveControl = true
        listeningID = UUID()
        status = .listening
        tally = Tally()
        exchanges = []
        watch?.start { [weak self] escape in self?.userActed(escape: escape) }
        call.start(using: host, after: lifecycle, control: { [weak self] request in
            guard let self, liveControl else { return }
            tally.phrases += 1
            queue([request.phrase], audio: nil, ended: Date(), run: run, live: request)
        }, connected: { [weak self] in
            guard let self, liveControl else { return }
            startLivePlanner()
            if defaults.object(forKey: VoicePictures.key) as? Bool ?? true { startSharing(desktop) }
        }, ended: { [weak self] in
            guard let self else { return }
            desktop.stop()
            liveControl = false
            setEnabled(false)
            sayFailedCall()
        }, stopSharing: { [weak self] in self?.desktop.stop() }, permission: requestMicrophone)
    }

    /// The live call owns the microphone. Only planned actions wait for the
    /// planner to start, leaving conversation and direct shortcuts responsive.
    private func startLivePlanner() {
        let previous = lifecycle
        lifecycle = Task { [weak self, weak host, run, agent, model] in
            await previous?.value
            guard self?.run == run, self?.liveControl == true else { return }
            do {
                try await host?.voiceConversation(agent, model: model)
            } catch {
                guard self?.run == run else { return }
                // A planned request can still open the conversation on demand.
                self?.note("The live action planner could not be prepared.")
            }
        }
    }
    /// What voice control did lately, newest last: what the microphone heard, what the model made
    /// of it, what was done and what failed. Kept in memory only, the last hundred lines.
    struct Entry: Identifiable, Equatable {
        let id: Int
        let time: Date
        let text: String
    }
    private(set) var journal: [Entry] = []
    @ObservationIgnored private var entries = 0
    func note(_ text: String) {
        entries += 1
        journal.append(Entry(id: entries, time: Date(), text: text))
        if journal.count > 100 { journal.removeFirst(journal.count - 100) }
    }
    /// A phrase said to the app and what came of it, as the microphone's card shows it. What was
    /// dictated is the person's text: only that it was is kept.
    struct Exchange: Identifiable, Equatable {
        enum State: Equatable { case doing, done, failed, nothing }
        let id: Int
        var heard: String
        var result: String
        var state: State
        /// Written where the person was typing. Shown only while it is the last: a run of them says nothing.
        var dictated = false
        /// A late transcript can add the question, but must leave the actual answer intact.
        var answered = false
        /// The words heard; until the model has written them, what it took them to mean.
        var title: String { heard.isEmpty ? (result.isEmpty ? "…" : result) : "“\(heard)”" }
        var detail: String { heard.isEmpty ? "" : result }
    }
    /// The last three, newest last.
    private(set) var exchanges: [Exchange] = []
    @ObservationIgnored private var exchanged = 0
    /// A phrase answered early has no words yet: it is kept without them, for `heardLate` to fill in.
    private func exchange(_ heard: String, _ result: String, _ state: Exchange.State, dictated: Bool = false) {
        exchanged += 1
        exchanges.removeAll(where: \.dictated)
        exchanges.append(Exchange(id: exchanged, heard: heard, result: result, state: state, dictated: dictated))
        if exchanges.count > 3 { exchanges.removeFirst(exchanges.count - 3) }
    }
    /// How the phrase being done ended; one that failed says why.
    private func endExchange(_ state: Exchange.State, _ reason: String? = nil) {
        guard let last = exchanges.indices.last, exchanges[last].state == .doing else { return }
        exchanges[last].state = state
        if let reason { exchanges[last].result = reason }
    }
    /// The log as text, a line an entry with its time to the millisecond.
    var journalText: String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "HH:mm:ss.SSS"
        return journal.map { "\(format.string(from: $0.time))  \($0.text)" }.joined(separator: "\n")
    }
    /// What listening has cost and how it went since it was switched on.
    struct Tally: Equatable {
        var since = Date()
        var phrases = 0
        var noise = 0
        var answered = 0
        var acted = 0
        var failed = 0
        var tokens = VoiceUsage()
        var last: VoiceUsage?
        var lastSeconds: Double?
        var totalSeconds = 0.0
        /// From the end of the voice to the first action done, Skydive's measure of speed: the last
        /// request's, and all of them together.
        var lastToAction: Double?
        var toActionTotal = 0.0
        var toActionCount = 0
        var totalTokens: Int { tokens.input + tokens.output }
        /// Tokens an hour at this rate. The first ten minutes count as ten, or one phrase just after
        /// switching on would read as dozens an hour.
        func perHour(now: Date = Date()) -> Double {
            Double(totalTokens) / max(now.timeIntervalSince(since) / 3600, 1.0 / 6)
        }
    }
    private(set) var tally = Tally()
    /// How loud the microphone is, 0 to 1, while listening: the button's meter.
    private(set) var level: Float = 0
    /// How the last phrase ended, shown at the button for a moment.
    enum Outcome: Equatable { case acted, nothing }
    private(set) var outcome: Outcome?
    @ObservationIgnored private var outcomeTimer: Task<Void, Never>?
    /// The model each CLI is asked on; empty for its default (Claude's fast one, Codex's own).
    var claudeModel: String { didSet { modelChanged(.claude, claudeModel, oldValue) } }
    var codexModel: String { didSet { modelChanged(.codex, codexModel, oldValue) } }
    var model: String? {
        if sendsVoice { return Self.hearingModel }
        let model = (agent == .claude ? claudeModel : codexModel).trimmingCharacters(in: .whitespaces)
        return model.isEmpty ? nil : model
    }
    /// Whether each phrase's recording goes to the model itself rather than macOS's recogniser.
    /// Only Codex's GPT-6.3 Astra hears audio; Claude takes words.
    var hearsVoice: Bool { didSet { guard hearsVoice != oldValue else { return }; if enabled, !isFailed { restart() } } }
    var sendsVoice: Bool { hearsVoice && agent == .codex }
    static let hearingModel = "gpt-6.3-astra"
    static func modelKey(_ agent: VoiceAgent) -> String { "voiceControlModel.\(agent.rawValue)" }
    /// The last phrase acted on, and what the model took it to mean, for the button's tooltip.
    private(set) var lastCommand: String?
    /// The last phrase said to the app that nothing could be done for. What was heard and what to say
    /// instead are shown under the AI's pointer (`FakeCursor.say`), never in a popover.
    private(set) var miss: VoiceMiss?
    /// The CLI that reads what is said.
    var agent: VoiceAgent {
        didSet {
            guard agent != oldValue else { return }
            // Listening: the conversation moves to the new one.
            if enabled, !isFailed { restart() }
        }
    }
    /// Requests that go on, opened by the model and woken by what the app sees happen.
    let tasks = VoiceTasks()
    @ObservationIgnored weak var host: (any VoiceHosting)?
    @ObservationIgnored private let listener: any VoiceListening
    @ObservationIgnored private let defaults: UserDefaults
    /// Each start has a number, so what an earlier one reports late is not taken for this one's.
    @ObservationIgnored private var run = 0
    @ObservationIgnored private(set) var listeningID = UUID()
    /// Phrases are read one at a time, in the order said: each waits for the one before.
    @ObservationIgnored private var readings: [Task<Void, Never>] = []
    private var pending: Int { readings.count }

    private func cancelReadings() {
        // Waiting for another unstructured task does not propagate cancellation.
        // Cancel the action currently at the pointer as well as every queued turn.
        for reading in readings { reading.cancel() }
        readings.removeAll()
    }
    /// Only the phrase recorder is resumable. Live calls exist in memory only.
    static let enabledKey = "voiceControlEnabled"
    static let footerIdentifier = "voice-control-microphone"
    static let settingsIdentifier = "settings-voice-control"
    /// Whether Astra is asked on Codex's fast service tier: about half a second sooner a phrase, for
    /// more of the ChatGPT plan's allowance. On unless switched off in Settings.
    static let fastKey = "voiceControlFast"
    static var fast: Bool { UserDefaults.standard.object(forKey: fastKey) as? Bool ?? true }

    init(listener: any VoiceListening = VoiceListeners.native(), defaults: UserDefaults = .standard, call: CodexCall = CodexCall(), watch: UserInputWatch? = UserInputWatch(),
         microphonePermission: @escaping @MainActor () async -> Bool = CodexCall.microphonePermission,
         startSharing: @escaping @MainActor (VoiceDesktop) -> Void = { $0.start() }) {
        self.call = call
        self.watch = watch
        self.microphonePermission = microphonePermission
        self.startSharing = startSharing
        self.listener = listener
        self.defaults = defaults
        // Voice control needs Codex with GPT-6.3 Astra, which hears the recording itself.
        agent = .codex
        claudeModel = defaults.string(forKey: Self.modelKey(.claude)) ?? ""
        codexModel = defaults.string(forKey: Self.modelKey(.codex)) ?? ""
        hearsVoice = true
        // Settings writes the choices to the defaults; this follows them.
        observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let claude = self.defaults.string(forKey: Self.modelKey(.claude)) ?? ""
                if claude != self.claudeModel { self.claudeModel = claude }
                let codex = self.defaults.string(forKey: Self.modelKey(.codex)) ?? ""
                if codex != self.codexModel { self.codexModel = codex }
                // Switched in Settings: listening follows, once `restore` has armed it (the app's
                // own voice control, never a copy a test or another model made).
                if !self.speaksReplies { self.speaker.end() }
                if !VoicePictures.allowed { self.desktop.stop() }
                let on = self.defaults.bool(forKey: Self.enabledKey)
                if self.followsSwitch, !self.liveControl, !self.prefersLive, on != self.enabledChosen { self.setEnabled(on) }
                // A conversation is opened on one tier: the next is opened, and warmed, in the
                // background now, rather than cold under the next phrase.
                let fast = self.defaults.object(forKey: Self.fastKey) as? Bool ?? true
                if fast != self.fastChosen {
                    self.fastChosen = fast
                    if self.enabled, !self.isFailed { self.restart() }
                }
            }
        }
        fastChosen = defaults.object(forKey: Self.fastKey) as? Bool ?? true
        // As it was left: at launch `restore` starts it, so a change of another default never does.
        enabledChosen = defaults.bool(forKey: Self.enabledKey)
    }
    @ObservationIgnored private var observer: NSObjectProtocol?
    @ObservationIgnored private var fastChosen = true
    /// The last on or off chosen, by the button, the shortcut or Settings: noted before the default is
    /// written, so the write's own notice changes nothing.
    @ObservationIgnored private var enabledChosen = false
    /// Whether Settings' switch starts and stops listening: set by `restore`, at the app's launch.
    @ObservationIgnored private var followsSwitch = false
    /// Whether the microphone button shows while voice control is off (Settings). On, it always shows.
    static let buttonKey = "voiceControlButton"

    private func modelChanged(_ owner: VoiceAgent, _ value: String, _ old: String) {
        guard value != old else { return }
        defaults.set(value, forKey: Self.modelKey(owner))
        // The conversation listening now moves to the new model.
        if owner == agent, enabled, !isFailed { restart() }
    }

    /// Whether it is switched on: listening, about to, or stopped by a failure it still shows.
    var enabled: Bool { status != .off }
    /// On and not stopped by a failure: a phrase said now is read.
    var listens: Bool { enabled && !isFailed }

    /// A live call requires a deliberate switch on. Only the phrase listener
    /// resumes at launch when the person has chosen that mode.
    func restore() {
        if prefersLive, !enabled, enabledChosen {
            enabledChosen = false
            defaults.set(false, forKey: Self.enabledKey)
        }
        followsSwitch = true
        if !prefersLive, defaults.bool(forKey: Self.enabledKey) { setEnabled(true) }
    }

    func switchListening(_ value: Bool) {
        if value, prefersLive {
            if call.active, !liveControl { call.end() }
            startLiveControl()
        } else {
            setEnabled(value)
        }
    }

    /// The microphone button and the shortcut use the same mode as Settings.
    func toggle() {
        if call.active { call.end(); return }
        saysFailedStart = !enabled
        switchListening(!enabled)
    }
    /// Switched on by hand: a start that fails says why under the pointer, as the button may be out of
    /// sight in a hidden sidebar. One left on that fails at launch only shows at the button.
    @ObservationIgnored private var saysFailedStart = false

    func setEnabled(_ value: Bool) {
        if liveControl, !value { call.end(); return }
        if value { call.end() }
        enabledChosen = value
        defaults.set(value, forKey: Self.enabledKey)
        // Already listening, or about to: there is nothing to start again.
        if value, status != .off, !isFailed { return }
        guard value else {
            speaker.end()
            recent.removeAll()
            brokeOff = nil
            listeningID = UUID()
            run += 1
            endExchange(.nothing)
            status = .off
            miss = nil
            level = 0
            outcome = nil
            cancelReadings()
            // Tasks go with listening.
            if !tasks.isEmpty { note("Tasks stopped with listening") }
            tasks.stopAll()
            gathered = []
            waking?.cancel(); waking = nil
            ticker?.cancel(); ticker = nil
            runs = [:]
            AppControl.release()
            watch?.stop()
            let previous = lifecycle
            lifecycle = Task { [listener, weak host] in
                await previous?.value
                await listener.stop()
                try? await host?.voiceConversation(nil, model: nil)
            }
            return
        }
        tally = Tally()
        // Your own clicks and keys take over from the agent, as Skydive's do.
        watch?.start { [weak self] escape in self?.userActed(escape: escape) }
        restart()
    }

    // MARK: Sharing control

    /// When you last clicked, typed or scrolled in the app yourself.
    @ObservationIgnored private var lastUserInput = Date.distantPast
    @ObservationIgnored private let watch: UserInputWatch?
    /// How long your hands must have been still before the agent clicks or types.
    static let quiet: TimeInterval = 0.5

    /// You clicked, typed or scrolled in the app (Escape among keys): what the agent is doing stops
    /// before its next action.
    func userActed(escape: Bool = false) {
        lastUserInput = Date()
        if escape, pending > 0 { note("Escape: stopping") }
    }

    /// Whether you have acted since `since`: the request then stops, as you took over.
    private func tookOver(since: Date) -> Bool { lastUserInput > since }

    /// Waits until your hands have been still a moment, at most two seconds.
    private func waitForQuiet() async {
        for _ in 0..<40 where Date().timeIntervalSince(lastUserInput) < Self.quiet {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The last switch on or off, which the next waits for: one switched off and straight back on
    /// never ends the conversation the second just opened, nor starts the microphone the first stops.
    @ObservationIgnored private var lifecycle: Task<Void, Never>?

    private func restart() {
        guard !liveControl else { return }
        speaker.end()
        run += 1
        listeningID = UUID()
        endExchange(.nothing)
        // What belonged to the run before: its phrase, its wakes and its loops, which end on seeing
        // the new run and would leave these set. The tasks stay, and their loop starts again.
        cancelReadings()
        gathered = []
        waking?.cancel(); waking = nil
        ticker?.cancel(); ticker = nil
        runs = [:]
        brokeOff = nil
        let run = run, agent = agent, model = model, recording = sendsVoice
        status = .starting
        let previous = lifecycle
        lifecycle = Task { [weak self, listener] in
            await previous?.value
            // One that failed, or was switched off a moment ago, is stopped before it starts again.
            await listener.stop()
            do {
                // The conversation first: a phrase heard before it is open would wait for it anyway.
                do { try await self?.host?.voiceConversation(agent, model: model) } catch { throw VoiceUnavailable(reason: Self.reason(error, agent: agent)) }
                try await listener.start(recording: recording) { event in
                    Task { @MainActor in self?.receive(event, run: run) }
                }
                guard let self, self.run == run else {
                    // Switched off while it started: what started is stopped. A later start stops it itself.
                    if self?.status == .off { await listener.stop() }
                    return
                }
                status = .listening
                saysFailedStart = false
                tick()
                note("Listening, understood by \(agent.title)\(model.map { " (\($0))" } ?? "")\(recording ? ", hearing your voice itself" : "")")
            } catch {
                guard let self, self.run == run else { return }
                note("Could not start: \(error.localizedDescription)")
                voiceLog.error("voice: start failed \(error.localizedDescription, privacy: .public)")
                status = .failed(error.localizedDescription)
                if error as? VoiceUnavailable == .microphone { permissionHelp += 1 }
                if saysFailedStart { Self.reply(error.localizedDescription) }
                saysFailedStart = false
                await listener.stop()
            }
        }
    }

    private static func reason(_ error: Error, agent: VoiceAgent) -> String {
        let message = error.localizedDescription
        return message.contains(agent.title) ? message : String(localized: "\(agent.title): \(message)")
    }

    private func show(_ miss: VoiceMiss) {
        self.miss = miss
        Self.reply(miss.caption)
        speakPointer(miss.spokenCaption)
    }

    /// Says a reply under the AI's pointer, as its captions are said; nothing on screen in tests.
    static var reply: @MainActor (String) -> Void = { text in
        guard ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        Task { await FakeCursor.shared.say(text) }
    }

    /// A phrase that broke off mid-request ("keep typing in the…"), and when: the next phrase, said
    /// within `continuation`, is sent as its end, so a pause never makes two requests of one.
    @ObservationIgnored private var brokeOff: (heard: String, at: Date)?
    static let continuation: TimeInterval = 10

    /// The last few requests and what was done, sent with each phrase: what "the other one" means.
    @ObservationIgnored private var recent: [String] = []
    /// What the log says was heard: the words, or only their length when they were dictated.
    static func heardNote(_ heard: String, intent: VoiceIntent) -> String {
        guard !heard.isEmpty else { return "" }
        let dictated = intent.commands.contains { if case .dictate = $0 { true } else { false } }
        return ": " + (dictated ? "(dictated \(heard.count) characters)" : heard)
    }

    /// How a refused dictation is remembered, in place of its words.
    private static let notWritten = "(dictation not written: "

    /// A phrase as the turns that follow are told it: its start, when it ran long.
    static func brief(_ heard: String) -> String { heard.count > 120 ? heard.prefix(120) + "…" : heard }

    private func remember(_ line: String) {
        recent.append(line)
        if recent.count > 4 { recent.removeFirst(recent.count - 4) }
    }

    func receiveLate(_ late: VoiceLate) {
        guard listens, late.listeningID == listeningID else { return }
        heardLate(late.heard, understood: late.understood)
        applyTasks(late.tasks)
    }

    /// What was heard and understood in a phrase whose actions went out before the model had
    /// written them: logged now, and put in front of what was done for the phrases that follow.
    func heardLate(_ heard: String, understood: String) {
        // A task's wake hears no one; a turn the app got whole after all logged its words already.
        guard listens, !heard.isEmpty, !(recent.last?.hasPrefix(Self.brief(heard) + " → ") ?? false) else { return }
        // What was dictated is the person's text: the log, which `cascade-control log` hands any
        // program, tells only that it was.
        if let last = recent.last, last.hasPrefix("(dictated ") || last.hasPrefix(Self.notWritten) {
            note("Heard by \(agent.title): \(last)")
            return
        }
        note("Heard by \(agent.title): \(heard)\(understood.isEmpty ? "" : " — \(understood)")")
        if let last = recent.indices.last, recent[last].hasPrefix(" → ") {
            recent[last] = Self.brief(heard) + recent[last]
        }
        if let last = exchanges.indices.last, exchanges[last].heard.isEmpty {
            exchanges[last].heard = heard
            // A failure's reason stays.
            if exchanges[last].state != .failed, !exchanges[last].answered, !understood.isEmpty {
                exchanges[last].result = understood
            }
        }
        if lastCommand?.isEmpty ?? true { lastCommand = understood.isEmpty ? heard : understood }
    }

    /// The button shows how a phrase ended for a moment, acted on or not.
    private func finish(_ outcome: Outcome) {
        self.outcome = outcome
        outcomeTimer?.cancel()
        outcomeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            self?.outcome = nil
        }
    }

    private var isFailed: Bool { if case .failed = status { true } else { false } }

    private func receive(_ event: VoiceEvent, run: Int) {
        guard run == self.run, enabled, !isFailed else {
            // A recording that came too late is not kept.
            if case .recorded(let file, _) = event { try? FileManager.default.removeItem(at: file) }
            return
        }
        switch event {
        case .speaking(let speaking):
            if pending == 0, status == .listening || status == .speaking { status = speaking ? .speaking : .listening }
        case .level(let value):
            level = value
        case .trace(let text):
            note(text)
        case .unreadable(let reason):
            // Said, but macOS's recogniser could not read it: shown, or nothing would seem to happen.
            show(VoiceMiss(heard: String(localized: "(could not be read)"),
                           suggestion: String(localized: "macOS speech recognition failed: \(reason)")))
            finish(.nothing)
        case .failed(let message):
            speaker.end()
            note("Stopped: \(message)")
            status = .failed(message)
            level = 0
        case .heard(let heard):
            // Not yet known to be no dictation: its words are logged once the answer says so.
            note("Heard \(heard.first?.count ?? 0) characters")
            tally.phrases += 1
            queue(heard, audio: nil, ended: Date(), run: run)
        case .recorded(let file, let ended):
            tally.phrases += 1
            // No sound: a tick for each phrase sent was a run of ticks through a long dictation.
            queue([], audio: file, ended: ended, run: run)
        case .noise(let speech):
            tally.noise += 1
            note(String(format: "Not a voice (speech %.2f): not sent", speech))
        }
    }

    private func queue(_ heard: [String], audio: URL?, ended: Date, run: Int, live: LiveControlTurns.Request? = nil) {
        let desktopRequest = live.map { VoiceDesktop.route($0.phrase) } ?? .other
        if let live, desktopRequest == .stopSharing {
            // The final transcript already revoked access, even without a delegation.
            call.report("Screen sharing stopped.", item: live.item)
            return
        }
        let macCommand = live.flatMap {
            VoiceMacCommand.parse($0.phrase, previousReply: $0.previousReply,
                                  frontApp: NSWorkspace.shared.frontmostApplication?.localizedName,
                                  running: { !VoiceMacControl.runningApps(named: $0).isEmpty })
        }
        status = .thinking
        let before = readings.last
        let selection = desktop.selection
        let needsFocus = switch live?.directIntent?.commands.first {
        case nil, .dictate: live != nil && desktopRequest == .other && macCommand == nil
        default: false
        }
        readings.append(Task { [weak self] in
            // Capture the field before a slow earlier turn can redirect this phrase.
            // This is local and does not spend or replace the earlier turn's offer.
            let focus = needsFocus && !Task.isCancelled ? await self?.host?.liveDictationFocus(offer: false) : nil
            await before?.value
            await self?.read(heard, audio: audio, ended: ended, run: run, live: live, macCommand: macCommand,
                             desktopRequest: desktopRequest, selection: selection, focus: focus)
            if let audio { try? FileManager.default.removeItem(at: audio) }
        })
    }

    /// Steps one request may take: each on what the step before brought up.
    static let steps = 5

    private func read(_ heard: [String], audio: URL?, ended: Date, run: Int, live: LiveControlTurns.Request?,
                      macCommand: VoiceMacCommand?, desktopRequest: VoiceDesktop.Request, selection: UUID?, focus: VoiceDictation.Focus?) async {
        var reply: String?
        if live != nil, run == self.run {
            outcome = nil
            miss = nil
        }
        defer {
            if run == self.run {
                readings.removeFirst()
                if pending == 0, status == .thinking { status = .listening }
                if let live {
                    // Report only after execution, never echo a field value or a transcript.
                    let result = reply ?? (outcome == .acted ? "Done." : "The action was not completed. Check Cascade.")
                    call.report(result, item: live.item, screen: macCommand == nil && desktopRequest == .inspect)
                }
            }
        }
        if let live, let macCommand {
            // Never fall through to a screenshot or the Cascade planner on a failed desktop command.
            guard run == self.run, liveControl, !Task.isCancelled else { return }
            if macCommand == .differentApp {
                reply = "That app isn't in front. Say Desktop, switch to, followed by its name, then repeat the action."
                return
            }
            if macCommand == .incomplete {
                reply = "Give one supported action, like Mouse, click Save or Keyboard, press Tab."
                return
            }
            guard defaults.bool(forKey: VoiceMacControl.key) else {
                reply = "Turn on Control other apps in Cascade’s Voice settings first."
                return
            }
            reply = await VoiceMacControl.perform(macCommand, frontmost: live.frontmostPID, pointer: live.pointer,
                                                  needsPermission: { self.permissionHelp += 1 }) { [weak self] in
                guard let self else { return false }
                let since = live.started ?? ended
                return run == self.run && liveControl && !Task.isCancelled && !tookOver(since: since) && !personUsedTheMac(since: since)
                    && defaults.bool(forKey: VoiceMacControl.key)
            }
            return
        }
        if let live, desktopRequest != .other {
            guard run == self.run, liveControl, !Task.isCancelled else { return }
            guard desktopRequest == .inspect else {
                reply = "That desktop command is unsupported. Please give one action at a time."
                return
            }
            reply = await describeDesktop(live.phrase, selection: selection, run: run)
            return
        }
        var heard = heard
        var done: [String] = []
        // Why the last step that acted could not; a later one that could clears it.
        var failed: String?
        // The model asked to see the terminals and chats; whether anything has been done yet.
        var pictures = false, acted = false
        let began = live.map { $0.started ?? ended } ?? Date()
        for step in 1...Self.steps {
            guard run == self.run, !Task.isCancelled, let host else { return }
            let looking = Date()
            let direct = step == 1 ? live?.directIntent : nil
            var targets = VoiceTargets()
            if let direct {
                // Exact shortcuts use command handlers, never element IDs. Only
                // “type that here” needs a fresh, single-use offer of the focus.
                if case .dictate = direct.commands.first { targets.dictationFocus = await host.liveDictationFocus(offer: true) }
            } else {
                if live != nil, step == 1 {
                    await lifecycle?.value
                    guard run == self.run, !Task.isCancelled else { return }
                }
                targets = await host.voiceTargets(step == 1 ? .phrase : .step(pictures: pictures))
                targets.recent = recent
                if let previous = live?.previousReply {
                    targets.recent.append("Previous spoken reply (context only): " + String(previous.prefix(1600)))
                }
                targets.tasks = named(targets)
            }
            defer { VoicePictures.remove(targets.pictures) }
            guard run == self.run, !Task.isCancelled else { return }
            if pictures, targets.pictures.isEmpty {
                note("No picture could be taken")
                end(String(localized: "The terminal or chat could not be looked at."))
                return
            }
            pictures = false
            // A phrase that broke off a moment ago is finished by this one.
            if step == 1, let before = brokeOff, Date().timeIntervalSince(before.at) < Self.continuation {
                targets.continues = before.heard
            }
            if step == 1 { brokeOff = nil }
            let looked = Date().timeIntervalSince(looking)
            let intent: VoiceIntent
            let started = Date()
            do {
                if let direct {
                    intent = direct
                } else {
                    intent = try await host.understand(heard, audio: step == 1 ? audio : nil, step: step == 1 ? nil : done.joined(separator: "; "),
                                                       wake: nil, targets: targets, agent: agent, model: model)
                }
            } catch {
                guard run == self.run else { return }
                voiceLog.error("voice: understanding failed \(error.localizedDescription, privacy: .public)")
                tally.failed += 1
                note("\(agent.title) failed: \(error.localizedDescription)")
                let reason = Self.reason(error, agent: agent)
                if step == 1 { exchange(heard.first ?? "", reason, .failed) } else { endExchange(.failed, reason) }
                show(VoiceMiss(heard: heard.first ?? "", suggestion: reason))
                finish(.nothing)
                return
            }
            guard run == self.run, !Task.isCancelled else { return }
            // What the model heard, when it was sent the recording.
            if heard.isEmpty, !intent.heard.isEmpty { heard = [intent.heard] }
            let seconds = Date().timeIntervalSince(started)
            tally.answered += 1
            tally.lastSeconds = seconds
            tally.totalSeconds += seconds
            let cost = count(intent)
            guard intent.forApp else {
                note("Ignored background speech")
                endExchange(.nothing)
                finish(.nothing)
                return
            }
            let label = step > 1 ? "Step \(step)" : audio != nil ? "Heard by \(agent.title)" : "Answered"
            note(String(format: "\(label) in %.2f s (looked in %.2f s, %d elements)\(cost)", seconds, looked, targets.elements.count)
                 + Self.heardNote(step == 1 ? (audio != nil ? intent.heard : heard.joined(separator: " | ")) : "", intent: intent))
            voiceLog.notice("voice: step \(step) \(intent.forApp ? "for the app" : "not for the app", privacy: .public), \(intent.commands.map(\.logged).joined(separator: ", "), privacy: .public): \(intent.understood, privacy: .public)")
            note(intent.commands.isEmpty
                 ? "\(agent.title): \(intent.forApp ? "nothing to do" : "not for the app")\(intent.understood.isEmpty ? "" : " — \(intent.understood)")"
                 : "\(agent.title): \(intent.commands.map(\.logged).joined(separator: ", "))\(intent.understood.isEmpty ? "" : " — \(intent.understood)")\(intent.more ? " (more to do)" : "")")
            applyTasks(intent.tasks)
            guard !intent.commands.isEmpty else {
                // A later step with nothing left to do is the request finished.
                if step == 1, intent.unfinished {
                    // Broke off mid-request: nothing is said, and the next phrase finishes it.
                    let words = intent.heard.isEmpty ? (heard.first ?? "") : intent.heard
                    brokeOff = (targets.continues.map { "\($0) … \(words)" } ?? words, Date())
                    note("Broke off mid-request; the next phrase finishes it")
                    finish(.nothing)
                } else if step == 1, !intent.tasks.isEmpty {
                    // A task opened or closed is the request taken: said under the pointer.
                    remember("\(heard.first ?? "") → \(intent.understood)")
                    exchange(heard.first ?? "", intent.understood, .done)
                    miss = nil
                    lastCommand = intent.understood.isEmpty ? heard.first : intent.understood
                    if !intent.understood.isEmpty {
                        Self.reply(intent.understood)
                        speakPointer(intent.understood)
                    }
                    finish(.acted)
                } else if step == 1 {
                    if intent.forApp {
                        exchange(heard.first ?? "", intent.understood, .nothing)
                        show(VoiceMiss(heard: heard.first ?? "", suggestion: intent.understood))
                    }
                    finish(.nothing)
                } else if !acted, failed == nil {
                    // It looked, and there was nothing to do: said, and never shown as done.
                    note("Nothing done after looking")
                    if !intent.understood.isEmpty, let last = recent.indices.last { recent[last] = "\(Self.brief(heard.first ?? "")) → \(intent.understood)" }
                    lastCommand = nil
                    endExchange(.nothing, intent.understood)
                    show(VoiceMiss(heard: heard.first ?? "", suggestion: intent.understood))
                    finish(.nothing)
                } else {
                    end(failed)
                }
                return
            }
            if step == 1 {
                tally.acted += 1
                // What was dictated is the person's text, perhaps long: the turns that follow are told
                // only that it was, as they are short and carry these lines each time.
                let dictated = intent.commands.compactMap { if case .dictate(let text) = $0 { text.count } else { nil } }.reduce(0, +)
                remember(dictated > 0 ? "(dictated \(dictated) characters where the person types)"
                         : "\(Self.brief(heard.first ?? "")) → \(intent.understood.isEmpty ? intent.commands.map(\.logged).joined(separator: ", ") : intent.understood)")
                exchange(dictated > 0 ? "" : heard.first ?? "", dictated > 0 ? String(localized: "Dictated") : intent.understood, .doing, dictated: dictated > 0)
                miss = nil
                lastCommand = dictated > 0 ? String(localized: "Dictated") : intent.understood.isEmpty ? heard.first : intent.understood
            }
            // Keep the actual draft for “make that shorter” and “type that”, even across a
            // fresh model thread or when a look on the first step preceded the answer.
            if intent.commands.count == 1, case .say(let reply) = intent.commands.first,
               let last = exchanges.indices.last, !exchanges[last].dictated, let index = recent.indices.last {
                exchanges[last].answered = true
                exchanges[last].result = reply
                let excerpt = reply.count > 1600 ? String(reply.prefix(1600)) + "…" : reply
                recent[index] = "\(Self.brief(exchanges[last].heard)) → \(excerpt)"
            }
            // Each in turn, against what the one before left on screen.
            let acting = Date()
            failed = nil
            defer { note(String(format: "Acted in %.2f s; %.1f s since the recording was ready", Date().timeIntervalSince(acting), Date().timeIntervalSince(began))) }
            for (index, command) in intent.commands.enumerated() {
                // Nothing on screen is touched: the next step brings the pictures.
                if command == .look {
                    note("Asked to see the terminals and chats on screen")
                    pictures = true
                    done.append("looked: the pictures come with this message")
                    continue
                }
                // A moment between actions, for what the one before opens (a tab, a field) to be there.
                if index > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                guard run == self.run else { return }
                // Dictation is written as it comes, your hands busy or not: typing on, or pressing Return
                // to send the piece before, is no taking over. Where it goes is checked as it is written.
                // A spoken reply can also continue while the person types.
                let needsQuiet = switch command {
                case .dictate, .say: false
                default: true
                }
                if needsQuiet { await waitForQuiet() }
                // You clicked or typed meanwhile, the wait included: the rest is yours.
                guard run == self.run, !Task.isCancelled else { return }
                guard !needsQuiet || !tookOver(since: began) else {
                    note("Stopped: you took over")
                    endExchange(.nothing)
                    finish(.nothing)
                    return
                }
                let failure: String?
                if case .dictate = command, live != nil,
                   focus == nil || focus != targets.dictationFocus || (direct != nil && tookOver(since: began)) {
                    failure = String(localized: "Nothing was dictated: the focus moved, or this phrase was already written.")
                } else {
                    failure = await host.perform(voice: command, unattended: false, followUp: step > 1)
                }
                guard run == self.run, !Task.isCancelled else { return }
                if let failure {
                    note("Could not \(command.logged): \(failure)")
                    // Refused: the phrases that follow are told nothing was written.
                    if case .dictate = command, let last = recent.indices.last, recent[last].hasPrefix("(dictated ") {
                        recent[last] = "\(Self.notWritten)\(failure))"
                        lastCommand = nil
                    }
                    done.append("\(command.logged) failed: \(failure)")
                    failed = failure
                    // What follows was meant for the screen this one would have left: a next step
                    // plans again from what is there.
                    break
                } else {
                    if case .say(let text) = command { reply = text }
                    note("Did \(command.logged)")
                    if !acted {
                        let seconds = Date().timeIntervalSince(ended)
                        tally.lastToAction = seconds
                        tally.toActionTotal += seconds
                        tally.toActionCount += 1
                        note(String(format: "Speech to first action: %.1f s", seconds))
                    }
                    done.append(command.logged)
                    acted = true
                }
            }
            guard intent.more || pictures else {
                // What could not be done is said under the pointer, and the button shows no check.
                if failed != nil { reply = nil }
                end(failed)
                return
            }
            // What the actions opened is drawn before the next look; only asking to see changes nothing.
            if intent.commands != [.look] { try? await Task.sleep(for: .milliseconds(500)) }
            guard run == self.run, !Task.isCancelled else { return }
            guard !tookOver(since: began) else {
                note("Stopped: you took over")
                endExchange(.nothing)
                finish(.nothing)
                return
            }
        }
        note("Stopped after \(Self.steps) steps")
        end(failed)
    }

    /// No app snapshot, actions, task changes or history cross this boundary.
    /// Forget the local image after the request, even if the person hangs up.
    private func describeDesktop(_ question: String, selection: UUID?, run: Int) async -> String? {
        guard let selection, desktop.selection == selection, VoicePictures.allowed, let host else {
            if VoicePictures.allowed, desktop.selection == nil { permissionHelp += 1 }
            return "No screen is shared. Choose Share Screen at the foot of the sidebar."
        }
        let unavailable = String(localized: "Couldn’t read the shared screen.")
        guard let picture = await desktop.picture(for: selection) else { return unavailable }
        defer { VoicePictures.remove([picture]) }
        guard run == self.run, desktop.selection == selection, !Task.isCancelled else { return nil }
        do {
            let intent = try await host.understand([question], audio: nil, step: nil, wake: nil,
                                                   targets: VoiceTargets(pictures: [picture]), agent: .codex, model: Self.hearingModel)
            guard run == self.run, desktop.selection == selection, VoicePictures.allowed, !Task.isCancelled else { return nil }
            guard intent.commands.count == 1, case .say(let text) = intent.commands.first else { return unavailable }
            _ = count(intent)
            Self.reply(text)
            finish(.acted)
            return text
        } catch {
            return unavailable
        }
    }

    /// A request that acted is over: done, or it could not be and says why.
    private func end(_ failed: String?) {
        if let failed {
            endExchange(.failed, failed)
            show(VoiceMiss(heard: "", suggestion: failed))
            finish(.nothing)
        } else {
            endExchange(.done)
            finish(.acted)
        }
    }

    /// Tokens of an answer, and those of turns that ended after theirs, added to the tally; what it
    /// cost, for the log.
    private func count(_ intent: VoiceIntent) -> String {
        for usage in [intent.usage, intent.earlierUsage].compactMap({ $0 }) {
            tally.tokens.input += usage.input; tally.tokens.cached += usage.cached; tally.tokens.output += usage.output
        }
        if let usage = intent.usage { tally.last = usage }
        // Answered as soon as its actions were written: the words and tokens come with the turn's
        // end, which no one waits for.
        return intent.usage.map { " · \($0.input) in (\($0.cached) cached), \($0.output) out" }
            ?? (intent.commands.isEmpty ? "" : " · acted before the turn ended")
    }

    // MARK: Tasks

    /// Events gathered for the next wake: a moment's worth, so a burst is one turn.
    @ObservationIgnored private var gathered: [(wake: VoiceWake, tasks: Set<String>)] = []
    @ObservationIgnored private var waking: Task<Void, Never>?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// Each session's Run when last looked at, to tell when one ends.
    @ObservationIgnored private var runs: [String: VoiceRun] = [:]
    /// How long events are gathered before the tasks they wake are asked about.
    @ObservationIgnored var gather: Duration = .seconds(2)
    /// How long mouse and keys must have been left alone, anywhere on the Mac, before a task acts:
    /// a task acts on its own, so it waits for a pause in whatever the person is doing.
    static let idleBeforeActing: TimeInterval = 2
    /// Seconds since the last input from the mouse or keyboard, anywhere on the Mac.
    @ObservationIgnored var secondsIdle: () -> TimeInterval = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    private func named(_ targets: VoiceTargets) -> [VoiceTargets.Named] {
        tasks.named { id in targets.sessions.first { $0.id == id }?.name }
    }

    /// The model's task changes, from an answer or from a turn that ended after its answer went out.
    func applyTasks(_ changes: [VoiceTaskChange]) {
        guard !changes.isEmpty, enabled, !isFailed else { return }
        let hadNone = tasks.isEmpty
        for line in tasks.apply(changes) { note(line) }
        // The first task opens the tasks' own conversation, warmed before its first wake.
        if hadNone, !tasks.isEmpty, let host { Task { [agent, model] in await host.prepareTasks(agent: agent, model: model) } }
        tick()
    }

    /// Tasks the person stopped, whose wake under way goes no further. One the model closes in the
    /// answer that acts for it is not among them: those actions are its end.
    @ObservationIgnored private var stopped: Set<String> = []

    /// The card's Stop.
    func stopTask(_ id: String) {
        guard let task = tasks.stop(id) else { return }
        stopped.insert(id)
        note("Task \(task.id) stopped by you: \(task.title)")
    }

    func stopAllTasks() { for task in tasks.open { stopTask(task.id) } }

    /// Something happened that tasks may wait on: those it wakes are asked about it once the events
    /// of a moment are gathered.
    func wake(_ wake: VoiceWake) {
        guard enabled, !isFailed else { return }
        let woken = tasks.woken(by: wake)
        guard !woken.isEmpty else { return }
        gathered.append((wake, Set(woken.map(\.id))))
        guard waking == nil else { return }
        let run = run
        waking = Task { [weak self] in
            while !Task.isCancelled {
                guard let gather = self?.gather else { break }
                try? await Task.sleep(for: gather)
                guard let self, run == self.run, !self.gathered.isEmpty else { break }
                await self.wakeTasks(run: run)
            }
            if let self, run == self.run { self.waking = nil }
        }
    }

    /// One wake: the model is told what happened and the open tasks, in their own conversation, and
    /// does what they ask, step by step as for a phrase. A phrase being read goes first, and a task
    /// acts only once mouse and keys have been left alone a moment, with its own arrow.
    private func wakeTasks(run: Int) async {
        let batch = gathered
        gathered = []
        while pending > 0, run == self.run { try? await Task.sleep(for: .milliseconds(200)) }
        guard run == self.run, let host else { return }
        let ids = batch.reduce(into: Set<String>()) { $0.formUnion($1.tasks) }.filter { id in tasks.open.contains { $0.id == id } }
        guard !ids.isEmpty else { return }
        tasks.wake(ids)
        var text = batch.map(\.wake.text).joined(separator: "\n\n")
        if text.count > 6000 { text = "…" + String(text.suffix(6000)) }
        note("Woken (\(Set(batch.map(\.wake.kind.title)).sorted().joined(separator: ", "))): \(ids.sorted().joined(separator: ", "))")
        var done: [String] = []
        for step in 1...Self.steps {
            guard run == self.run, !Task.isCancelled, stopped.isDisjoint(with: ids) else { return }
            // Nor does a look of its own take from a phrase what it is about to act on.
            while pending > 0, run == self.run { try? await Task.sleep(for: .milliseconds(200)) }
            guard run == self.run, stopped.isDisjoint(with: ids) else { return }
            var targets = await host.voiceTargets(.task)
            guard run == self.run, !Task.isCancelled, stopped.isDisjoint(with: ids) else { return }
            targets.tasks = named(targets)
            let started = Date()
            let intent: VoiceIntent
            do {
                intent = try await host.understand([], audio: nil, step: step == 1 ? nil : done.joined(separator: "; "), wake: text,
                                                   targets: targets, agent: agent, model: model)
            } catch {
                guard run == self.run else { return }
                tally.failed += 1
                note("Task wake failed: \(error.localizedDescription)")
                return
            }
            guard run == self.run, stopped.isDisjoint(with: ids) else { return }
            let cost = count(intent)
            guard intent.forApp else { return }
            note(String(format: "Task step \(step) in %.2f s\(cost): ", Date().timeIntervalSince(started))
                 + (intent.commands.isEmpty ? "nothing to do" : intent.commands.map(\.logged).joined(separator: ", "))
                 + (intent.understood.isEmpty ? "" : " — \(intent.understood)"))
            applyTasks(intent.tasks)
            guard !intent.commands.isEmpty else { return }
            guard await waitForPause(run: run) else {
                note("Task did not act: mouse and keys were never left alone for long")
                return
            }
            let acting = Date()
            FakeCursor.shared.holdOwnArrow()
            defer { FakeCursor.shared.releaseOwnArrow() }
            for (index, command) in intent.commands.enumerated() {
                if index > 0 { try? await Task.sleep(for: .milliseconds(150)) }
                guard run == self.run else { return }
                guard stopped.isDisjoint(with: ids) else {
                    note("Task stopped before \(command.logged)")
                    return
                }
                // A phrase, or your own click or key, takes over from a task.
                guard pending == 0, !tookOver(since: acting) else {
                    note("Task stopped: you took over")
                    return
                }
                if let failure = await host.perform(voice: command, unattended: true, followUp: false) {
                    note("Task could not \(command.logged): \(failure)")
                    done.append("\(command.logged) failed: \(failure)")
                    break
                } else {
                    note("Task did \(command.logged)")
                    done.append(command.logged)
                }
            }
            guard intent.more else { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// For `cascade-control`, which acts on its own as a task does: waits, at most `seconds`, for the
    /// pause a task waits for. Unlike a task's, it does not need listening on.
    func pauseForProgram(within seconds: TimeInterval) async -> Bool {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until {
            if pending == 0, secondsIdle() >= Self.idleBeforeActing { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    /// Whether mouse or keys were used anywhere on the Mac since `since`. What acts on its own
    /// posts no input events (presses go through accessibility, the arrow is drawn), so any is yours.
    func personUsedTheMac(since: Date) -> Bool { secondsIdle() < Date().timeIntervalSince(since) }

    /// Waits for a pause: no phrase being read, and mouse and keys left alone a moment anywhere on
    /// the Mac. False when none came in five minutes, or listening stopped.
    private func waitForPause(run: Int) async -> Bool {
        let until = Date().addingTimeInterval(300)
        while Date() < until {
            guard run == self.run, !Task.isCancelled else { return false }
            if pending == 0, secondsIdle() >= Self.idleBeforeActing { return true }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    /// While tasks are open, once a second: a timer that is up wakes its task, and a Run that ended
    /// wakes those waiting on one.
    private func tick() {
        guard ticker == nil, !tasks.isEmpty else { return }
        let run = run
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, run == self.run, !self.tasks.isEmpty else { break }
                for task in self.tasks.due() {
                    // Counted as a wake once it is asked about; its timer starts again now, so the
                    // next second does not find it due again.
                    self.tasks.restartTimer(task.id)
                    self.wake(VoiceWake(kind: .time, text: "Time: \(VoiceTask.minutes(task.minutes)) have passed for task \(task.id), “\(task.title)”.", task: task.id))
                }
                if self.tasks.waits(on: .runFinished), let host = self.host { self.notice(runs: host.voiceRuns()) }
                else { self.runs = [:] }
                try? await Task.sleep(for: .seconds(1))
            }
            if let self, run == self.run { self.ticker = nil }
        }
    }

    /// A Run that stopped, or built and launched its app, since the last look.
    private func notice(runs now: [VoiceRun]) {
        for current in now {
            let before = runs[current.session]
            runs[current.session] = current
            guard let before else { continue }
            if before.running, !current.running {
                wake(VoiceWake(kind: .runFinished, session: current.session,
                               text: "The Run in session \(current.name) (\(current.session)) ended" + (current.error.map { ", failing: \($0)" } ?? ".")))
            } else if !before.launched, current.launched {
                wake(VoiceWake(kind: .runFinished, session: current.session,
                               text: "The Run in session \(current.name) (\(current.session)) built and launched its app."))
            }
        }
    }
}
