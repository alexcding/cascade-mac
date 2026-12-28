import Foundation
import Observation

/// Dictation into a terminal. A terminal's text field is its prompt, so the words are typed there as they are said
/// (`PromptDictation`). The check leaves them there; the arrow presses Return too. A key of the person's own ends the
/// dictation and leaves the words as they stand, and so does leaving the terminal (`TerminalPaneController`).
@Observable @MainActor final class TerminalDictation {
    let capture = DictationCapture()
    @ObservationIgnored private weak var session: TerminalSession?
    @ObservationIgnored private var prompt: PromptDictation?
    /// Words that could not be typed, told with the reason so they are not lost.
    @ObservationIgnored private var undelivered: String?
    @ObservationIgnored private var watching: Observing?

    init(session: TerminalSession) { self.session = session }
    isolated deinit { watching?.end() }

    /// A paired phone dictates here: one at a time.
    var mobile: Bool { session?.lineInput.recording != nil }

    func start() {
        guard let session, !capture.active else { return }
        undelivered = nil
        let before = prompt
        prompt = nil
        capture.onPreview = { [weak self] in self?.prompt?.show(DictationCapture.singleLine($0)) }
        // Nothing to type: no banner over the terminal for a mic opened by mistake.
        capture.onSilence = { [weak session] in session?.watchTyping(nil); return true }
        capture.start(exchange: DictationService.local, prepare: { [weak self, weak session] in
            // The last one may still be taking its words back.
            await before?.idle()
            guard let self, let session else { throw PtyError.closed }
            let target = try await session.draftDestination()
            try Task.checkCancellation()
            let prompt = PromptDictation(session: session, target: target)
            session.watchTyping { [weak self] in self?.capture.cancel(); prompt.stop() }
            self.prompt = prompt
        }) { [weak self, weak session] words in
            guard let self, let session else { throw PtyError.closed }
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
        watch()
    }

    /// Takes the words back from the prompt.
    func cancel() {
        capture.cancel()
        guard let prompt else { return }
        Task { [weak self] in
            try? await prompt.settle("")
            if let self, self.prompt === prompt, !capture.active { session?.watchTyping(nil) }
        }
    }

    /// Stops, and leaves the words as they stand.
    func end() {
        guard capture.active else { return }
        capture.cancel()
        prompt?.stop()
        session?.watchTyping(nil)
    }

    /// While it goes on: it ends when the terminal takes no words, or another has the microphone.
    private func watch() {
        watching?.end()
        watching = Observing(reading: { [weak self] in
            (active: self?.capture.active == true,
             free: self?.session?.takesWords == true && self?.mobile == false && !DictationService.shared.localMicrophoneInUse)
        }) { [weak self] now in
            guard let self else { return }
            guard now.active else { return ended() }
            if !now.free { end() }
        }
    }

    private func ended() {
        watching?.end()
        watching = nil
        if let failure = capture.failure {
            session?.showInputNotice([failure, undelivered.map { "“\($0)”" }].compactMap { $0 }.joined(separator: "\n"))
        }
    }
}
