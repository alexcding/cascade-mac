import SwiftUI

/// The preview belongs to this recording alone. Only the final result goes
/// through the ordinary composer edit path, so corrections never touch history.
struct DictationButton: View {
    static let identifier = "dictate-text"
    var terminal: TerminalSession?
    var insert: (@MainActor (String, Bool) async throws -> Void)?
    @State private var destination: TerminalSession.DraftDestination?
    @State private var capture = DictationCapture()
    @State private var open = false
    @State private var review = ""
    @State private var writing = false
    private var microphoneInUse: Bool { DictationService.shared.localMicrophoneInUse }
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button {
            guard !VoiceGuard.actingUnattended else { return }
            open = true
            review = ""
            guard !microphoneInUse else { return }
            destination = nil
            capture.start(exchange: DictationService.local, prepare: {
                guard let terminal else { return }
                let target = try await terminal.draftDestination()
                try Task.checkCancellation()
                destination = target
            }) { words in
                guard !microphoneInUse else { return }
                if terminal != nil || capture.requiresReview {
                    review = words
                    guard capture.shouldSend else { return }
                }
                try await deliver(words, send: capture.shouldSend)
                if capture.failure == nil { open = false }
            }
        } label: {
            Image(systemName: capture.active ? "waveform" : "mic")
                .font(.system(size: 15, weight: .medium))
                .frame(width: ComposerMetrics.control, height: ComposerMetrics.control)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Dictate text")
        .accessibilityLabel("Dictate text")
        .accessibilityIdentifier(Self.identifier)
        .popover(isPresented: $open) { panel }
        .onChange(of: open) { _, shown in if !shown { capture.cancel() } }
        .onChange(of: enabled) { _, available in if !available { dismiss() } }
        .onChange(of: microphoneInUse) { _, active in if active { dismiss() } }
        .onDisappear { dismiss() }
    }

    private func deliver(_ text: String, send: Bool) async throws {
        if let terminal {
            guard let destination else { throw PtyError.closed }
            try await terminal.deliverDraft(text, send: send, to: destination)
        } else {
            try await insert?(text, send)
        }
    }

    private func dismiss() {
        capture.cancel()
        open = false
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 12) {
            if microphoneInUse {
                Text("End the call or turn off Voice Control in the sidebar before dictating a draft.")
            } else if capture.active {
                @Bindable var live = capture
                HStack {
                    Image(systemName: "waveform").symbolEffect(.variableColor, isActive: capture.phase == .listening)
                    Text(capture.phase == .finishing ? "Transcribing with GPT-6.3 Astra…" : "GPT-6.3 Astra")
                    Spacer()
                }.font(.caption).foregroundStyle(.secondary)
                TextField(capture.status, text: $live.preview, axis: .vertical)
                    .lineLimit(1...6).disabled(capture.phase != .listening)
                    .accessibilityLabel("Live dictation")
            } else if !review.isEmpty {
                TextField("Review transcript", text: $review, axis: .vertical).lineLimit(1...6)
                if terminal != nil {
                    Text("Insert pastes one line. Press Return in Terminal to run it.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let failure = capture.failure {
                Text(failure).foregroundStyle(Theme.danger).textSelection(.enabled)
            }
            HStack {
                Button("Cancel", action: dismiss).keyboardShortcut(.cancelAction)
                Spacer()
                if capture.phase == .listening {
                    Button("Stop") { capture.finish() }.help("Stop and edit the draft")
                    Button("Send") { capture.finish(send: true) }
                        .buttonStyle(.borderedProminent).help("Stop recording and send")
                } else if capture.active {
                    ProgressView().controlSize(.small)
                } else if !review.isEmpty {
                    Button("Insert") {
                        let line = DictationCapture.singleLine(review)
                        guard !line.isEmpty, !writing else { return }
                        writing = true
                        Task {
                            defer { writing = false }
                            do { try await deliver(line, send: false); dismiss() }
                            catch { capture.failure = error.localizedDescription }
                        }
                    }.buttonStyle(.borderedProminent).disabled(writing)
                }
            }
        }
        .frame(width: 290, alignment: .leading).padding(14)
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
