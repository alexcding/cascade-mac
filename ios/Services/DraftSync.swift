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
        guard remote == original || offered.contains(remote) else { return remote }
        lastSynced = remote
        edit = nil
        return nil
    }

    // An edit already on the wire may commit even when its view disappears.
    // Keep its acknowledgement for the send behind it.
    private var edit: (text: String, task: Task<String, Error>)?
    /// What was written to the Mac since the two were last known to be the same. An answer may be lost, or its view gone, with
    /// the edit made all the same: what the Mac has then is this device's own, no change of the Mac's.
    private var offered = [String]()
    private var generation = 0
    private var preserveUnsent = false
    var lastSynced = ""
    var run: String?

    /// An edit on its way has come, or is lost: made after the message was sent, it would leave its text in the Mac's box.
    func settle() async { _ = try? await edit?.task.value }

    /// What the Mac's draft may be of this device's, for the Mac to tell it from its own. On a bad network each edit tried is
    /// a whole draft more, and the Mac takes a message of 160 KB with all of them: the latest go, as the likeliest it has.
    func known(beside text: String) -> [String] {
        var room = 100 * 1024 - text.utf8.count - lastSynced.utf8.count
        let latest = offered.reversed().prefix(32).prefix { edit in
            room -= edit.utf8.count
            return room >= 0
        }
        return [lastSynced] + latest
    }

    /// `local`, and where its caret is then, with the Mac's edit made in it too: both changed the text they last had in
    /// common, in different places. Nil where the two meet, which is for the person to settle.
    func join(_ local: String, caret: Int?, with remote: String) -> (text: String, caret: Int?)? {
        guard !preserveUnsent else { return nil }
        let base = Array(lastSynced)
        let here = Edit(from: base, to: Array(local)), there = Edit(from: base, to: Array(remote))
        guard !here.isNone else { return (remote, nil) }
        guard !there.isNone else { return (local, caret) }
        guard here.range.upperBound < there.range.lowerBound || there.range.upperBound < here.range.lowerBound else { return nil }
        let (first, second) = here.range.lowerBound < there.range.lowerBound ? (here, there) : (there, here)
        let text = String(base[..<first.range.lowerBound] + first.text + base[first.range.upperBound..<second.range.lowerBound] + second.text
            + base[second.range.upperBound...])
        guard var caret else { return (text, nil) }
        // Where the Mac's edit ends in the draft here.
        let units = { (characters: ArraySlice<Character>) in String(characters).utf16.count }
        let moved = here.range.lowerBound < there.range.lowerBound ? units(here.text[...]) - units(base[here.range]) : 0
        let start = units(base[..<there.range.lowerBound]) + moved, end = start + units(base[there.range]), written = units(there.text[...])
        if caret >= end { caret += written - (end - start) } else if caret > start { caret = start + written }
        return (text, caret)
    }

    /// What stays of `local` where the Mac's draft is gone. What both had was sent from there, or thrown away, and only what
    /// was added to it here since is new. One changed here otherwise is a text of its own.
    func rest(of local: String) -> String {
        guard !preserveUnsent, !lastSynced.isEmpty else { return local }
        let here = Edit(from: Array(lastSynced), to: Array(local))
        return here.range.isEmpty ? String(here.text.drop(while: \.isWhitespace)) : local
    }

    /// The Mac's text is what the next edit is made to.
    func joined(with remote: String) {
        lastSynced = remote
        offered = []
        edit = nil
    }

    /// The one stretch of a text that another differs in.
    private struct Edit {
        let range: Range<Int>
        let text: [Character]
        var isNone: Bool { range.isEmpty && text.isEmpty }

        init(from old: [Character], to new: [Character]) {
            var start = 0, end = 0
            while start < old.count, start < new.count, old[start] == new[start] { start += 1 }
            while end < old.count - start, end < new.count - start, old[old.count - 1 - end] == new[new.count - 1 - end] { end += 1 }
            range = start..<(old.count - end)
            text = Array(new[start..<(new.count - end)])
        }
    }

    /// A Mac too old for `known` sends only the draft it has: this one is brought there first. Send can beat the sync,
    /// including when the previous edit is still on the wire.
    func flushChat(_ text: String, target: InputTarget, using input: @escaping Input) async throws {
        let version = generation
        if let edit {
            // One that failed may still have been made: the edit below finds out.
            let accepted = try? await edit.task.value
            guard generation == version else { throw CancellationError() }
            if accepted == edit.text { lastSynced = edit.text }
            self.edit = nil
        }
        try Task.checkCancellation()
        guard target.run == run else { throw CancellationError() }
        if lastSynced != text {
            var actual = try await exchange(.init(target: target, previous: lastSynced, replacement: text), using: input)
            if actual != text, offered.contains(actual) {
                actual = try await exchange(.init(target: target, previous: actual, replacement: text), using: input)
            }
            edit = nil
            guard actual == text else {
                throw RemoteError(message: "The Mac draft changed. Review both drafts before sending.")
            }
            lastSynced = actual
            offered = []
        }
    }

    /// The Mac cleared this version on delivery. Another edit may already have taken its place.
    func chatSent() {
        generation += 1
        edit = nil
        preserveUnsent = false
        lastSynced = ""
        offered = []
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
        offered = []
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
            offered = []
        }
    }

    func exchange(_ request: InputRequest, using input: @escaping Input) async throws -> String {
        try Task.checkCancellation()
        let version = generation
        let response: String
        if let replacement = request.replacement {
            let task = Task { try await input(request) }
            edit = (replacement, task)
            offered.removeAll { $0 == replacement }
            offered.append(replacement)
            response = try await task.value
        } else {
            response = try await input(request)
        }
        guard version == generation else { throw CancellationError() }
        return response
    }

    /// The Mac has an earlier text of this device's. The next edit is made to that, and the draft here stands.
    func isBehind(sent: String, remote: String) -> Bool {
        guard remote != sent, remote != lastSynced, offered.contains(remote) else { return false }
        lastSynced = remote
        edit = nil
        return true
    }

    func merge(sent: String, current: String, remote: String) -> Bool {
        guard remote == sent || remote == current || (!preserveUnsent && sent == lastSynced && current == sent) else {
            return false
        }
        preserveUnsent = false
        lastSynced = remote
        offered = []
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
