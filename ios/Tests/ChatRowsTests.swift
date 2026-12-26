import Foundation
import Testing
@testable import Cascade

/// The rows the shared chat view draws, made of a snapshot by the script the Mac's page is built with.
struct ChatRowsTests {
    private struct Row: Decodable, Equatable { let id: String, kind: String; var text: String?, toggle: String?, live: Bool? }

    private func rows(_ json: String?) throws -> [Row] { try JSONDecoder().decode([Row].self, from: Data(#require(json).utf8)) }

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

    @Test func readsAChatAndOpensItsWork() async throws {
        let script = ChatRows(script: ChatRows.bundled)
        let shut = try rows(await script.load(Self.snapshot()))
        #expect(shut.first { $0.kind == "user" }?.text == "Run it")
        #expect(shut.first { $0.kind == "text" }?.text == "It **passes**.")
        let key = try #require(shut.compactMap(\.toggle).first)
        let open = try rows(await script.toggle(key))
        #expect(open.count > shut.count)
        #expect(try rows(await script.toggle(key)) == shut)
    }

    @Test func aReplyBeingWrittenIsLive() async throws {
        let rows = try rows(await ChatRows(script: ChatRows.bundled).load(Self.snapshot(streaming: true)))
        #expect(rows.first { $0.kind == "text" }?.live == true)
    }

    @Test func whatCannotBeReadIsTheWebPages() async {
        #expect(await ChatRows(script: nil).load(Self.snapshot()) == nil)
        #expect(await ChatRows(script: ChatRows.bundled).load("{}") == nil)
    }

    @Test func theAppHasTheChatView() throws {
        let frameworks = try #require(Bundle.main.privateFrameworksPath)
        #expect(FileManager.default.fileExists(atPath: frameworks + "/CascadeChatView.framework/CascadeChatView"))
    }
}
