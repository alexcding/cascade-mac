import SwiftUI

/// The message box of one run of a task: its draft shared with the Mac, dictation, suggestions and tools.
@Observable @MainActor
final class ComposerViewModel {
    let target: InputTarget
    let suggestions: ComposerSuggestions
    let voice: DictationCapture
    let agent: AgentControls
    /// The Mac's draft, when both changed in the same place. Until one is chosen each keeps its own; Send sends this one.
    private(set) var conflict: String?
    private(set) var pendingTool: ComposerTool?
    var selection: TextSelection?
    var dismissed: ComposerSuggestions.Word?
    var focused = false
    /// Dictation was begun with the cursor in the box: it goes on there, in the words as they are heard.
    var dictatesInline = false
    /// The draft as dictation found it, and where in it the words go, in UTF-16 units; nil is its end.
    private var spokenInto: (draft: String, place: Int?) = ("", nil)
    /// Where the cursor was put while it listens; nil while it stands after the words heard.
    private var correction: TextSelection?

    private let mac: PairedMac
    private let remote: any RemoteServing
    private let input: DraftSync.Input
    /// Keeps the draft and delivers it.
    private let conversation: ConversationViewModel

    init(mac: PairedMac, target: InputTarget, remote: any RemoteServing, suggestions: ComposerSuggestions,
         conversation: ConversationViewModel, voice: DictationCapture) {
        self.mac = mac
        self.target = target
        self.remote = remote
        self.suggestions = suggestions
        self.conversation = conversation
        self.voice = voice
        agent = AgentControls(mac: mac, target: target, remote: remote)
        input = remote.draft(on: mac)
    }

    var sync: DraftSync { conversation.delivery.sync }
    var draft: String {
        get { conversation.draft }
        set { conversation.draft = newValue }
    }
    var sending: Bool { conversation.sending }
    /// Picked outside the message box, for it to do.
    var requestedTool: ComposerTool? { conversation.composerTool }

    var files: [DraftFile] { conversation.files }
    /// Whether the draft has words, or a file, to send.
    var written: Bool { !files.isEmpty || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var canSend: Bool { canDictate && !voice.active && written }
    var canDictate: Bool { syncs && pendingTool == nil }
    /// Whether the draft and the Mac's are kept the same now.
    var syncs: Bool { !sending && !sync.reviewing }

    // MARK: Writing

    /// What is being typed that can be completed.
    var word: ComposerSuggestions.Word? {
        guard !sync.reviewing, focused, !sending, !voice.active else { return nil }
        var caret = draft.endIndex
        if let selection {
            guard case .selection(let range) = selection.indices, range.isEmpty,
                  range.lowerBound == draft.endIndex || draft.indices.contains(range.lowerBound) else { return nil }
            caret = range.lowerBound
        }
        return ComposerSuggestions.Word(draft, at: caret)
    }

    func suggest() async {
        let word = word
        if dismissed != word { dismissed = nil }
        await suggestions.update(word, target: target)
    }

    func insert(_ item: ComposerSuggestions.Item, for word: ComposerSuggestions.Word) {
        guard self.word == word else { return }
        let head = String(draft[..<word.range.lowerBound]) + item.insert
        draft = head + draft[word.range.upperBound...]
        selection = TextSelection(insertionPoint: draft.index(draft.startIndex, offsetBy: head.count))
    }

    func send() {
        selection = nil
        // The other draft stays on the Mac. If this one comes back the two are compared again.
        conflict = nil
        Task { await conversation.send(run: target.run) }
    }

    /// The agent was told to stop, and the Mac has not said it was.
    private(set) var stopping = false
    /// Stops the agent's turn, as Stop on the Mac does.
    func stop() {
        guard !stopping else { return }
        stopping = true
        Task {
            defer { stopping = false }
            do { _ = try await remote.command(on: mac, .init(op: .interrupt, task: target.task, args: .init(runId: target.run))) } catch {
                voice.failure = error.localizedDescription
            }
        }
    }

    func switchAgent(to selection: AgentSelection) {
        Task {
            do { try await agent.change(to: selection) } catch { voice.failure = error.localizedDescription }
        }
    }

    // MARK: Files

    var filesLeft: Int { ConversationViewModel.mostFiles - files.count }
    func attach(_ files: [DraftFile]) { conversation.attach(files) }
    func retry(_ file: DraftFile) { conversation.retry(file) }
    func remove(_ file: DraftFile) { conversation.remove(file) }

    // MARK: Tools

    func takeRequestedTool() {
        guard let tool = conversation.composerTool else { return }
        conversation.composerTool = nil
        apply(tool)
    }

    func apply(_ tool: ComposerTool) {
        guard !sending, pendingTool == nil, ComposerTool.available(draft: draft).contains(tool) else { return }
        pendingTool = tool
    }

    func applyPendingTool() async {
        guard let tool = pendingTool else { return }
        defer { pendingTool = nil }
        let original = draft
        do {
            let result = try await suggestions.edit(tool, draft: original, target: target)
            guard !Task.isCancelled, draft == original else { return }
            apply(result)
        } catch {
            if !Task.isCancelled { voice.failure = error.localizedDescription }
        }
    }

    private func apply(_ change: ComposerReply) {
        guard let next = change.draft, let caret = change.caret, (0...next.utf16.count).contains(caret) else { return }
        draft = next
        selection = next.isEmpty ? nil : TextSelection(insertionPoint: String.Index(utf16Offset: caret, in: next))
        if !next.isEmpty { focused = true }
    }

    // MARK: The Mac's draft

    func reviewed() {
        sync.reviewing = false
        voice.failure = nil
    }

    func resolveConflict(keepingThis: Bool) {
        guard let conflict else { return }
        if !keepingThis {
            selection = nil
            draft = conflict
        }
        sync.resolveConflict(with: conflict)
        self.conflict = nil
    }

    /// The box goes: for another task's, or a card of what the agent asks. What was heard stays in the draft.
    func left() {
        if voice.active { draft = text }
        voice.cancel()
        rest()
    }

    /// An iPhone went back to the list, and the task is still the one picked: dictation ends as Stop ends it, with its last
    /// words, which are in the draft once they are written. Another task picked before that is `left`.
    func covered() {
        guard voice.phase == .listening || voice.phase == .finishing else { return left() }
        covers = true
        voice.finish()
        rest()
    }
    /// The words of this dictation come to a box that is off the screen: they bring up no keyboard.
    private var covers = false

    /// The draft may be another by the time the box is back.
    private func rest() {
        conflict = nil
        selection = nil
        dismissed = nil
        focused = false
    }

    func moved(to phase: ScenePhase) {
        // Control Center or a banner over the app ends nothing: it listens until it is stopped.
        guard phase == .background else { return }
        left()
    }

    /// Audio uploads and draft synchronization have independent lifetimes. Each edit goes as it is made, those made while
    /// one is on its way together in the next; the Mac's come as they are made there, on a read it holds.
    /// Never echo an earlier snapshot over keystrokes entered during a read.
    func synchronize() async {
        guard syncs else { return }
        sync.select(target.run)
        while !Task.isCancelled {
            // Sending empties the box, which is no edit of the draft.
            guard syncs else {
                await waitForChange(until: .now + .seconds(1)) { _ = syncs }
                continue
            }
            do {
                if voice.active {
                    if let recording = voice.previewID { try await readPreview(of: recording) }
                    try? await Task.sleep(for: .milliseconds(180))
                } else if conflict == nil, draft != sync.lastSynced {
                    let local = draft
                    let value = try await sync.exchange(.init(target: target, previous: sync.lastSynced, replacement: local), using: input)
                    try Task.checkCancellation()
                    if !voice.active, syncs { reconcile(sent: local, with: value) }
                } else {
                    try await listen()
                }
            } catch {
                if Task.isCancelled { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Waits for an edit, here or on the Mac, and takes the Mac's.
    private func listen() async throws {
        let seen = conflict ?? sync.lastSynced, asked = ContinuousClock.now
        let (news, tell) = AsyncStream<Result<String, any Error>?>.makeStream()
        // While the two differ an edit is not sent, and ends nothing.
        let edits = { [self] in
            _ = (voice.active, syncs)
            if conflict == nil { _ = draft }
        }
        withObservationTracking(edits) { tell.yield(nil) }
        let reading = Task { [sync, input, target] in
            do { tell.yield(.success(try await sync.exchange(.init(target: target, seen: seen, wait: 10), using: input))) } catch { tell.yield(.failure(error)) }
        }
        defer { reading.cancel() }
        for await told in news {
            guard let value = try told?.get() else { return }
            try Task.checkCancellation()
            if value != seen {
                if !voice.active, syncs { reconcile(sent: conflict == nil ? seen : draft, with: value) }
            } else if .now - asked < .seconds(8) {
                // An older Mac holds nothing, however long its answer takes to come: it is asked again after a while.
                await waitForChange(until: .now + .milliseconds(focused ? 550 : 2000), of: edits)
            }
            return
        }
    }

    private func reconcile(sent local: String, with value: String) {
        if sync.isBehind(sent: local, remote: value) { return }
        if sync.merge(sent: local, current: draft, remote: value) {
            conflict = nil
            if draft == local, draft != value { selection = nil; draft = value }
            return
        }
        if value.isEmpty {
            let rest = sync.rest(of: draft)
            sync.resolveConflict(with: value)
            conflict = nil
            if rest != draft {
                selection = nil
                draft = rest
            }
            return
        }
        var caret: Int?
        if let selection, case .selection(let range) = selection.indices, range.upperBound <= draft.endIndex { caret = range.upperBound.utf16Offset(in: draft) }
        guard let both = sync.join(draft, caret: caret, with: value) else { conflict = value; return }
        sync.joined(with: value)
        conflict = nil
        guard both.text != draft else { return }
        selection = nil
        draft = both.text
        if let caret = both.caret { selection = TextSelection(insertionPoint: String.Index(utf16Offset: caret, in: draft)) }
    }

    // MARK: Dictation

    /// The draft with what was heard so far where the cursor was.
    private var spoken: (text: String, caret: Int) {
        let (draft, place) = spokenInto
        return voice.preview.isEmpty ? (draft, place ?? draft.utf16.count) : DictationCapture.inserting(voice.preview, into: draft, at: place)
    }

    /// Where the words heard end in what the box shows, in UTF-16 units.
    var spokenEnd: Int { spoken.caret }

    /// What the box shows. While it listens only the words heard can be edited.
    var text: String {
        get { voice.active ? spoken.text : draft }
        set {
            guard voice.active else { draft = newValue; return }
            let whole = spokenInto.draft
            let point = spokenInto.place.flatMap { Range(NSRange(location: $0, length: 0), in: whole)?.lowerBound } ?? whole.endIndex
            let before = whole[..<point], after = whole[point...]
            guard voice.phase == .listening, newValue.count >= whole.count, newValue.hasPrefix(before), newValue.hasSuffix(after) else { return }
            var words = newValue.dropFirst(before.count).dropLast(after.count)
            // The spaces that set the words apart are not theirs.
            if before.last?.isWhitespace == false, words.first == " " { words.removeFirst() }
            if after.first?.isWhitespace == false, words.last == " " { words.removeLast() }
            voice.preview = String(words)
        }
    }

    var cursor: TextSelection? {
        get {
            guard voice.active else { return selection }
            let (text, caret) = spoken
            if let correction, case .selection(let range) = correction.indices, range.upperBound <= text.endIndex { return correction }
            return TextSelection(insertionPoint: String.Index(utf16Offset: caret, in: text))
        }
        set {
            guard voice.active else { selection = newValue; return }
            let (text, caret) = spoken
            guard let newValue, case .selection(let range) = newValue.indices else { correction = nil; return }
            correction = range.isEmpty && range.lowerBound == String.Index(utf16Offset: caret, in: text) ? nil : newValue
        }
    }

    private func readPreview(of recording: UUID) async throws {
        let previous = voice.editBase
        let replacement = previous == nil ? nil : voice.preview
        let value = try await input(.init(target: target, recording: recording, previous: previous, replacement: replacement))
        try Task.checkCancellation()
        if recording == voice.previewID { voice.receivePreview(value, acknowledging: replacement) }
    }

    func dictate() {
        guard canDictate else { return }
        dictatesInline = focused
        covers = false
        let original = draft
        var place: Int?
        if focused, let selection, case .selection(let range) = selection.indices, range.upperBound <= draft.endIndex {
            place = range.upperBound.utf16Offset(in: draft)
        }
        spokenInto = (draft, place)
        correction = nil
        voice.start { [weak self, remote, mac, target] frame in
            guard let self else {
                // Left with its task: the Mac is still told, or it holds the microphone for this device.
                guard frame.action == .cancel else { throw CancellationError() }
                var frame = frame
                frame.target = target
                try await remote.dictate(on: mac, frame: frame)
                return ""
            }
            return try await exchange(frame)
        } insert: { [weak self] text in
            try await self?.insert(dictated: text, original: original)
        }
    }

    /// One piece of a recording; the last is answered by the words.
    func exchange(_ frame: DictationFrame) async throws -> String {
        var piece = frame
        piece.target = target
        let frame = piece
        try await insist(unless: frame.action == .cancel) { [remote, mac] in try await remote.dictate(on: mac, frame: frame) }
        guard frame.action == .finish else { return "" }
        let reply = try await insist { [input, target] in
            try await input(.init(target: target, recording: frame.id, consume: true, includeReview: true))
        }
        try Task.checkCancellation()
        return voice.finalTranscript(reply)
    }

    /// How long the Mac keeps a recording it hears nothing of is 30 seconds. Until then a lost network loses none of it: the
    /// microphone goes on, and the piece whose answer did not come is sent again, which the Mac takes once.
    private func insist<Answer>(unless brief: Bool = false, _ ask: () async throws -> Answer) async throws -> Answer {
        let until = ContinuousClock.now + .seconds(25)
        while true {
            do { return try await ask() } catch let error as RemoteError where error.unreachable && !brief && .now < until {
                try await Task.sleep(for: .milliseconds(400))
            }
        }
    }

    private func insert(dictated text: String, original: String) async throws {
        guard !sending else { return }
        if voice.requiresReview { sync.reviewing = true }
        var submit = voice.shouldSend
        if submit {
            do {
                if let changed = try await sync.checkBeforeSending(original, target: target, using: input) {
                    conflict = changed
                    submit = false
                }
            } catch {
                submit = false
                voice.failure = "Couldn’t verify the Mac draft. Review before sending."
            }
        }
        try Task.checkCancellation()
        if draft != original { submit = false }
        let next = DictationCapture.inserting(text, into: draft, at: draft == original ? spokenInto.place : nil)
        draft = next.text
        selection = TextSelection(insertionPoint: String.Index(utf16Offset: next.caret, in: draft))
        // A message sent by voice alone brings up no keyboard.
        if !covers, dictatesInline || !submit { focused = true }
        if submit { send() }
    }
}

extension DictationCapture {
    /// Older paired Macs return just the transcript on the input channel.
    func finalTranscript(_ reply: String) -> String {
        guard let result = try? JSONDecoder().decode(DictationResult.self, from: Data(reply.utf8)) else { return reply }
        if result.needsReview { requireReview(result.failure) }
        return result.text
    }
}
