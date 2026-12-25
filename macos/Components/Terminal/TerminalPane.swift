import SwiftUI
import GhosttyTerminal

/// The emulator surface, full-bleed. Failures draw *over* it rather than above it, so the
/// terminal keeps one size — and therefore one PTY geometry — no matter what state it is in.
struct TerminalPane: View {
    let session: TerminalSession
    /// The safe-area edges its surface reaches into: all of them in the main column, none in the
    /// context pane, whose tab strip sits in the title-bar zone.
    var safeAreaEdges: Edge.Set = .all
    private var model: TerminalPaneViewModel { session.presentation }
    /// Show all current messages together. `dismissNotice`
    /// hides this banner without clearing `error`/`styleError` themselves; a new error or
    /// style issue (a changed value, not just a re-set) shows it again.
    private var notice: String? {
        guard !session.noticeDismissed else { return nil }
        let messages = [session.error, session.styleError, session.inputNotice].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    var body: some View {
        TerminalSurfaceView(context: session.surface)
            .id(session.surfaceGeneration)
            .allowsHitTesting(session.ready)
            .frame(maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
            .background(.background, ignoresSafeAreaEdges: safeAreaEdges)
            .overlay(alignment: .top) { if let notice { banner(notice) } }
            .overlay(alignment: .topTrailing) {
                if session.ready, notice == nil, !session.coveredByChat {
                    DictationButton(terminal: session)
                    .id(session.surfaceGeneration)
                    .disabled(session.lineInput.recording != nil)
                    .glassEffect(.regular, in: .circle).padding(8)
                }
            }
            // Leave the shell prompt at the foot of the terminal visible.
            .overlay(alignment: .topTrailing) {
                if !session.coveredByChat, session.ready, notice == nil {
                    TerminalInputField(session: session, input: session.lineInput)
                        .frame(maxWidth: 520)
                        .padding(.trailing, ComposerMetrics.control + 12)
                }
            }
            .onAppear(perform: model.appear)
            .onDisappear(perform: model.disappear)
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification), perform: model.windowOcclusionChanged)
            .task { await model.start() }
    }


    /// Dismissible: a failure that has already been read must not keep covering output.
    /// Dismissing only hides this banner — it does not clear the underlying error.
    private func banner(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Theme.danger)
            Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: session.dismissNotice) {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.textSecondary)
            .accessibilityLabel(String(localized: "Dismiss"))
        }
        .font(Theme.Typography.emptyHint)
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Theme.dangerBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.border, lineWidth: Theme.Size.hairline))
        .padding(10)
    }
}

/// Only the unsent line is synchronized. Shell output continues to use the PTY.
private struct TerminalInputField: View {
    let session: TerminalSession
    @Bindable var input: SessionInput
    @State private var writing = false
    @State private var error: String?

    var body: some View {
        if input.connected || !input.text.isEmpty || input.recording != nil {
            VStack(alignment: .leading) {
                if let recording = input.recording {
                    MobileDictationField(recording: recording)
                } else {
                    HStack {
                        TextField("Shared terminal draft", text: $input.text).textFieldStyle(.plain)
                            .onSubmit(submit)
                        Button("Send", systemImage: "arrow.up.circle.fill", action: submit)
                            .labelStyle(.iconOnly).disabled(writing || input.text.isEmpty)
                    }
                }
                if let error { Text(error).font(.caption).foregroundStyle(Theme.danger) }
            }.padding(12).glassEffect(.regular, in: .rect(cornerRadius: 16)).padding(12)
        }
    }

    private func submit() {
        guard !writing, !input.text.isEmpty else { return }
        let line = input.text, run = session.termID, version = input.version
        writing = true
        error = nil
        Task {
            defer { writing = false }
            do {
                guard run == session.termID else { throw PtyError.closed }
                let target = try await session.draftDestination()
                try await session.deliverDraft(line, send: true, to: target, sharedVersion: version)
                if input.text == line { input.text = "" }
            } catch { self.error = error.localizedDescription }
        }
    }
}
