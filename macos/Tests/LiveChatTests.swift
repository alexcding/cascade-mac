import Foundation
import Testing

/// The chat backend for one thread, which keeps what it is asked.
@MainActor private final class ThreadBackend: ChatPageBackend {
    var thread: [String: JSONValue] = [
        "id": "t1", "projectId": "p", "title": "Build", "modelSelection": ["provider": "claudeAgent", "model": "opus"],
        "runtimeMode": "approval-required", "interactionMode": "default", "workingDirectory": "/work", "messages": [], "activities": [],
    ]
    var calls: [(method: String, params: JSONValue)] = []
    var refuses: String?
    var away = false
    /// There is more before what is read.
    var earlier = false
    var parts: [ChatPart] = []
    func snapshot(threadID: String, part: ChatPart) async throws -> JSONValue {
        parts.append(part)
        guard case .object(var read) = try await snapshot(threadID: threadID) else { return .null }
        if earlier { read["from"] = "q0"; read["earlier"] = true }
        return .object(read)
    }
    var commands: [JSONValue] { calls.filter { $0.method == "orchestration.dispatchCommand" }.compactMap { $0.params["command"] } }
    func command(_ type: String) -> JSONValue? { commands.last { $0["type"]?.string == type } }

    func call(_ method: String, params: JSONValue) async throws -> JSONValue {
        calls.append((method, params))
        if let refuses { throw ChatRPCError(message: refuses) }
        switch method {
        case "attachments.save": return ["type": "image", "id": "saved", "name": params["name"] ?? .null]
        case "provider.listModels": return ["models": [["slug": "opus", "name": "Opus"], ["slug": "sonnet", "name": "Sonnet"]]]
        case "projects.searchEntries": return ["entries": [["path": "src/a.swift", "kind": "file"]]]
        case "provider.listCommands": return ["commands": [["name": "review"], ["name": "plan"]]]
        case "orchestration.getTurnDiff": return ["diff": "diff --git a/a b/a\n"]
        default: return ["sequence": 1]
        }
    }
    func providers() async throws -> JSONValue { [["provider": "claudeAgent", "available": true, "status": "ready"]] }
    func snapshot(threadID: String) async throws -> JSONValue {
        if away { throw ChatRPCError(message: "Not connected") }
        return ["snapshotSequence": 1, "thread": .object(thread)]
    }
}

@MainActor private func eventually(_ what: String = "", _ done: () -> Bool) async throws {
    for _ in 0..<500 where !done() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(done(), "never: \(what)")
}

@MainActor private func open(_ backend: ThreadBackend, as id: String = "t1", readOnly: Bool = false) async throws -> LiveChat {
    UserDefaults.standard.removeObject(forKey: "chat.draft." + id)
    let live = LiveChat(context: ChatPageContext(threadId: id, projectId: "p", cwd: "/work", projectName: "Project", readOnly: readOnly), backend: backend)
    // No chat view draws it here.
    live.chat.onFail = {}
    try await eventually("read") { live.thread != nil }
    return live
}

@MainActor private func write(_ text: String, in box: ChatPageComposer) { box.edit(text, cursor: (text as NSString).length, collapsed: true) }

private func activity(_ kind: String, _ payload: JSONValue) -> JSONValue { ["id": .string(UUID().uuidString), "kind": .string(kind), "payload": payload] }

@MainActor @Suite struct LiveChatTests {
    /// Its model has its name from the start, by what the last chat was told, and the list is read for it all the same.
    @Test func aNewChatHasItsModelsNameAtOnce() async throws {
        let first = try await open(ThreadBackend())
        defer { first.retire() }
        try await eventually("named") { first.chat.box.model?.label == "Opus" }
        let backend = ThreadBackend()
        let live = LiveChat(context: ChatPageContext(threadId: "t2", projectId: "p", cwd: "/work", projectName: "Project"), backend: backend)
        defer { live.retire() }
        live.chat.onFail = {}
        try await eventually("shown") { live.chat.box.model != nil }
        #expect(live.chat.box.model?.label.hasSuffix("Opus") == true)
        try await eventually("read") { backend.calls.contains { $0.method == "provider.listModels" } }
    }
    /// One that could not be read is read when it is gone back to.
    @Test func aChatThatCouldNotBeReadIsReadWhenGoneBackTo() async throws {
        let backend = ThreadBackend()
        backend.away = true
        let live = LiveChat(context: ChatPageContext(threadId: "t1", projectId: "p", cwd: "/work", projectName: "Project"), backend: backend)
        defer { live.retire() }
        live.chat.onFail = {}
        try await eventually("failed") { live.error != nil }
        live.rest(true)
        backend.away = false
        try await Task.sleep(for: .milliseconds(200))
        #expect(live.thread == nil)
        live.rest(false)
        try await eventually("read") { live.thread != nil && live.error == nil }
    }

    /// Older messages that could not be read are asked for again when the reader asks, and the chat is read on meanwhile.
    @Test func olderMessagesThatDidNotComeAreAskedForAgain() async throws {
        let backend = ThreadBackend()
        backend.earlier = true
        let live = try await open(backend)
        defer { live.retire() }
        try await Task.sleep(for: .milliseconds(200))
        backend.away = true
        live.chat.onNearTop()
        try await eventually("asked") { backend.parts.last?.last == 10 }
        backend.away = false
        try await Task.sleep(for: .milliseconds(200))
        live.changed()
        try await eventually("read on") { backend.parts.last == ChatPart(last: 0, from: "q0") }
        #expect(backend.parts.filter { $0.last == 10 }.count == 1, "not by itself")
        try await Task.sleep(for: .milliseconds(200))
        live.chat.onNearTop()
        try await eventually("asked again") { backend.parts.filter { $0.last == 10 }.count == 2 }
        // They came: the next read is of the part there is.
        try await Task.sleep(for: .milliseconds(200))
        live.changed()
        try await eventually("read on") { backend.parts.last == ChatPart(last: 0, from: "q0") }
    }

    /// What was said before the part that was read is gone through with Up all the same.
    @Test func whatWasSaidBeforeThePartReadIsKept() throws {
        let thread = try #require(ChatThread(snapshot: ["thread": ["id": "t", "messages": [["id": "b", "role": "user", "text": "Second"], ["id": "c", "role": "assistant", "text": "Answer"]]],
                                                        "earlierSaid": [["id": "a", "text": "First"]]]))
        #expect(thread.said.map(\.text) == ["First", "Second"])
    }

    /// Sent at once, mid-turn too: the engine sends it on when the turn ends.
    @Test func aMessageGoesToTheEngineAsTheChatIsSet() async throws {
        let backend = ThreadBackend()
        backend.thread["session"] = ["status": "running", "activeTurnId": "turn", "runtimeMode": "approval-required"]
        let live = try await open(backend), box = live.chat.box
        defer { live.retire() }
        try await eventually("Stop") { box.action?.kind == .stop }
        write("  And the tests  ", in: box)
        #expect(box.action?.kind == .send)
        box.act()
        try await eventually("sent") { backend.command("thread.turn.start") != nil }
        let turn = try #require(backend.command("thread.turn.start"))
        #expect(turn["threadId"] == "t1" && turn["dispatchMode"] == "queue" && turn["runtimeMode"] == "approval-required" && turn["interactionMode"] == "default")
        #expect(turn["modelSelection"] == ["provider": "claudeAgent", "model": "opus"])
        #expect(turn["message"]?["text"] == "And the tests" && turn["message"]?["attachments"] == [] && turn["message"]?["role"] == "user")
        #expect(turn["commandId"]?.string?.isEmpty == false && turn["createdAt"]?.string?.hasSuffix("Z") == true && box.text.isEmpty)
        box.act()
        try await eventually("stopped") { backend.command("thread.turn.interrupt") != nil }
    }

    @Test func aRefusedMessageComesBackAndSaysWhy() async throws {
        let backend = ThreadBackend(), live = try await open(backend), box = live.chat.box
        defer { live.retire() }
        try await eventually("the models") { box.model?.agents.first?.loading == false }
        backend.refuses = "Provider offline"
        write("Hello", in: box)
        box.act()
        try await eventually("back") { box.text == "Hello" && live.error == "Provider offline" }
        live.dismissError()
        #expect(live.error == nil)
    }

    @Test func aMessageRefusedAfterTheChatIsLeftIsItsDraft() async throws {
        // A chat of its own: the draft is looked at, and the other tests' chats share theirs.
        let backend = ThreadBackend(), live = try await open(backend, as: "left"), box = live.chat.box
        defer { UserDefaults.standard.removeObject(forKey: "chat.draft.left") }
        try await eventually("the models") { box.model?.agents.first?.loading == false }
        backend.refuses = "Provider offline"
        write("Hello", in: box)
        box.act()
        write("and more", in: box)
        live.retire()
        try await eventually("kept") { UserDefaults.standard.string(forKey: "chat.draft.left") == "Hello\nand more" }
    }

    @Test func whatStoppedTheFirstReadIsGoneOnceItIsRead() async throws {
        let backend = ThreadBackend()
        backend.away = true
        let live = LiveChat(context: ChatPageContext(threadId: "t1", projectId: "p", cwd: "/work", projectName: "Project"), backend: backend)
        defer { live.retire() }
        live.chat.onFail = {}
        try await eventually("said") { live.error == "Not connected" }
        backend.away = false
        live.changed()
        try await eventually("read") { live.thread != nil && live.error == nil }
    }

    @Test func anImageIsSavedForTheMessageItGoesWith() async throws {
        let backend = ThreadBackend(), live = try await open(backend), box = live.chat.box
        defer { live.retire() }
        let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="))
        box.add(ChatPageFiles(paths: ["/work/notes.txt"], images: [.init(name: "shot.png", mimeType: "image/png", data: png)]))
        try await eventually("attached") { box.attachments.count == 1 }
        box.act()
        try await eventually("sent") { backend.command("thread.turn.start") != nil }
        let saved = try #require(backend.calls.first { $0.method == "attachments.save" }?.params)
        #expect(saved["threadId"] == "t1" && saved["name"] == "shot.png" && saved["mimeType"] == "image/png" && saved["dataBase64"]?.string == png.base64EncodedString())
        let message = backend.command("thread.turn.start")?["message"]
        #expect(message?["attachments"]?.array?.first?["id"] == "saved" && message?["text"] == "@/work/notes.txt")
    }

    @Test func anApprovalIsAnsweredOnceUnderItsOwnAsking() async throws {
        let backend = ThreadBackend()
        backend.thread["activities"] = [activity("approval.requested", ["requestId": "r1", "lifecycleGeneration": "g2", "requestKind": "command", "detail": "npm test"])]
        let live = try await open(backend)
        defer { live.retire() }
        let prompt = try #require(live.permission)
        #expect(prompt.id == "r1" && prompt.detail == "npm test")
        try await live.decide(prompt, "acceptForSession")
        let answer = try #require(backend.command("thread.approval.respond"))
        #expect(answer["requestId"] == "r1" && answer["lifecycleGeneration"] == "g2" && answer["decision"] == "acceptForSession")
        #expect(live.permission == nil, "not asked again before the thread says it is answered")
    }

    /// What is allowed is what was shown: all of it, or it is not allowed.
    @Test func anApprovalShowsAllItAsksFor() async throws {
        func prompt(_ more: [String: JSONValue]) throws -> AgentPermissionPrompt {
            let payload = more.merging(["requestId": "r"]) { $1 }
            return try #require(ChatThread(snapshot: ["thread": ["id": "t", "activities": [activity("approval.requested", .object(payload))]]])?.requests.first?.prompt)
        }
        let more = try prompt(["requestKind": "permissions", "detail": "To build", "permissionProfile": ["network": ["enabled": true], "fileSystem": ["write": ["/etc"]]]])
        #expect(more.detail.hasPrefix("To build\n") && more.detail.contains("\"/etc\"") && more.detail.contains("\"enabled\" : true"))
        let tool = try prompt(["requestKind": "tool", "toolName": "send", "detail": "Allow?", "toolParamsDisplay": [["name": "to", "display_name": "To", "value": "all"], ["name": "body", "value": "Hello"]]])
        #expect(tool.detail == "Allow?\nTo: all\nbody: Hello")
        let edit = try prompt(["requestKind": "file-change", "detail": #"Edit: {"file_path":"/a.swift","new_string":"two\nthree","old_string":"one","replace_all":true}"#])
        #expect(edit.detail == "/a.swift\nreplace_all: true" && edit.old == "one" && edit.new == "two\nthree")
        let command = try prompt(["requestKind": "command", "detail": "Bash: echo ': {' && ls"])
        #expect(command.detail == "Bash: echo ': {' && ls" && !command.truncated)

        let backend = ThreadBackend()
        backend.thread["activities"] = [activity("approval.requested", ["requestId": "r1", "requestKind": "command", "detail": "a", "truncated": true])]
        let live = try await open(backend)
        defer { live.retire() }
        let long = try #require(live.permission)
        try await live.decide(long, "accept")
        try await live.decide(long, "acceptForSession")
        #expect(backend.command("thread.approval.respond") == nil && live.permission != nil && !live.hasTerminal)
        try await live.decide(long, "decline")
        #expect(backend.command("thread.approval.respond")?["decision"] == "decline")
    }

    @Test func questionsAreAnsweredByTheValueOfWhatIsPicked() async throws {
        let backend = ThreadBackend()
        backend.thread["activities"] = [activity("user-input.requested", ["requestId": "q", "questions": [
            ["id": "db", "header": "Database", "question": "Which?", "options": [["label": "SQLite", "value": "sqlite"], ["label": "Postgres"]]],
            ["id": "why", "header": "Why", "question": "Why?", "options": [["label": "Speed"]], "multiSelect": true],
            ["id": "name", "header": "Name", "question": "Name?", "options": [["label": "Same"]], "customAnswerId": "name-own"],
        ]])]
        let live = try await open(backend)
        defer { live.retire() }
        let prompt = try #require(live.permission)
        #expect(prompt.prompt.questions?.count == 3)
        try await live.reply(to: prompt, answers: ["db": ["SQLite"], "why": ["Speed", "My own"], "name": ["Mine"]])
        #expect(backend.command("thread.user-input.respond")?["answers"] == ["db": "sqlite", "why": ["Speed", "My own"], "name-own": "Mine"])
    }

    /// How each stands is the backend's to say: one whose answer is on its way waits on nobody.
    @Test func onlyWhatStillWaitsIsAsked() throws {
        let asked = activity("approval.requested", ["requestId": "r1", "requestKind": "command"])
        func requests(_ more: [JSONValue], _ settled: JSONValue = .null) -> Int? {
            ChatThread(snapshot: ["thread": ["id": "t", "activities": .array([asked] + more), "pendingInteractions": settled]])?.requests.count
        }
        #expect(requests([]) == 1)
        #expect(requests([activity("approval.resolved", ["requestId": "r1"])]) == 0)
        #expect(requests([], [["requestId": "r1", "status": "responding"]]) == 0)
        #expect(requests([], [["requestId": "r1", "status": "retryable"]]) == 1)
        // Its agent has gone, with the app or by itself.
        #expect(requests([activity("provider.approval.respond.failed", ["requestId": "r1", "detail": "Stale"])]) == 0)
        #expect(requests([activity("provider.approval.respond.failed", ["requestId": "r1", "settlementStatus": "uncertain"])]) == 0)
        #expect(requests([activity("provider.approval.respond.failed", ["requestId": "r1", "settlementStatus": "retryable"])]) == 1)
    }

    /// An answer that did not get through says so, and can be given again.
    @Test func aRefusedAnswerIsAskedForAgain() async throws {
        let backend = ThreadBackend(), asked = activity("approval.requested", ["requestId": "r1", "requestKind": "command"])
        backend.thread["activities"] = .array([asked])
        let live = try await open(backend)
        defer { live.retire() }
        try await live.decide(try #require(live.permission), "accept")
        #expect(live.permission == nil)
        backend.thread["activities"] = .array([asked, activity("provider.approval.respond.failed", ["requestId": "r1", "settlementStatus": "retryable", "detail": "The pipe broke"])])
        live.changed()
        try await eventually("asked again") { live.permission?.id == "r1" }
        #expect(live.error == "The pipe broke")
    }

    /// Read-only here, but what its agent asks is shown, on this Mac's chats and a paired one's alike.
    @Test func aPairedMacsChatAsksHereToo() async throws {
        let backend = ThreadBackend()
        backend.thread["activities"] = .array([activity("approval.requested", ["requestId": "r1", "requestKind": "command"])])
        for remote in [false, true] {
            let live = LiveChat(context: ChatPageContext(threadId: "t1", projectId: "p", cwd: "", projectName: "Mac mini", readOnly: true, remote: remote), backend: backend)
            live.chat.onFail = {}
            defer { live.retire() }
            try await eventually("read") { live.thread?.requests.count == 1 }
            #expect(live.permission?.id == "r1")
        }
    }

    @Test func aSubagentsRowOpensItsChat() async throws {
        let live = try await open(ThreadBackend())
        defer { live.retire() }
        var events: [ChatPageEvent] = []
        live.onEvent = { events.append($0) }
        live.chat.transcript.tell(["kind": "toggle", "key": "subagent:t1:c"])
        #expect(events == [.openThread("subagent:t1:c")])
    }

    @Test func theContextIsTheNewestCountUntilACompactionIsDone() {
        let used = activity("context-window.updated", ["usedTokens": 50_000, "maxTokens": 200_000])
        func usage(_ more: JSONValue...) -> ChatThread.Usage? { ChatThread(snapshot: ["thread": ["id": "t", "activities": .array([used] + more)]])?.usage }
        #expect(usage() == .init(used: 50_000, window: 200_000, percent: 25))
        #expect(usage(activity("context-compaction", ["status": "inProgress"])) != nil)
        #expect(usage(activity("context-compaction", ["state": "compacted"])) == nil)
    }

    @Test func theModelAndTheModesAreTheThreads() async throws {
        let backend = ThreadBackend(), live = try await open(backend), box = live.chat.box
        defer { live.retire() }
        try await eventually("the models") { box.model?.agents.first?.models.isEmpty == false }
        #expect(box.permission?.fullAccess == false && box.permission?.rows.map(\.id) == ["approval-required", "full-access"])
        box.setPermission("full-access")
        try await eventually("full access") { backend.command("thread.runtime-mode.set")?["runtimeMode"] == "full-access" && box.permission?.fullAccess == true }
        box.toggle(try #require(box.extras.first { $0.id == "plan" }))
        try await eventually("plan mode") { backend.command("thread.interaction-mode.set")?["interactionMode"] == "plan" && box.mode?.id == "plan" }
        box.leaveMode()
        try await eventually("out of it") { backend.command("thread.interaction-mode.set")?["interactionMode"] == "default" && box.mode == nil }
        box.choose(.claude, AgentSelection(model: "sonnet", effort: nil))
        try await eventually("the model") { backend.command("thread.meta.update")?["modelSelection"]?["model"] == "sonnet" && box.model?.model == "sonnet" }
        // One that is refused goes back.
        backend.refuses = "no"
        box.setPermission("approval-required")
        try await eventually("refused") { live.error == "no" && box.permission?.fullAccess == true }
    }

    @Test func anInterruptedTurnIsTakenUpFromAnEmptyBox() async throws {
        let backend = ThreadBackend()
        backend.thread["messages"] = [["id": "m", "role": "user", "text": "Go"]]
        backend.thread["latestTurn"] = ["turnId": "x", "state": "interrupted"]
        let live = try await open(backend), box = live.chat.box
        defer { live.retire() }
        try await eventually("Resume") { box.action?.kind == .resume }
        write("Other", in: box)
        #expect(box.action?.kind == .send)
        write("", in: box)
        box.act()
        try await eventually("resumed") { backend.command("thread.turn.start")?["message"]?["text"]?.string?.hasPrefix("Continue the interrupted task") == true }
    }

    @Test func theAppsOwnCommandsAreNoMessages() async throws {
        let backend = ThreadBackend()
        backend.thread["messages"] = [["id": "m1", "role": "user", "text": "Hi", "createdAt": "x", "streaming": false], ["id": "m2", "role": "assistant", "text": "Half", "streaming": true]]
        let live = try await open(backend), box = live.chat.box
        defer { live.retire() }
        var events: [ChatPageEvent] = []
        live.onEvent = { events.append($0) }
        for command in ["/plan", "/default", "/compact", "/fork"] { write(command, in: box); box.act() }
        try await eventually("all") { events.count == 1 && backend.calls.contains { $0.method == "provider.compactThread" } && backend.commands.count == 3 }
        let fork = try #require(backend.command("thread.fork.create"))
        #expect(fork["sourceThreadId"] == "t1" && fork["workingDirectory"] == "/work" && fork["envMode"] == "local" && fork["title"] == "Build")
        #expect(fork["importedMessages"]?.array?.compactMap { $0["messageId"] } == ["m1"], "what is still being written is not carried over")
        #expect(events == [.openThread(try #require(fork["threadId"]?.string))] && backend.command("thread.turn.start") == nil)
    }

    @Test func theMenusAreReadOfThisChat() async throws {
        let backend = ThreadBackend(), live = try await open(backend), box = live.chat.box
        defer { live.retire() }
        box.edit("/", cursor: 1, collapsed: true)
        try await eventually("commands") { box.menu?.groups.flatMap(\.rows).compactMap(\.name) == ["plan", "default", "compact", "fork", "review"] }
        box.edit("@a", cursor: 2, collapsed: true)
        try await eventually("files") { box.menu?.groups.flatMap(\.rows).first?.name == "src/a.swift" }
        #expect(backend.calls.last { $0.method == "projects.searchEntries" }?.params["threadId"] == "t1")
    }

    @Test func aTurnsChangesOpenOverTheChat() async throws {
        let backend = ThreadBackend()
        backend.thread["checkpoints"] = [["turnId": "turn", "checkpointTurnCount": 3, "files": []]]
        let live = try await open(backend)
        live.chat.transcript.tell(["kind": "toggle", "key": "review:turn"])
        try await eventually("shown") { live.review != nil }
        let asked = backend.calls.last { $0.method == "orchestration.getTurnDiff" }?.params
        #expect(asked == ["threadId": "t1", "fromTurnCount": 2, "toTurnCount": 3])
        live.closeReview()
        #expect(live.review == nil)
        live.retire()
        live.changed()
        #expect(live.retired)
    }

    @Test func aReadOnlyChatHasNothingInItsBox() async throws {
        let live = try await open(ThreadBackend(), readOnly: true)
        defer { live.retire() }
        #expect(live.chat.box.permission == nil && live.chat.box.model == nil)
    }

    /// However fast it moves on, it is read one at a time, and once more after the last.
    @Test func aBusyThreadIsReadAtAPace() async throws {
        let backend = ThreadBackend(), live = try await open(backend)
        defer { live.retire() }
        for index in 0..<40 { backend.thread["title"] = .string("Title \(index)"); live.changed() }
        try await eventually("the last") { live.thread?.title == "Title 39" }
        try await eventually("read") { live.chat.read >= 1 }
        #expect(live.chat.read < 10)
    }
}
