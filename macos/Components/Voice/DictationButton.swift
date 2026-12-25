import SwiftUI

/// The mic of a message box. What is said is written in the box itself (`ComposerDictation`), and while
/// it listens `DictationStrip` stands in the row: nothing opens over the box.
struct DictationButton: View {
    /// Every control of dictation's has an identifier that begins with this: they are the person's alone.
    static let identifier = "dictate-text"
    /// Voice control or a call has the microphone.
    static var microphoneInUse: Bool { DictationService.shared.localMicrophoneInUse }
    let start: () -> Void

    var body: some View {
        let taken = Self.microphoneInUse
        Button {
            guard !VoiceGuard.actingUnattended else { return }
            start()
        } label: {
            Image(systemName: "mic")
                .font(.system(size: 15, weight: .medium))
                .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(taken)
        .help(taken ? "End the call or turn off Voice Control in the sidebar to dictate." : "Dictate text")
        .accessibilityLabel("Dictate text")
        .accessibilityIdentifier(Self.identifier)
    }
}

/// What stands in the row while the microphone is on: a cross that takes the words back, the voice as a
/// wave, and a check that keeps them.
struct DictationStrip: View {
    let capture: DictationCapture
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            control("xmark", "Cancel dictation", "cancel", action: cancel)
            DictationWaveView(capture: capture)
                .frame(minWidth: 60, idealWidth: 120, maxWidth: .infinity).frame(height: 22)
            if capture.phase == .listening {
                control("checkmark", "Stop and keep the text", "keep") { capture.finish() }
            } else {
                ProgressView().controlSize(.small)
                    .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                    .help(capture.phase == .finishing ? "Transcribing…" : "Preparing dictation…")
            }
        }
    }

    private func control(_ symbol: String, _ label: LocalizedStringKey, _ name: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
        .accessibilityIdentifier("\(DictationButton.identifier)-\(name)")
    }
}

/// The voice as it is said, the newest at the trailing edge and moving off to the leading one.
private struct DictationWaveView: View {
    let capture: DictationCapture
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private static let bar: CGFloat = 2, step: CGFloat = 4

    var body: some View {
        let wave = capture.wave, listening = capture.phase == .listening
        TimelineView(.animation(paused: !listening || reduceMotion)) { timeline in
            Canvas { context, size in
                // A piece of sound brings several bars: each comes in at its own time.
                let behind = listening && !reduceMotion ? wave.behind(at: timeline.date) : 0
                let hidden = Int(behind.rounded(.up)), part = CGFloat(behind.rounded(.up) - behind)
                for place in 0...Int(size.width / Self.step) + 1 {
                    let index = wave.bars.count - 1 - hidden - place
                    let level = wave.bars.indices.contains(index) ? CGFloat(wave.bars[index]) : 0
                    let height = max(Self.bar, level * size.height)
                    let x = size.width - Self.bar - (CGFloat(place) + part) * Self.step
                    let rect = CGRect(x: x, y: (size.height - height) / 2, width: Self.bar, height: height)
                    context.fill(Path(roundedRect: rect, cornerRadius: Self.bar / 2),
                                 with: level > 0 ? .foreground : .style(.tertiary))
                }
            }
        }
        .opacity(listening ? 1 : 0.4)
        .accessibilityElement()
        .accessibilityLabel(listening ? "Listening" : "Transcribing…")
        .accessibilityIdentifier("\(DictationButton.identifier)-wave")
    }
}

/// Why a dictation ended short, under the text it was for.
struct DictationFailureLine: View {
    let dictation: ComposerDictation

    var body: some View {
        if let failure = dictation.failure {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(failure).foregroundStyle(Theme.danger).textSelection(.enabled)
                Button { dictation.clearFailure() } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Dismiss")
            }
            .font(.system(size: 12))
        }
    }
}

/// The arrow while dictating: stops, and sends what was said once its last words are written.
struct DictationSendButton: View {
    let capture: DictationCapture

    var body: some View {
        let sending = capture.phase == .finishing && capture.shouldSend
        ComposerStartButton(enabled: capture.phase != .preparing && capture.sendable && !sending, busy: sending,
                            label: String(localized: "Send"), identifier: "\(DictationButton.identifier)-send") {
            capture.finish(send: true)
        }
    }
}

extension View {
    /// Dictation ends with the box it writes in: when the box goes, shows another message, or takes no
    /// text, and when a call or voice control takes the microphone. What was said stays written.
    func dictationEnds(_ dictation: ComposerDictation, enabled: Bool) -> some View {
        background {
            Color.clear
                .onChange(of: enabled && !DictationButton.microphoneInUse) { _, free in if !free { dictation.drop() } }
                .onDisappear { dictation.drop() }
                .id(ObjectIdentifier(dictation))
        }
    }
}

/// The mic at a terminal's bottom trailing corner. A terminal's text field is its prompt, so the words are
/// typed there as they are said (`PromptDictation`). The check leaves them there; the arrow presses Return
/// too. A key of the person's own ends the dictation and leaves the words as they stand.
struct TerminalDictation: View {
    let session: TerminalSession
    @State private var capture = DictationCapture()
    @State private var prompt: PromptDictation?
    /// Words that could not be typed, told with the reason so they are not lost.
    @State private var undelivered: String?

    var body: some View {
        HStack(spacing: 0) {
            if capture.active {
                DictationStrip(capture: capture, cancel: cancel).frame(width: 220)
                DictationSendButton(capture: capture).padding(.leading, 4)
            } else {
                DictationButton(start: start).disabled(mobile)
            }
        }
        .padding(capture.active ? 2 : 0)
        .glassEffect(.regular, in: .capsule)
        .onChange(of: capture.active) { _, active in
            guard !active, let failure = capture.failure else { return }
            session.showInputNotice([failure, undelivered.map { "“\($0)”" }].compactMap { $0 }.joined(separator: "\n"))
        }
        .onChange(of: DictationButton.microphoneInUse || mobile) { _, taken in if taken { end() } }
        .onDisappear(perform: end)
    }

    /// A paired phone dictates here: one at a time.
    private var mobile: Bool { session.lineInput.recording != nil }

    private func start() {
        undelivered = nil
        let before = prompt
        prompt = nil
        capture.onPreview = { prompt?.show(DictationCapture.singleLine($0)) }
        // Nothing to type: no banner over the terminal for a mic opened by mistake.
        capture.onSilence = { session.watchTyping(nil); return true }
        capture.start(exchange: DictationService.local, prepare: {
            // The last one may still be taking its words back.
            await before?.idle()
            let target = try await session.draftDestination()
            try Task.checkCancellation()
            let prompt = PromptDictation(session: session, target: target)
            session.watchTyping { capture.cancel(); prompt.stop() }
            self.prompt = prompt
        }) { words in
            do {
                guard let prompt else { throw PtyError.closed }
                if !capture.shouldSend { try await prompt.settle(words) }
                // Or pressed while they were being typed.
                if capture.shouldSend { try await prompt.settle(words, send: true) }
                session.watchTyping(nil)
            } catch {
                if prompt?.typed != words { undelivered = words }
                throw error
            }
        }
    }

    /// Takes the words back from the prompt.
    private func cancel() {
        capture.cancel()
        guard let prompt else { return }
        Task {
            try? await prompt.settle("")
            if self.prompt === prompt, !capture.active { session.watchTyping(nil) }
        }
    }

    /// Stops, and leaves the words as they stand.
    private func end() {
        guard capture.active else { return }
        capture.cancel()
        prompt?.stop()
        session.watchTyping(nil)
    }
}

struct MobileDictationField: View {
    @Bindable var recording: Recognition
    var body: some View {
        HStack {
            Image(systemName: "iphone")
            TextField("Dictating on mobile…", text: $recording.text, axis: .vertical)
                .lineLimit(1...5).disabled(!recording.ready)
        }
        .accessibilityLabel("Mobile dictation")
    }
}
