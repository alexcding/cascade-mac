import SwiftUI

extension ComposerTool {

    var title: String {
        switch self {
        case .commands: "Slash commands"
        case .mention: "Mention a file"
        case .code: "Insert code block"
        case .keys: "Terminal keys"
        case .clear: "Clear draft"
        }
    }

    var symbol: String {
        switch self {
        case .commands: "command"
        case .mention: "at"
        case .code: "chevron.left.forwardslash.chevron.right"
        case .keys: "keyboard"
        case .clear: "trash"
        }
    }

    static func available(draft: String, mode: MessageComposer.Mode, agent: Bool) -> [Self] {
        allCases.filter {
            switch $0 {
            case .commands: agent && draft.isEmpty
            case .mention: agent
            case .code: mode == .chat
            case .keys: mode == .terminal
            case .clear: !draft.isEmpty
            }
        }
    }
}

struct ComposerTools: View {
    let draft: String
    let mode: MessageComposer.Mode
    let agent: Bool
    let select: (ComposerTool) -> Void

    var body: some View {
        ForEach(ComposerTool.available(draft: draft, mode: mode, agent: agent), id: \.self) { tool in
            Button(tool.title, systemImage: tool.symbol, role: tool == .clear ? .destructive : nil) {
                select(tool)
            }
        }
    }
}

/// Keep the last common text with the draft across view changes. A read may
/// race a keystroke, and an edit may be refused because the Mac also changed.
@MainActor @Observable final class DraftSync {
    private(set) var sharingTerminal = false
    var reviewing = false

    func shares(_ target: InputTarget) -> Bool {
        target.mode == .chat || (sharingTerminal && run == target.run)
    }

    /// Opt in only from an empty field. A private line can never become
    /// a shared draft just because the switch changed.
    func startSharing(_ target: InputTarget, draft: String) {
        guard target.mode == .terminal, draft.isEmpty, !sharingTerminal else { return }
        select(target.run)
        sharingTerminal = true
    }

    func stopSharing() {
        guard sharingTerminal else { return }
        sharingTerminal = false
        generation += 1
        lastSynced = ""
        edit = nil
        pendingClear = []
        cleanup = nil
    }

    func checkBeforeSending(_ original: String, target: InputTarget, using input: @escaping MessageComposer.Input) async throws -> String? {
        guard shares(target) else { return nil }
        if let edit { _ = await edit.task.result }
        try Task.checkCancellation()
        let remote = try await exchange(.init(target: target), using: input)
        try Task.checkCancellation()
        guard remote == original else { return remote }
        lastSynced = remote
        edit = nil
        return nil
    }

    // An edit already on the wire may commit even when its view disappears.
    // Keep its acknowledgement and serialize delivery cleanup behind it.
    private var edit: (text: String, task: Task<String, Error>)?
    private var cleanup: Task<Void, Never>?
    private var pendingClear: Set<String> = []
    var clearing: Bool { !pendingClear.isEmpty }
    private var generation = 0
    private var preserveUnsent = false
    var lastSynced = ""
    var run: String?

    /// Send can beat the next sync tick, including when the previous edit is still on the wire.
    func flushChat(_ text: String, target: InputTarget, using input: @escaping MessageComposer.Input) async throws {
        let version = generation
        if let edit {
            let accepted = try await edit.task.value
            guard generation == version else { throw CancellationError() }
            if accepted == edit.text { lastSynced = accepted }
            self.edit = nil
        }
        try Task.checkCancellation()
        guard target.mode == .chat, target.run == run else { throw CancellationError() }
        if lastSynced != text {
            let actual = try await exchange(.init(target: target, previous: lastSynced, replacement: text), using: input)
            edit = nil
            guard actual == text else {
                throw RemoteError(message: "The Mac draft changed. Review both drafts before sending.")
            }
            lastSynced = actual
        }
    }

    /// The Mac cleared this version on delivery. Another edit may already have taken its place.
    func chatSent() {
        generation += 1
        edit = nil
        preserveUnsent = false
        lastSynced = ""
    }

    /// A rejected message is still a local edit, even if it was synced before Send.
    /// A different Mac draft must go through the conflict picker on the next read.
    func chatSendFailed() {
        // A read started before Send may still report the old matching draft.
        generation += 1
        edit = nil
        preserveUnsent = true
    }

    func resolveConflict(with remote: String) {
        lastSynced = remote
        preserveUnsent = false
        edit = nil
    }

    func select(_ run: String) {
        if self.run != run {
            stopSharing()
            generation += 1
            self.run = run
            edit = nil
            preserveUnsent = false
            cleanup = nil
            pendingClear = []
            lastSynced = ""
        }
    }

    func exchange(_ request: InputRequest, using input: @escaping MessageComposer.Input) async throws -> String {
        guard shares(request.target) else { throw CancellationError() }
        var request = request
        if request.target.mode == .terminal { request.shareTerminal = true }
        let version = generation
        await cleanup?.value
        try Task.checkCancellation()
        guard version == generation else { throw CancellationError() }
        if !pendingClear.isEmpty {
            try await clear(request.target, using: input)
            try Task.checkCancellation()
            guard version == generation else { throw CancellationError() }
        }
        let response: String
        if let replacement = request.replacement {
            let task = Task { try await input(request) }
            edit = (replacement, task)
            response = try await task.value
        } else {
            response = try await input(request)
        }
        guard version == generation else { throw CancellationError() }
        return response
    }

    @discardableResult
    func delivered(_ text: String, to target: InputTarget, using input: @escaping MessageComposer.Input) -> Task<Void, Never> {
        guard shares(target) else { return Task {} }
        select(target.run)
        generation += 1
        let version = generation
        // The next terminal line is private even while cleanup is in flight.
        if target.mode == .terminal { sharingTerminal = false }
        let outstanding = edit
        edit = nil
        pendingClear = Set([text, lastSynced]).subtracting([""])
        lastSynced = ""
        let task = Task {
            if let outstanding, let accepted = try? await outstanding.task.value,
               accepted == outstanding.text, !accepted.isEmpty, generation == version {
                pendingClear.insert(accepted)
            }
            guard generation == version else { return }
            // A failed cleanup is retried before the next draft read.
            try? await clear(target, using: input)
        }
        cleanup = task
        return task
    }

    private func clear(_ target: InputTarget, using input: MessageComposer.Input) async throws {
        let version = generation
        for previous in pendingClear {
            guard version == generation else { return }
            let actual = try await input(.init(target: target, shareTerminal: target.mode == .terminal, previous: previous, replacement: ""))
            guard version == generation else { return }
            if !pendingClear.contains(actual) { break }
        }
        pendingClear = []
    }

    func merge(sent: String, current: String, remote: String) -> Bool {
        guard remote == sent || remote == current || (!preserveUnsent && sent == lastSynced && current == sent) else {
            return false
        }
        preserveUnsent = false
        lastSynced = remote
        edit = nil
        return true
    }
}

extension DictationCapture {
    /// Older paired Macs return just the transcript on the input channel.
    func finalTranscript(_ reply: String) -> String {
        guard let result = try? JSONDecoder().decode(DictationResult.self, from: Data(reply.utf8)) else { return reply }
        if result.needsReview { requireReview() }
        return result.text
    }
}

/// Chat grows as the user types. In Terminal, Return sends the line to the PTY.
struct MessageComposer: View {
    enum Mode { case chat, terminal }
    let mode: Mode
    let dictate: DictationCapture.Exchange
    typealias Input = @MainActor @Sendable (InputRequest) async throws -> String
    let input: Input
    let target: InputTarget
    let sync: DraftSync
    @State private var conflict: String?
    @State private var voice = DictationCapture()
    @Environment(\.scenePhase) private var phase
    @Binding var draft: String
    @Binding var tool: ComposerTool?
    let placeholder: String
    let suggestions: ComposerSuggestions?
    @State private var selection: TextSelection?
    @State private var pendingTool: ComposerTool?
    @State private var dismissed: ComposerSuggestions.Word?
    var sending = false
    var enabled = true
    var canSubmit = true
    let send: () -> Void
    @FocusState private var focused: Bool
    @State private var showKeys = false
    var key: ((String) -> Void)?
    var sendDictation: ((UUID) -> Void)?
    @State private var confirmSharing = false

    private var canSend: Bool {
        enabled && canSubmit && !sending && pendingTool == nil && !voice.active && !sync.reviewing && conflict == nil && (mode == .terminal || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var word: ComposerSuggestions.Word? {
        guard sync.shares(target), !sync.reviewing, focused, suggestions != nil, !sending else { return nil }
        var caret = draft.endIndex
        if let selection {
            guard case .selection(let range) = selection.indices, range.isEmpty,
                  range.lowerBound == draft.endIndex || draft.indices.contains(range.lowerBound) else { return nil }
            caret = range.lowerBound
        }
        return ComposerSuggestions.Word(draft, at: caret)
    }

    private func append(_ text: String) {
        draft += text
        selection = TextSelection(insertionPoint: draft.endIndex)
        focused = true
    }

    private func apply(_ tool: ComposerTool) {
        guard enabled, !sending,
              ComposerTool.available(draft: draft, mode: mode, agent: suggestions != nil).contains(tool) else { return }
        if tool == .keys { showKeys = true; return }
        if mode == .terminal {
            if let change = tool.edit(draft) { apply(change) }
        } else if pendingTool == nil {
            pendingTool = tool
        }
    }

    private func apply(_ change: ComposerReply) {
        guard let next = change.draft, let caret = change.caret, (0...next.utf16.count).contains(caret) else { return }
        draft = next
        selection = next.isEmpty ? nil : TextSelection(insertionPoint: String.Index(utf16Offset: caret, in: next))
        if !next.isEmpty { focused = true }
    }

    private func matches(_ suggestions: ComposerSuggestions, word: ComposerSuggestions.Word) -> some View {
        HStack(alignment: .top) {
            if suggestions.loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 40)
            } else if suggestions.items.isEmpty {
                Text(suggestions.notice ?? "No matches").font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(suggestions.items) { item in
                            Button {
                                guard self.word == word else { return }
                                let head = String(draft[..<word.range.lowerBound]) + item.insert
                                draft = head + draft[word.range.upperBound...]
                                selection = TextSelection(insertionPoint: draft.index(draft.startIndex, offsetBy: head.count))
                            } label: {
                                HStack {
                                    Image(systemName: item.symbol).frame(width: 26).foregroundStyle(.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(item.title).font(.subheadline.weight(.medium))
                                        if !item.detail.isEmpty {
                                            Text(item.detail).font(.caption).foregroundStyle(.secondary)
                                        }
                                    }.lineLimit(1).truncationMode(.middle)
                                }.frame(maxWidth: .infinity, minHeight: 48, alignment: .leading).contentShape(Rectangle())
                            }
                        }
                    }
                }.frame(height: CGFloat(min(3, suggestions.items.count)) * 48)
            }
            Button { dismissed = word } label: {
                Image(systemName: "xmark").frame(width: 40, height: 40)
            }.accessibilityLabel("Hide suggestions")
        }
        .buttonStyle(.plain).padding(.leading, 14).padding(5)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            VStack(spacing: 8) {
                if mode == .terminal && !voice.active {
                    Button {
                        if sync.sharingTerminal {
                            sync.stopSharing()
                            conflict = nil
                        } else { confirmSharing = true }
                    } label: {
                        Label(sync.sharingTerminal ? "Stop sharing terminal draft" : "Private input · Share draft…",
                              systemImage: sync.sharingTerminal ? "person.2.fill" : "lock.fill")
                    }
                    .font(.caption)
                    .disabled(sending || !enabled || !canSubmit || (!sync.sharingTerminal && !draft.isEmpty))
                    .confirmationDialog("Share terminal input with the Mac and other paired devices?",
                                        isPresented: $confirmSharing, titleVisibility: .visible) {
                        Button("Share this draft") { sync.startSharing(target, draft: draft) }
                    } message: {
                        Text("Everything you type will be visible before Return. Keep passwords and other secrets private.")
                    }
                }
                if sync.reviewing {
                    Button("Use reviewed draft") {
                        sync.reviewing = false
                        voice.failure = nil
                    }.font(.footnote)
                }
                if let conflict {
                    VStack {
                        Text("The Mac draft also changed. Choose which one to keep.")
                        HStack {
                            Button("Keep this draft") { sync.resolveConflict(with: conflict); self.conflict = nil }
                            Button("Use Mac draft") {
                                selection = nil
                                draft = conflict
                                sync.resolveConflict(with: conflict)
                                self.conflict = nil
                            }
                        }
                    }.font(.footnote)
                }
                if let failure = voice.failure {
                    HStack {
                        Text(failure).font(.footnote).foregroundStyle(.secondary)
                        Button("Dismiss") { voice.failure = nil }.font(.footnote)
                    }
                }
                if voice.active {
                    recording
                } else {
                    writing
                }
            }
        }
        .task(id: phase == .active && enabled && !sending && !sync.reviewing && conflict == nil) {
            if phase == .active && enabled && !sending && !sync.reviewing && conflict == nil { await synchronize() }
        }
        .onDisappear { voice.cancel(); sync.stopSharing() }
        .onChange(of: phase) { _, phase in
            if phase == .background { sync.stopSharing() }
            if phase == .background || (phase == .inactive && voice.phase == .listening) { voice.cancel() }
        }
        .onChange(of: enabled && canSubmit && !sending) { _, available in if !available { voice.cancel() } }
        .onChange(of: tool, initial: true) { _, next in
            if let next {
                tool = nil
                apply(next)
            }
        }
        .task(id: pendingTool) {
            guard let pendingTool else { return }
            defer { self.pendingTool = nil }
            let original = draft
            do {
                guard let result = try await suggestions?.edit(pendingTool, draft: original, target: target),
                      !Task.isCancelled, draft == original else { return }
                apply(result)
            } catch {
                if !Task.isCancelled { voice.failure = error.localizedDescription }
            }
        }
        .task(id: word) {
            if dismissed != word { dismissed = nil }
            await suggestions?.update(word, target: target)
        }
        .frame(maxWidth: 760)
        .padding(.horizontal, mode == .chat ? 16 : 14).padding(.top, 6)
        // Over the home indicator there is room enough.
        .padding(.bottom, focused || mode == .terminal ? 8 : 0)
    }

    /// Audio uploads and draft synchronization have independent lifetimes.
    /// Never echo an earlier snapshot over keystrokes entered during a read.
    private func synchronize() async {
        sync.select(target.run)
        while !Task.isCancelled {
            let recording = voice.phase == .listening ? voice.recordingID : nil
            let local = draft
            if (!voice.active && sync.shares(target) && !sync.reviewing && conflict == nil) || recording != nil {
                let changed = recording == nil && local != sync.lastSynced
                let previous = recording != nil ? voice.editBase : (changed ? sync.lastSynced : nil)
                let replacement = previous == nil ? nil : (recording == nil ? local : voice.preview)
                let request = InputRequest(target: target, recording: recording, previous: previous, replacement: replacement)
                do {
                    let value: String
                    if recording == nil { value = try await sync.exchange(request, using: input) }
                    else { value = try await input(request) }
                    try Task.checkCancellation()
                    if let recording {
                        if recording == voice.recordingID && voice.phase == .listening {
                            voice.receivePreview(value, acknowledging: replacement)
                        }
                    } else if !voice.active {
                        guard sync.merge(sent: local, current: draft, remote: value) else {
                            conflict = value
                            return
                        }
                        if draft == local && draft != value { selection = nil; draft = value }
                    }
                } catch {
                    if Task.isCancelled { return }
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            try? await Task.sleep(for: .milliseconds(voice.active ? 180 : 550))
        }
    }

    private var recording: some View {
        @Bindable var capture = voice
        return VStack(alignment: .leading, spacing: 4) {
            TextField("Listening…", text: $capture.preview, axis: .vertical)
                .lineLimit(1...6).disabled(voice.phase != .listening)
                .padding(.horizontal, 10).padding(.top, 8)
            HStack {
                Button("Cancel", systemImage: "xmark") { voice.cancel() }
                    .labelStyle(.iconOnly).frame(width: 40, height: 44)
                Image(systemName: "waveform").symbolEffect(.variableColor, isActive: voice.phase == .listening)
                Text(voice.phase == .finishing ? "Transcribing…" : "GPT-6.3 Astra")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                if voice.phase == .listening {
                    Button("Stop and edit", systemImage: "stop.circle") { voice.finish() }
                        .labelStyle(.iconOnly).font(.title2).frame(width: 40, height: 44)
                    Button("Stop and send", systemImage: "arrow.up.circle.fill") { voice.finish(send: true) }
                        .labelStyle(.iconOnly).font(.largeTitle).frame(width: 44, height: 44)
                } else { ProgressView().frame(width: 44) }
            }
        }
        .padding(8).glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    @ViewBuilder private var writing: some View {
        if let suggestions, let word, word != dismissed, suggestions.current == word {
            matches(suggestions, word: word)
        }
        if showKeys, let key {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 3) {
                    if suggestions != nil {
                        if draft.isEmpty { shortcut("/", "/", append) }
                        shortcut("@", draft.isEmpty ? "@" : " @", append)
                    }
                    shortcut("Esc", "\u{1b}", key)
                    shortcut("Tab", "\t", key)
                    shortcut("←", "\u{1b}[D", key)
                    shortcut("↑", "\u{1b}[A", key)
                    shortcut("↓", "\u{1b}[B", key)
                    shortcut("→", "\u{1b}[C", key)
                    shortcut("⌫", "\u{7f}", key)
                    shortcut("Ctrl C", "\u{3}", key)
                }
                .padding(4)
            }
            .glassEffect(.regular, in: .capsule).disabled(!enabled || !canSubmit || sending)
        }
        if mode == .chat { card } else { line }
    }

    /// The terminal's: a line, with the keys a phone's keyboard lacks beside it.
    private var line: some View {
        HStack(alignment: .bottom, spacing: 9) {
            keys
            HStack(alignment: .bottom, spacing: 4) {
                TextField(placeholder, text: $draft, selection: $selection)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .onSubmit { if canSend { send() } }
                .textFieldStyle(.plain).font(.body)
                .focused($focused).padding(.vertical, 8).padding(.leading, 11)
                .frame(minHeight: 38)
                // Keep the keyboard visible while the Mac acknowledges the send.
                .disabled(!enabled)
                microphone
                submit
            }
            .buttonStyle(.plain).padding(6)
            .glassEffect(.regular, in: .rect(cornerRadius: 25))
        }
    }

    private var keys: some View {
        Button {
            withAnimation(.snappy) { showKeys.toggle() }
        } label: {
            Image(systemName: showKeys ? "chevron.down" : "keyboard")
                .frame(width: 50, height: 50).glassEffect(.regular.interactive(), in: .circle)
        }
        .accessibilityLabel(showKeys ? "Hide terminal keys" : "Show terminal keys")
        .buttonStyle(.plain)
    }

    private var canTalk: Bool { !sending && pendingTool == nil && enabled && canSubmit && !sync.reviewing && conflict == nil }

    /// The chat's, as Alma's iPhone app has it: one card of glass, the words over a row of buttons.
    private var card: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField(placeholder, text: $draft, selection: $selection, axis: .vertical)
                .lineLimit(1...6).textFieldStyle(.plain).font(.body).focused($focused)
                .padding(.vertical, 7).padding(.leading, 12).padding(.trailing, 8).frame(minHeight: 36)
                // Keep the keyboard visible while the Mac acknowledges the send.
                .disabled(!enabled)
            HStack(spacing: 4) {
                Menu {
                    ComposerTools(draft: draft, mode: mode, agent: suggestions != nil, select: apply)
                } label: {
                    Image(systemName: "plus").font(.system(size: 19)).frame(width: 38, height: 38).contentShape(.rect)
                }
                .accessibilityLabel("Message options").disabled(sending || pendingTool != nil || !enabled)
                Spacer(minLength: 0)
                microphone
                if focused && draft.isEmpty {
                    Button { focused = false } label: {
                        Image(systemName: "keyboard.chevron.compact.down").frame(width: 38, height: 38)
                    }
                    .accessibilityLabel("Dismiss keyboard").foregroundStyle(.secondary)
                } else { submit }
            }
        }
        .buttonStyle(.plain).padding(8)
        .glassEffect(.regular, in: .rect(cornerRadius: 22))
    }

    private var microphone: some View {
        Button(action: talk) { Image(systemName: "mic").frame(width: 38, height: 38).contentShape(.rect) }
            .accessibilityLabel("Dictate with paired Mac").disabled(!canTalk)
    }

    private var submit: some View {
        Button(action: send) {
            ZStack {
                Circle().fill(Color.composerButton.opacity(canSend || sending ? 1 : 0.35))
                if sending {
                    ProgressView().controlSize(.small).tint(Color.composerButtonInk)
                } else {
                    Image(systemName: mode == .terminal ? "return" : "arrow.up").font(.system(size: 15, weight: .bold)).foregroundStyle(Color.composerButtonInk)
                }
            }.frame(width: 38, height: 38)
        }
        .accessibilityLabel(mode == .chat ? "Send message" : "Enter").disabled(!canSend)
    }

    /// Talks to the paired Mac; what it hears goes into the box, and on to the agent when told to send.
    private func talk() {
        focused = false
        let original = draft
        let shared = sync.shares(target)
        voice.start { frame in
            var frame = frame
            frame.target = target
            if mode == .terminal {
                frame.shareTerminal = shared
                frame.wantsSend = frame.action == .finish && voice.shouldSend
            }
            let reply = try await dictate(frame)
            try Task.checkCancellation()
            return frame.action == .finish ? voice.finalTranscript(reply) : reply
        } insert: { text in
            guard enabled, canSubmit, !sending else { return }
            if voice.requiresReview { sync.reviewing = true }
            var submit = voice.shouldSend
            if submit && shared {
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
            if draft != original || shared != sync.shares(target) { submit = false }
            append((draft.isEmpty || draft.last?.isWhitespace == true ? "" : " ") + text)
            guard submit, conflict == nil else { return }
            if mode == .terminal {
                if let id = voice.recordingID { sendDictation?(id) }
            } else { send() }
        }
    }

    private func shortcut(_ label: String, _ value: String, _ key: @escaping (String) -> Void) -> some View {
        Button(label) { key(value) }.buttonStyle(.plain).font(.subheadline.weight(.medium))
            .frame(minWidth: 36, minHeight: 36)
    }
}

private extension Color {
    /// Alma's send button, dark on light and light on dark.
    static let composerButton = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.776, green: 0.784, blue: 0.808, alpha: 1) : UIColor(red: 0.271, green: 0.278, blue: 0.306, alpha: 1) })
    static let composerButtonInk = Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.09, green: 0.094, blue: 0.106, alpha: 1) : .white })
}
