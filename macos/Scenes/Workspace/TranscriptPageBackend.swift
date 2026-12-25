import Foundation
import WebKit

/// A terminal session's conversation as the chat page reads it. The page is handed the
/// transcript as a thread (`GET /api/agent/transcript?format=thread`), and may answer the tool
/// approval or the questions the agent waits on, which go to `POST /api/agent/permission`. Its reads of the
/// worktree (`ChatFileAccess.folderMethods`, for file-reference previews) go to the chat backend
/// with the worktree as their folder and no thread, since the transcript's is not a chat it has.
/// Its composer's requests (`composerMethods`, a message to send, Stop) go to the chat, which types
/// into the terminal (`TranscriptChatModel.composerRequest`). Anything else it asks is refused as
/// unavailable, since the conversation is the terminal's.
struct TranscriptPageBackend: ChatPageBackend {
    /// `{snapshotSequence, thread}` read afresh, or null for a session with no transcript.
    let read: @Sendable () async throws -> JSONValue
    /// An approval's request id and the decision as the page words it (`accept`, `acceptForSession`,
    /// `decline`, `cancel`); answers with the dispatch's `{sequence}`.
    let respond: @Sendable (_ requestID: String, _ decision: String) async throws -> JSONValue
    /// A question's request id and the page's answers, each question's picks by its id, or none
    /// for its Cancel; answers as `respond` does. Nil refuses them.
    var answer: (@Sendable (_ requestID: String, _ answers: [String: [String]]) async throws -> JSONValue)?
    /// The session's worktree, the folder the page's reads are confined to.
    var worktree = ""
    /// The chat backend's RPC, for those reads; nil refuses them.
    var files: (@Sendable (_ method: String, _ params: JSONValue) async throws -> JSONValue)?

    /// The composer's requests, and the thread commands it dispatches under their types; nil
    /// refuses them.
    var compose: (@Sendable (_ method: String, _ params: JSONValue) async throws -> JSONValue)?

    static let composerMethods: Set<String> = [
        "attachments.save", "provider.getComposerCapabilities", "provider.listCommands", "terminal.returnedTaken", "terminal.dismissError",
    ]
    static let composerCommands: Set<String> = ["thread.turn.start", "thread.turn.interrupt"]

    static var unavailable: ChatRPCError {
        ChatRPCError(message: String(localized: "This conversation is continued from its terminal."), code: "unavailable")
    }

    /// What `POST /api/agent/permission` takes for one of the page's decisions; nil for none it knows.
    /// "Always allow" is the prompt's own lasting allow, which the backend knows.
    static func decision(_ decision: String?) -> String? {
        switch decision {
        case "accept": "allow"
        case "acceptForSession": "allow-lasting"
        case "decline", "cancel": "deny"
        default: nil
        }
    }

    /// The page's answers as the backend takes them: each question's picks, or what was written
    /// instead, by the question's id; a question left unanswered is left out. The empty answer the
    /// page's Cancel sends is none; answers that are all blank are not answers, nor a Cancel: nil,
    /// as for what is not answers at all.
    static func answers(_ value: JSONValue?) -> [String: [String]]? {
        guard let object = value?.object else { return nil }
        if object.isEmpty { return [:] }
        var answers: [String: [String]] = [:]
        for (id, answer) in object {
            let picks = answer.string.map { [$0] } ?? answer.array?.compactMap(\.string) ?? []
            let kept = picks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !kept.isEmpty { answers[id] = kept }
        }
        return answers.isEmpty ? nil : answers
    }

    func call(_ method: String, params: JSONValue) async throws -> JSONValue {
        switch method {
        case "orchestration.getThreadDetailSnapshot":
            return try await read()
        case "orchestration.dispatchCommand":
            let command = params["command"]
            if let type = command?["type"]?.string, Self.composerCommands.contains(type), let command, let compose {
                return try await compose(type, command)
            }
            if command?["type"]?.string == "thread.user-input.respond" {
                guard let answer, let id = command?["requestId"]?.string, !id.isEmpty,
                      let answers = Self.answers(command?["answers"])
                else { throw ChatRPCError(message: String(localized: "The answer was not understood."), code: "invalid") }
                return try await answer(id, answers)
            }
            guard command?["type"]?.string == "thread.approval.respond" else { throw Self.unavailable }
            guard let id = command?["requestId"]?.string, !id.isEmpty,
                  let decision = command?["decision"]?.string, Self.decision(decision) != nil
            else { throw ChatRPCError(message: String(localized: "The answer was not understood."), code: "invalid") }
            return try await respond(id, decision)
        case _ where Self.composerMethods.contains(method):
            guard let compose else { throw Self.unavailable }
            return try await compose(method, params)
        case _ where ChatFileAccess.folderMethods.contains(method):
            guard let files, !worktree.isEmpty, case .object(var object) = params else { throw Self.unavailable }
            object["threadId"] = nil
            object["cwd"] = .string(worktree)
            return try await files(method, .object(object))
        default:
            throw Self.unavailable
        }
    }

    /// None: the session's CLI is picked by the session, not in the page.
    func providers() async throws -> JSONValue { [] }
    func snapshot(threadID: String) async throws -> JSONValue { try await read() }
}
