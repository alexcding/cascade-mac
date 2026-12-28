import Foundation
import Observation

/// One edit buffer per live terminal and per surface. A terminal draft is
/// separate from raw PTY output, which may contain password prompts or menus.
@Observable @MainActor final class SessionInput {
    var text = "" {
        didSet { if oldValue != text { version = UUID() } }
    }
    private(set) var version = UUID()
    @ObservationIgnored weak var terminal: TerminalSession?
    @ObservationIgnored var pending: PendingSend?
    @ObservationIgnored private var sendingChat = false

    /// Only an explicit Send can consume the shared draft. A second device cannot send
    /// it again while the first is waiting for the agent, or clear a newer edit.
    func sendChat(_ expected: String, withFiles: Bool = false, submit: (UUID) async throws -> Void) async throws {
        guard !sendingChat, recording == nil, text == expected,
              withFiles || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DictationFailure("The Mac draft changed or is in use. Review Chat before sending.")
        }
        let submitted = version
        sendingChat = true
        defer { sendingChat = false }
        try await submit(submitted)
        if version == submitted { text = "" }
    }

    /// The draft over the terminal is on its way, or why it did not go.
    private(set) var sendingLine = false
    private(set) var lineError: String?

    /// Sends the terminal's shared draft to its prompt, and Return.
    func sendLine(to session: TerminalSession) {
        guard !sendingLine, !text.isEmpty else { return }
        let line = text, run = session.termID, submitted = version
        sendingLine = true
        lineError = nil
        Task {
            defer { sendingLine = false }
            do {
                guard run == session.termID else { throw PtyError.closed }
                let target = try await session.draftDestination()
                try await session.deliverDraft(line, send: true, to: target, sharedVersion: submitted)
                if text == line { text = "" }
            } catch { lineError = error.localizedDescription }
        }
    }

    struct PendingSend {
        let client: String
        let recording: UUID
        let target: InputTarget
        let destination: TerminalSession.DraftDestination
        let sharedVersion: UUID?
        let expires = ContinuousClock.now.advanced(by: .seconds(30))
    }

    func deliver(_ request: DictationSend, client: String) async throws {
        guard let pending, pending.client == client, pending.recording == request.recording,
              pending.target == request.target, request.target.mode == .terminal,
              request.shared == (pending.sharedVersion != nil), pending.expires > .now,
              let terminal, terminal.lineInput === self else {
            throw DictationFailure("The recording or terminal changed. Review the draft before sending.")
        }
        // Consume before suspension. A duplicated request can never type twice.
        self.pending = nil
        try await terminal.deliverDraft(request.line, send: true, to: pending.destination, sharedVersion: pending.sharedVersion)
        if let previous = pending.sharedVersion, version == previous { text = "" }
    }

    private var commonDraft = ""
    var recording: Recognition?
    private(set) var connected = false
    @ObservationIgnored private var expiry: Task<Void, Never>?

    func exchange(_ request: InputRequest) throws -> String {
        if request.target.mode == .terminal {
            guard request.shareTerminal == true else {
                throw DictationFailure("Terminal draft sharing is off.")
            }
            keepSharing()
        }
        if let replacement = request.replacement, request.previous == text {
            guard replacement.utf8.count <= 64 * 1024, !replacement.utf8.contains(0) else {
                throw DictationFailure("Draft is too large or contains invalid text.")
            }
            text = replacement
        }
        return text
    }

    /// Reconcile the first restored page just like a remount. If both sides
    /// wrote independently, keep both passages in the editable draft.
    func reconcile(_ restored: String) -> String {
        if restored != commonDraft, restored != text {
            if text == commonDraft || text.isEmpty {
                text = restored
            } else if !restored.isEmpty {
                text = restored + "\n" + text
            }
        }
        commonDraft = text
        return text
    }

    func keepSharing() {
        connected = true
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            self?.connected = false
            self?.text = ""
        }
    }

    func reset() {
        pending = nil
        version = UUID()
        expiry?.cancel()
        commonDraft = ""
        text = ""
        recording = nil
        connected = false
    }
}
