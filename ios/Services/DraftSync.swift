import Foundation
import Observation

/// Keep the last common text with the draft across view changes. A read may
/// race a keystroke, and an edit may be refused because the Mac also changed.
@MainActor @Observable final class DraftSync {
    typealias Input = @MainActor @Sendable (InputRequest) async throws -> String
    var reviewing = false

    func checkBeforeSending(_ original: String, target: InputTarget, using input: @escaping Input) async throws -> String? {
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
    // Keep its acknowledgement for the send behind it.
    private var edit: (text: String, task: Task<String, Error>)?
    private var generation = 0
    private var preserveUnsent = false
    var lastSynced = ""
    var run: String?

    /// Send can beat the next sync tick, including when the previous edit is still on the wire.
    func flushChat(_ text: String, target: InputTarget, using input: @escaping Input) async throws {
        let version = generation
        if let edit {
            let accepted = try await edit.task.value
            guard generation == version else { throw CancellationError() }
            if accepted == edit.text { lastSynced = accepted }
            self.edit = nil
        }
        try Task.checkCancellation()
        guard target.run == run else { throw CancellationError() }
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
            generation += 1
            self.run = run
            edit = nil
            preserveUnsent = false
            lastSynced = ""
        }
    }

    func exchange(_ request: InputRequest, using input: @escaping Input) async throws -> String {
        try Task.checkCancellation()
        let version = generation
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

extension RemoteServing {
    /// What a draft on `mac` is read and edited through.
    func draft(on mac: PairedMac) -> DraftSync.Input {
        { request in try await self.input(on: mac, request: request) }
    }
}
