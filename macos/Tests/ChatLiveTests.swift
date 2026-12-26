import AppKit
import Foundation
import XCTest
@testable import Cascade

/// A chat from New Task's form against the real backend linked in this process and the real default agent, with `chat-thread`
/// events told to the chat as the app tells them (`AppViewModel.receiveChat`), and a second message sent from its own box. It
/// needs a signed-in agent CLI and the network, so it runs only when asked, and it is an XCTest case so it runs without a test
/// daemon: `CASCADE_LIVE_CHAT=1 xcrun xctest -XCTest ChatLiveTests …/CascadeTests.xctest`.
@MainActor final class ChatLiveTests: XCTestCase {
    @MainActor private final class Made { var shell: ChatThreadShell?, live: LiveChat? }

    func testAnAgentAnswersTwice() async throws {
        guard ProcessInfo.processInfo.environment["CASCADE_LIVE_CHAT"] == "1" else { throw XCTSkip("Set CASCADE_LIVE_CHAT=1 to run it.") }
        let directory = URL(fileURLWithPath: "/tmp/cclive-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let backend = EmbeddedBackend(dataDirectory: directory, packaged: false)
        let api = try await backend.start(), service = APIChatService(api: api), made = Made()
        let stream = try XCTUnwrap(backend.eventStream())
        let events = Task {
            try await stream.consume(from: api.baseURL, onConnect: {}, onEvent: { event in
                guard event.type == "chat-thread" else { return }
                await MainActor.run { if event.threadId == made.shell?.id { made.live?.changed() } }
            })
        }
        addTeardownBlock { @MainActor in
            made.live?.retire()
            events.cancel()
            await backend.stop()
            try? FileManager.default.removeItem(at: directory)
        }
        let form = NewChatViewModel(projectID: nil, projectName: nil, folder: "", service: service)
        await form.load()
        form.onAction = { if case .created(let shell) = $0 { made.shell = shell } }
        form.prompt = "Reply with exactly the word PONG and nothing else."
        await form.start()
        let shell = try XCTUnwrap(made.shell, form.error ?? "the chat was not made")
        let live = LiveChat(context: ChatPageContext(threadId: shell.id, projectId: shell.projectId, cwd: shell.cwd, projectName: "Chat"),
                            backend: ChatServiceBackend(service: { service }))
        made.live = live
        try await answered("PONG", by: live)
        live.chat.box.edit("Now reply with exactly PING.", cursor: 28, collapsed: true)
        live.chat.box.act()
        try await answered("PING", by: live)
    }

    private func answered(_ word: String, by live: LiveChat) async throws {
        let begun = Date()
        while Date().timeIntervalSince(begun) < 90 {
            let read = try JSONDecoder().decode(JSONValue.self, from: Data(live.chat.snapshot.json.utf8))
            if read["thread"]?["messages"]?.array?.contains(where: { $0["role"] == "assistant" && $0["text"]?.string?.contains(word) == true }) == true {
                return print("[live-chat] \(word) after \(Date().timeIntervalSince(begun))s")
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        XCTFail("\(word) never came: \(live.error ?? "")")
    }
}
