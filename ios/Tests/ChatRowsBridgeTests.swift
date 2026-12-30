import Foundation
import Testing
@testable import Cascade

/// The rows the shared chat view draws; what they are is tested with the view (`crates/cascade-chat-view/src/output.rs`).
struct ChatRowsBridgeTests {
    private static func snapshot(streaming: Bool = false) -> String {
        let end = streaming ? "null" : #""2026-10-05T10:01:00.000Z""#
        return """
        {"snapshotSequence":1,"thread":{"id":"t","projectId":"p","title":"T","createdAt":"2026-10-05T10:00:00.000Z","updatedAt":"2026-10-05T10:01:00.000Z",
        "modelSelection":{"provider":"claudeAgent","model":"opus"},"runtimeMode":"approval-required","interactionMode":"default","proposedPlans":[],"checkpoints":[],
        "latestTurn":{"turnId":"one","state":"\(streaming ? "running" : "completed")","requestedAt":"2026-10-05T10:00:00.000Z","startedAt":"2026-10-05T10:00:00.000Z","completedAt":\(end),"assistantMessageId":"a"},
        "session":{"threadId":"t","status":"\(streaming ? "running" : "ready")","providerName":"claudeAgent","runtimeMode":"approval-required","activeTurnId":\(streaming ? #""one""# : "null"),"lastError":null,"updatedAt":"2026-10-05T10:01:00.000Z"},
        "messages":[
        {"id":"u","role":"user","text":"Run it","attachments":[],"turnId":null,"streaming":false,"createdAt":"2026-10-05T10:00:00.000Z","updatedAt":"2026-10-05T10:00:00.000Z"},
        {"id":"a","role":"assistant","text":"It **passes**.","turnId":"one","streaming":\(streaming),"createdAt":"2026-10-05T10:00:50.000Z","updatedAt":"2026-10-05T10:01:00.000Z"}],
        "activities":[{"id":"x","kind":"tool.completed","tone":"tool","summary":"Command run","turnId":"one","sequence":1,"createdAt":"2026-10-05T10:00:10.000Z",
        "payload":{"itemType":"command_execution","status":"completed","title":"Command run","detail":"Bash: npm test","data":{"toolCallId":"c","toolName":"Bash","input":{"command":"npm test"}}}}]}}
        """
    }

    @Test func readsAChat() async {
        let rows = ChatRowsBridge()
        #expect(await rows.load(Self.snapshot(), revision: "1", of: "t") != nil)
        #expect(await rows.toggle("run:~tool:c", of: "t") != nil)
        #expect(await rows.toggle("run:~tool:c", of: "another") == nil)
    }

    /// A short row, as a task's transcript has them: what is in it is asked for once it is opened, and by the row again when it did not come.
    @Test @MainActor func aStepIsReadAsItIsOpened() async throws {
        let id = "steps-\(UUID().uuidString)"
        let short = Self.snapshot().replacingOccurrences(of: #""input":{"command":"npm test"}"#, with: #""input":{"description":"Test"},"more":true"#)
        #expect(await ChatRowsBridge.shared.load(short, revision: "1", of: id) != nil)
        _ = await ChatRowsBridge.shared.toggle("run:~tool:c", of: id)
        var asked: [String] = [], shown = 0, fails = true
        let steps = ChatSteps { step in
            asked.append(step)
            if fails { throw RemoteError(message: "no") }
            return #"{"status":"completed","data":{"toolName":"Bash","input":{"command":"npm test"}}}"#
        }
        func ask() async throws {
            await steps.ask(for: id) { made in Task { if await made() != nil { shown += 1 } } }
            try await Task.sleep(for: .milliseconds(300))
        }
        try await ask()
        #expect(asked.isEmpty, "a row that is not opened asks for nothing")
        _ = await ChatRowsBridge.shared.toggle("~tool:c", of: id)
        try await ask()
        #expect(asked == ["c"] && shown == 1, "it says that it did not come")
        try await ask()
        #expect(asked == ["c"], "and is not asked for by itself")
        fails = false
        _ = await ChatRowsBridge.shared.toggle("again:c", of: id)
        try await ask()
        #expect(asked == ["c", "c"] && shown == 2)
        await ChatRowsBridge.shared.forget(id)
    }

    @Test func whatCannotBeReadIsTheWebPages() async {
        #expect(await ChatRowsBridge().load("{}", revision: "1", of: "t") == nil)
    }

    @Test func theAppHasTheChatView() throws {
        let frameworks = try #require(Bundle.main.privateFrameworksPath)
        #expect(FileManager.default.fileExists(atPath: frameworks + "/CascadeChatView.framework/CascadeChatView"))
    }
}
