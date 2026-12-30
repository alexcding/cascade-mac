import Foundation
import Observation

/// One edit buffer per live terminal and per surface. A terminal draft is
/// separate from raw PTY output, which may contain password prompts or menus.
@Observable @MainActor final class SessionInput {
    var text = "" {
        didSet {
            guard oldValue != text else { return }
            (version, fresh, change, gone) = (UUID(), false, Self.after(change), text.isEmpty ? oldValue : nil)
            if let kept { text.isEmpty ? kept.store.removeObject(forKey: kept.key) : kept.store.set(text, forKey: kept.key) }
        }
    }
    /// Numbers the edits of `text`, for every screen to know the last. It is the time of each, so it grows over a start of the app too.
    private(set) var change = SessionInput.after(0)
    @ObservationIgnored private var gone: String?
    var shared: SharedDraft { SharedDraft(text: text, n: change, gone: gone) }
    private static func after(_ last: Double) -> Double { max(last + 1, (Date().timeIntervalSince1970 * 1000).rounded(.down)) }
    @ObservationIgnored private var kept: (key: String, store: UserDefaults)?

    /// The session's draft is kept under `key`, where its message box looks for it: it is here with no box on screen as well.
    func keep(under key: String, in store: UserDefaults = .standard) {
        kept = nil
        if text.isEmpty { text = store.string(forKey: key) ?? "" }
        commonDraft = text
        kept = (key, store)
    }
    /// Nothing was ever written here: this app has just started, and the session may be older than it. An empty draft then
    /// says nothing of one a device still has.
    @ObservationIgnored private var fresh = true
    private(set) var version = UUID()
    @ObservationIgnored weak var terminal: TerminalSession?
    @ObservationIgnored var pending: PendingSend?
    @ObservationIgnored private var sendingChat = false

    /// Only an explicit Send can consume the shared draft. A second device cannot send
    /// it again while the first is waiting for the agent, or clear a newer edit.
    ///
    /// `was`: what the device that sends it knows the draft to have been. It need not have brought its last words here first,
    /// and a draft that is none of its own is the Mac's, which stays. The first is what it last knew it to be: a message that
    /// was here and is not has been sent, or thrown away, since. Nil is a device that knows of no such thing.
    func sendChat(_ expected: String, withFiles: Bool = false, was: [String]? = nil, submit: (UUID) async throws -> Void) async throws {
        let gone = text.isEmpty && !expected.isEmpty && was?.first == expected
        guard !sendingChat, recording == nil, text == expected || was != nil && !gone,
              withFiles || !expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DictationFailure("The Mac draft changed or is in use. Review Chat before sending.")
        }
        let submitted = version
        sendingChat = true
        defer { sendingChat = false }
        let shared = ([expected] + (was ?? [])).contains(text)
        try await submit(submitted)
        fresh = false
        if shared && version == submitted || was != nil && ([expected] + (was ?? [])).contains(text) { text = "" }
    }

    /// The draft as a device has it, where this app has started since and lost it.
    func restore(_ draft: String) {
        guard fresh, !draft.isEmpty, draft.utf8.count <= 64 * 1024, !draft.utf8.contains(0) else { return }
        text = draft
    }

    /// Waits until the draft is not `seen`, for a device that shows it as it is written.
    func changed(from seen: String, within wait: Duration) async {
        let until = ContinuousClock.now + wait
        while text == seen, .now < until, !Task.isCancelled {
            await waitForChange(until: until) { _ = text }
        }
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
        if let replacement = request.replacement, request.previous == text || (fresh || request.numbered == true) && request.target.mode == .chat {
            guard replacement.utf8.count <= 64 * 1024, !replacement.utf8.contains(0) else {
                throw DictationFailure("Draft is too large or contains invalid text.")
            }
            text = replacement
        }
        return text
    }

    /// The box and the draft are made the same, by whichever changed since they last were: the box's, when both did.
    func reconcile(_ page: String) -> String {
        if page != commonDraft, page != text { text = page }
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
        let kept = kept
        self.kept = nil
        text = ""
        recording = nil
        connected = false
        fresh = true
        commonDraft = ""
        if let kept { keep(under: kept.key, in: kept.store) }
    }
}
