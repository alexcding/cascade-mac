import AppKit
import Foundation
import Testing

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PtyEvent] = []
    func append(_ event: PtyEvent) { lock.lock(); storage.append(event); lock.unlock() }
    var events: [PtyEvent] { lock.lock(); defer { lock.unlock() }; return storage }
    var bytes: Data { events.compactMap(\.bytes).reduce(into: Data()) { $0.append($1) } }
    var text: String { String(decoding: bytes, as: UTF8.self) }

    /// Whether `expected` arrives within two seconds.
    func receives(_ expected: String) async throws -> Bool {
        for _ in 0..<100 {
            if text.contains(expected) { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return text.contains(expected)
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func terminalReportsForegroundAndDeliversBracketedPasteInput() async throws {
    _ = NSApplication.shared
    let root = TestPaths.checkout
    let directory = URL(fileURLWithPath: "/tmp/th-agent-\(UUID().uuidString.prefix(10))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let shell = directory.appendingPathComponent("fixture-shell")
    try "#!/bin/sh\nexport PS1='FIXTURE_READY> '\nexec /bin/bash --noprofile --norc -i\n".write(to: shell, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
    let agent = directory.appendingPathComponent("claude")
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
    compiler.arguments = [root.appendingPathComponent("macos/scripts/agent-echo-fixture.c").path, "-o", agent.path]
    compiler.standardOutput = FileHandle.nullDevice; compiler.standardError = FileHandle.nullDevice
    try compiler.run(); compiler.waitUntilExit()
    try #require(compiler.terminationStatus == 0)
    let config = PtydConfiguration(executable: root.appendingPathComponent("macos/.build/opencode/cascade-ptyd"),
        directory: directory, socketPath: directory.appendingPathComponent("daemon.sock").path)
    let host = PtydHost(configuration: config), log = EventLog()
    let control = PtydClient(onEvent: log.append)
    let hello = try await host.connect(client: control)
    defer { control.close(); _ = kill(hello.pid, SIGTERM) }
    let term: PtyInfo = try await control.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path,
        pairKey: "agent")))
    let initial = try await PtySnapshotDownloader(client: control).fetch(term: term.id)
    defer { _ = kill(Int32(term.pid), SIGTERM) }
    // Wait for the wrapper to exec bash before pinning the draft's process path.
    if !String(decoding: initial.bytes, as: UTF8.self).contains("FIXTURE_READY") {
        try #require(try await log.receives("FIXTURE_READY"))
    }
    let session = TerminalSession(pairKey: "agent", cwd: directory.path, configuration: config)
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    session.surface.mount(view)
    let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = view; view.layoutSubtreeIfNeeded(); view.setSurfaceVisible(false)
    defer { session.disconnect(); window.contentView = nil; window.close() }
    await session.start(); try await session.waitUntilReady()
    session.agentTurns.setStreamAvailable(true)
    let mobile = DictationService()
    let target = InputTarget(task: "fixture", run: term.id, mode: .terminal)
    session.lineInput.terminal = session
    mobile.resolve = { $0 == target ? session.lineInput : nil }
    let shellTarget = try await session.draftDestination()
    let submission = Task { try await session.deliverDraft(": reservation-marker", send: true, to: shellTarget) }
    for _ in 0..<500 where !log.text.contains("reservation-marker") {
        try await Task.sleep(for: .milliseconds(1))
    }
    try #require(log.text.contains("reservation-marker"))
    do {
        let _: Bool? = try await control.request(.init(op: "write", term: term.id, data: " "))
        Issue.record("A competing client wrote before Return")
    } catch PtyError.inputBusy {}
    try await submission.value

    // Paired clients share the PTY but a password typed with echo off must
    // never enter the line editor, even from a client missing the opt-in flag.
    // Assemble both markers at execution so the echoed command cannot signal
    // completion while stty still owns the foreground process group.
    try await session.submit("stty -echo; printf 'hidden%s' prompt; read -r answer; stty echo; printf 'read-%s\\n' complete")
    try #require(try await log.receives("hiddenprompt"))
    let secret = "private-" + UUID().uuidString
    #expect(throws: DictationFailure.self) {
        try mobile.input(.init(target: target, previous: "", replacement: secret), client: "first")
    }
    let _: Bool? = try await control.request(.init(op: "write", term: term.id, data: secret, linePart: .paste))
    let other = InputRequest(target: target, shareTerminal: true)
    #expect(try mobile.input(other, client: "second").isEmpty)
    let _: Bool? = try await control.request(.init(op: "write", term: term.id, data: "\r", linePart: .return))
    try #require(try await log.receives("read-complete\r\n"))
    #expect(!log.text.contains(secret))
    #expect(try mobile.input(other, client: "second").isEmpty)
    // This private executable echoes bytes; no real coding agent is launched.
    try await session.submit("/bin/stty raw -echo; " + SessionAgent.quote(agent.path))
    var foreground = try await session.foregroundProcess()
    for _ in 0..<100 {
        if foreground.process == "claude" { break }
        try await Task.sleep(for: .milliseconds(20)); foreground = try await session.foregroundProcess()
    }
    try #require(foreground.process == "claude")
    var observedFile = stat(), fixtureFile = stat()
    let executablePath = try #require(foreground.processPath)
    try #require(stat(executablePath, &observedFile) == 0 && stat(agent.path, &fixtureFile) == 0)
    #expect(observedFile.st_dev == fixtureFile.st_dev && observedFile.st_ino == fixtureFile.st_ino)
    let group = try #require(foreground.pgid)
    let command = "/check\nSecond line 🦀"
    let pasted = try TerminalSession.paste(command)
    try await session.writeAgentInput(pasted)
    try await Task.sleep(for: .milliseconds(60))
    try await session.writeAgentInput("\r")
    let expected = pasted + "\r"
    for _ in 0..<100 { if log.text.contains(expected) { break }; try await Task.sleep(for: .milliseconds(20)) }
    try #require(log.text.contains(expected))
    // One line goes as a paste too, from the chat and from the agent controls alike: typed bare, Codex
    // takes the Enter behind it as a line break and the message is never sent.
    // The local composer pins the group itself. A second client must not
    // be able to submit that paste while the composer checks for questions.
    var checks = 0
    try await TranscriptChatModel.typing(into: { session })("one line", [], "\r") {
        checks += 1
        if checks == 2 {
            do {
                let _: Bool = try await control.request(.init(op: "write", term: term.id, data: "\r"))
                Issue.record("A competing client submitted a local chat paste")
            } catch PtyError.inputBusy {}
        }
    }
    #expect(checks == 2)
    #expect(try await log.receives("\u{1b}[200~one line\u{1b}[201~\r"))
    // A paired phone's message, held for its agent: each file in a paste of its own, then the words, then one Return.
    let files = ["/tmp/a.jpg", "/tmp/b.pdf"].map { ChatAttachment(path: $0, name: $0) }
    try await TranscriptChatModel.typing(into: { session }, agentPgid: group)("with files", files, "\r", {})
    #expect(try await log.receives("\u{1b}[200~/tmp/a.jpg \u{1b}[201~\u{1b}[200~/tmp/b.pdf \u{1b}[201~\u{1b}[200~with files\u{1b}[201~\r"))
    // A command sent mid-turn goes by the key that queues it, and leaves the prompt free for the next.
    for text in ["/compact", "/review"] {
        try await TranscriptChatModel.typing(into: { session }, agentPgid: group)(text, [], "\t", {})
        #expect(try await log.receives("\u{1b}[200~\(text)\u{1b}[201~\t"))
    }
    try await session.submitToAgent([.line("/model"), .key("2")])
    #expect(try await log.receives("\u{1b}[200~/model\u{1b}[201~\r2"))
    for type in ["agent-turn-start", "agent-turn-done"] {
        session.agentTurns.receive(ServerEvent(type: type, projectId: nil, id: nil, runId: term.id, cli: "claude", sessionId: "fixture"))
    }
    #expect(!session.agentBusy)
    session.launchedAgent = ClaudeDriver().cli
    session.launchedAgentForeground = foreground
    let intended = try await session.draftDestination()
    try await session.deliverDraft("voice message", send: true, to: intended)
    #expect(try await log.receives("\u{1b}[200~voice message\u{1b}[201~\r"))
    // Dictation taken back between its last letter and its Return: no Return, and the prompt is free at once.
    let prompt = PromptDictation(session: session, target: intended)
    let sending = Task { try await prompt.settle("said to it", send: true) }
    // The prompt records the reserved last letter before waiting to send
    // Return. A round trip through the echo process and a polling timer
    // can take longer than that wait in a VM. Check the echo below.
    let deadline = ContinuousClock.now + .seconds(2)
    while prompt.typed != "said to it" && ContinuousClock.now < deadline { await Task.yield() }
    try #require(prompt.typed == "said to it")
    try await prompt.settle("")
    await #expect(throws: CancellationError.self) { try await sending.value }
    #expect(try await log.receives("said to it" + String(repeating: "\u{7f}", count: 10)))
    #expect(!log.text.contains("said to it\r") && prompt.typed.isEmpty)
    try await prompt.settle("said again", send: true)
    #expect(try await log.receives("said again\r"))
    let request = DictationSend(target: target, recording: UUID(), line: "paired message", shared: false)
    // Exercise recording start and consumption, substituting a deterministic
    // transcript for the external recognizer.
    let recording = DictationFrame(id: request.recording, sequence: 0, action: .startAAC, target: target)
    _ = try await mobile.exchange(recording, client: "first")
    let recognition = try #require(session.lineInput.recording)
    #expect(recognition.process?.process == foreground)
    recognition.text = request.line
    recognition.wantsSend = true
    recognition.finished = true
    let consume = InputRequest(target: target, recording: request.recording, consume: true)
    #expect(try mobile.input(consume, client: "first") == request.line)
    await #expect(throws: DictationFailure.self) { try await mobile.deliver(request, client: "second") }
    try await mobile.deliver(request, client: "first")
    #expect(try await log.receives("\u{1b}[200~paired message\u{1b}[201~\r"))
    await #expect(throws: DictationFailure.self) { try await mobile.deliver(request, client: "first") }
    let shared = DictationSend(target: target, recording: UUID(), line: "stale", shared: true)
    session.lineInput.text = "old"
    session.lineInput.pending = .init(client: "first", recording: shared.recording, target: target, destination: intended, sharedVersion: session.lineInput.version)
    session.lineInput.text = ""
    await #expect(throws: DictationFailure.self) { try await mobile.deliver(shared, client: "first") }
    #expect(!log.text.contains("stale"))
    // A second recording finishes after the same terminal returns to its shell.
    let delayed = try await session.draftDestination()
    let late = DictationSend(target: target, recording: UUID(), line: "late message", shared: false)
    _ = try await mobile.exchange(.init(id: late.recording, sequence: 0, action: .startAAC, target: target), client: "first")
    let transcribing = try #require(session.lineInput.recording)
    _ = kill(group, SIGTERM)
    for _ in 0..<100 { if try await session.atShell() { break }; try await Task.sleep(for: .milliseconds(20)) }
    let after = try await session.foregroundProcess()
    #expect(after.atShell)
    transcribing.text = late.line
    transcribing.wantsSend = true
    transcribing.finished = true
    _ = try mobile.input(.init(target: target, recording: late.recording, consume: true), client: "first")
    #expect(session.lineInput.pending?.destination.process == foreground)
    await #expect(throws: DictationFailure.self) { try await mobile.deliver(late, client: "first") }
    #expect(!log.text.contains(late.line))
    // With the agent gone, its shell would run a message sent to it.
    let ran = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    await #expect(throws: DictationFailure.self) {
        try await session.deliverDraft("touch \(ran.path)", send: true, to: delayed)
    }
    await #expect(throws: PtyError.self) { try await TranscriptChatModel.typing(into: { session })("touch \(ran.path)", [], "\r", {}) }
    try await Task.sleep(for: .milliseconds(200))
    #expect(!FileManager.default.fileExists(atPath: ran.path))

    // A local send must wait for the writer even without an explicit agentPgid.
    // sleep never consumes input. The next job captures any delayed paste or Return.
    try await session.submit("/bin/stty raw -echo; /bin/sleep 3; /bin/cat >after")
    var blocked = try await session.foregroundProcess()
    for _ in 0..<100 where blocked.process != "sleep" {
        try await Task.sleep(for: .milliseconds(20))
        blocked = try await session.foregroundProcess()
    }
    try #require(blocked.process == "sleep")
    session.launchedAgentForeground = blocked
    do {
        try await TranscriptChatModel.typing(into: { session })(String(repeating: "x", count: 65536), [], "\r", {})
        Issue.record("Local chat acknowledged a stalled paste")
    } catch PtyError.connection(let reason) {
        #expect(reason == "submission stalled")
    }
    let capture = directory.appendingPathComponent("after")
    for _ in 0..<150 where !FileManager.default.fileExists(atPath: capture.path) {
        try await Task.sleep(for: .milliseconds(20))
    }
    let _: Bool = try await control.request(.init(op: "write", term: term.id, data: "!"))
    for _ in 0..<100 where (try? Data(contentsOf: capture).last) != 33 {
        try await Task.sleep(for: .milliseconds(20))
    }
    let received = try Data(contentsOf: capture)
    #expect(received.last == 33 && received.count < 65536 && !received.contains(13))
    await session.stopConnecting(); try await host.stopExisting()
}

@Test func ptyFramesPreserveSplitUTF8AndBoundMemory() throws {
    var framer = PtyFramer()
    var frames: [Data] = []
    let payload = Data("日本語🦀".utf8)
    for byte in "{\"ev\":\"data\",\"id\":\"pty1\",\"bytes\":\"\(payload.base64EncodedString())\",\"seq\":1}\n\n{\"id\":2,\"ok\":null}\n".utf8 {
        frames += try framer.append(Data([byte]))
    }
    #expect(frames.count == 2)
    #expect(try JSONDecoder().decode(PtyEvent.self, from: frames[0]).bytes == payload)
    #expect(throws: (any Error).self) {
        try JSONDecoder().decode(PtyEvent.self, from: Data(#"{"ev":"data","id":"pty1","bytes":"?invalid","seq":1}"#.utf8))
    }
    framer.limit = 8
    #expect(throws: PtyError.self) { _ = try framer.append(Data(repeating: 65, count: 9)) }
}

@Test(.timeLimit(.minutes(1))) func nativeClientTalksToRealPTYAndReattachesSameProcess() async throws {
    let root = TestPaths.checkout
    let directory = URL(fileURLWithPath: "/tmp/th-pty-\(UUID().uuidString.prefix(12))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let shell = directory.appendingPathComponent("echo-shell")
    try "#!/bin/sh\n/bin/stty raw -echo || exit 1\nprintf 'PTY_READY\\n'\nexec /bin/cat\n".write(to: shell, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
    let config = PtydConfiguration(executable: root.appendingPathComponent("macos/.build/opencode/cascade-ptyd"),
                                   directory: directory, socketPath: directory.appendingPathComponent("pty.sock").path)
    let host = PtydHost(configuration: config)
    let log = EventLog()
    let client = PtydClient(onEvent: { log.append($0) })
    let hello = try await host.connect(client: client)
    defer { client.close(); _ = kill(hello.pid, SIGTERM) }
    #expect(hello.protocol == 2)
    try hello.validateByteTransport()
    try hello.validateInputAcknowledgements()
    let terminal: PtyInfo = try await client.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path, pairKey: "fixture")))
    let first = try await PtySnapshotDownloader(client: client).fetch(term: terminal.id)
    for _ in 0..<100 {
        if String(decoding: first.bytes, as: UTF8.self).contains("PTY_READY") || log.text.contains("PTY_READY") { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(String(decoding: first.bytes, as: UTF8.self).contains("PTY_READY") || log.text.contains("PTY_READY"))
    let resources = try await NativeResourceUsageService(api: nil, pty: config).sample()
    #expect(resources.processes.contains { $0.pid == hello.pid && $0.group == .helpers })
    #expect(resources.processes.contains { $0.pid == Int32(terminal.pid) && $0.group == .terminals })
    #expect(Set(resources.processes.map(\.pid)).count == resources.processes.count)
    let _: Bool? = try await client.request(.init(op: "write", term: terminal.id, data: "UNICODE_é_日本語_🦀\n"))
    let _: Bool? = try await client.request(.init(op: "resize", term: terminal.id, cols: 101, rows: 31))
    for _ in 0..<100 {
        if log.text.contains("UNICODE_é_日本語_🦀") { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.text.contains("UNICODE_é_日本語_🦀"))
    // Every byte must survive both input and output. No decoder may replace
    // invalid UTF-8, interpret C1 bytes, or hold an incomplete codepoint back.
    let binaryStart = log.bytes.count
    let binary = Data((0...255).map(UInt8.init))
    let _: Bool? = try await client.request(.init(op: "write", term: terminal.id, bytes: binary))
    for _ in 0..<100 {
        if log.bytes.count >= binaryStart + binary.count { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.bytes.dropFirst(binaryStart) == binary)
    let splitStart = log.bytes.count
    let _: Bool? = try await client.request(.init(op: "write", term: terminal.id, bytes: Data([0xf0, 0x9f])))
    for _ in 0..<100 {
        if log.bytes.count >= splitStart + 2 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.bytes.dropFirst(splitStart) == Data([0xf0, 0x9f]))
    let _: Bool? = try await client.request(.init(op: "write", term: terminal.id, bytes: Data([0xa6, 0x80])))
    for _ in 0..<100 {
        if log.bytes.count >= splitStart + 4 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.bytes.dropFirst(splitStart) == Data("🦀".utf8))
    let events = log.events
    let sequences = events.filter { $0.ev == "data" }.compactMap(\.seq)
    #expect(sequences == sequences.sorted())
    #expect(Set(sequences).count == sequences.count)
    let states = events.compactMap(\.stateSeq)
    #expect(states == Array(UInt64(1)...UInt64(states.count)))
    let resized = try #require(events.first { $0.ev == "resize" })
    #expect(resized.cols == 101 && resized.rows == 31)
    let _: Bool? = try await client.request(.init(op: "flow", term: terminal.id, pause: true))
    let secondLog = EventLog()
    let second = PtydClient(onEvent: { secondLog.append($0) })
    defer { second.close() }
    let secondHello = try await second.connect(path: config.socketPath)
    #expect(secondHello.pid == hello.pid)
    let terms: [PtyInfo] = try await second.request(.init(op: "list"))
    #expect(terms.first?.pid == terminal.pid)
    let restored = try await PtySnapshotDownloader(client: second).fetch(term: terminal.id)
    #expect(restored.header.cols == 101 && restored.header.rows == 31)
    // OpenCode backpressure belongs to the subscription, so a slow observer
    // doesn't freeze another client.
    let _: Bool = try await second.request(.init(op: "write", term: terminal.id, data: "PAUSE_OWNERSHIP\n"))
    #expect(try await secondLog.receives("PAUSE_OWNERSHIP"))
    #expect(!log.text.contains("PAUSE_OWNERSHIP"))
    let _: Bool = try await client.request(.init(op: "flow", term: terminal.id, pause: false))
    #expect(try await log.receives("PAUSE_OWNERSHIP"))
    let killed: Bool = try await second.request(.init(op: "kill", term: terminal.id))
    #expect(killed)
    for _ in 0..<100 {
        if secondLog.events.contains(where: { $0.ev == "exit" }) { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(secondLog.events.contains(where: { $0.ev == "exit" && $0.id == terminal.id }))
    let survivor: PtyInfo = try await second.request(.init(op: "create", opts: .init(
        cwd: directory.path, shell: shell.path, pairKey: "quit-after-relaunch")))
    let owned: PtyInfo = try await second.request(.init(op: "create", opts: .init(
        cwd: directory.path, shell: shell.path, paired: true, pairKey: "restart-one")))
    let unrelated: PtyInfo = try await second.request(.init(op: "create", opts: .init(
        cwd: directory.path, shell: shell.path, paired: true, pairKey: "keep-other")))
    try await host.stopPaired(keys: ["restart-one"])
    let afterRestart: [PtyInfo] = try await second.request(.init(op: "list"))
    #expect(!afterRestart.contains { $0.id == owned.id })
    #expect(kill(Int32(owned.pid), 0) == -1)
    #expect(afterRestart.contains { $0.id == unrelated.id })
    #expect(afterRestart.contains { $0.id == survivor.id })
    second.close()
    // A freshly launched host has no stored connection or terminal view. Explicit
    // Quit must still stop its daemon and wait for the live shell to be reaped.
    let relaunchedHost = PtydHost(configuration: config)
    try await relaunchedHost.stopExisting()
    for _ in 0..<100 {
        if kill(secondHello.pid, 0) == -1 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(kill(Int32(survivor.pid), 0) == -1)
    #expect(kill(secondHello.pid, 0) == -1)
    // A second Quit with only the stale socket must not start a replacement.
    try await relaunchedHost.stopExisting()
}

/// A connection hears only the terminals it created or attached to, so a pane is not woken by
/// every other terminal's output.
@Test(.timeLimit(.minutes(1))) func aConnectionHearsOnlyTheTerminalsItCreatedOrAttachedTo() async throws {
    let root = TestPaths.checkout
    let directory = URL(fileURLWithPath: "/tmp/th-pty-\(UUID().uuidString.prefix(12))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let shell = directory.appendingPathComponent("echo-shell")
    try "#!/bin/sh\n/bin/stty raw -echo || exit 1\nprintf 'PTY_READY\\n'\nexec /bin/cat\n".write(to: shell, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
    let config = PtydConfiguration(executable: root.appendingPathComponent("macos/.build/opencode/cascade-ptyd"),
                                   directory: directory, socketPath: directory.appendingPathComponent("pty.sock").path)
    let log = EventLog(), otherLog = EventLog()
    let client = PtydClient(onEvent: log.append), other = PtydClient(onEvent: otherLog.append)
    let hello = try await PtydHost(configuration: config).connect(client: client)
    defer { client.close(); other.close(); _ = kill(hello.pid, SIGTERM) }
    _ = try await other.connect(path: config.socketPath)
    let mine: PtyInfo = try await client.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path, pairKey: "mine")))
    let theirs: PtyInfo = try await other.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path, pairKey: "theirs")))
    _ = try await PtySnapshotDownloader(client: client).fetch(term: mine.id)
    _ = try await PtySnapshotDownloader(client: other).fetch(term: theirs.id)

    // Once the other terminal's output has reached its own connection, this connection's next
    // frames show whether it was sent any: it hears only its own.
    let _: Bool? = try await other.request(.init(op: "write", term: theirs.id, data: "THEIRS\n"))
    #expect(try await otherLog.receives("THEIRS"))
    let _: Bool? = try await client.request(.init(op: "write", term: mine.id, data: "MINE\n"))
    #expect(try await log.receives("MINE"))
    #expect(log.events.allSatisfy { $0.id == mine.id })

    // Attaching adds the other terminal from then on.
    let attached = try await PtySnapshotDownloader(client: client).fetch(term: theirs.id)
    #expect(String(decoding: attached.bytes, as: UTF8.self).contains("THEIRS"))
    let _: Bool? = try await other.request(.init(op: "write", term: theirs.id, data: "AFTER_ATTACH\n"))
    #expect(try await log.receives("AFTER_ATTACH"))
}

@Test(.timeLimit(.minutes(1))) func realDaemonRejectsInputOverflowAndMissingTerminalInsteadOfAcknowledgingDroppedBytes() async throws {
    let root = TestPaths.checkout
    let directory = URL(fileURLWithPath: "/tmp/th-input-\(UUID().uuidString.prefix(12))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let shell = directory.appendingPathComponent("blocked-reader")
    try "#!/bin/sh\n/bin/stty raw -echo || exit 1\nprintf 'INPUT_READY\\n'\nexec /bin/sleep 30\n".write(to: shell, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
    let config = PtydConfiguration(executable: root.appendingPathComponent("macos/.build/opencode/cascade-ptyd"),
                                   directory: directory, socketPath: directory.appendingPathComponent("pty.sock").path)
    let host = PtydHost(configuration: config), log = EventLog()
    let client = PtydClient(onEvent: log.append)
    let hello = try await host.connect(client: client)
    defer { client.close(); _ = kill(hello.pid, SIGTERM) }
    try hello.validateInputAcknowledgements()
    let terminal: PtyInfo = try await client.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path, pairKey: "blocked-input")))
    await #expect(throws: PtyError.self) {
        let _: Bool = try await client.request(.init(op: "write", term: terminal.id, bytes: Data(repeating: 97, count: 1024 * 1024 + 1)))
    }
    do {
        let _: Bool? = try await client.request(.init(op: "write", term: "missing-terminal", data: "never accepted"))
        Issue.record("Missing terminal write was falsely acknowledged")
    } catch { #expect(error.localizedDescription.contains("terminal exited")) }
    let terms: [PtyInfo] = try await client.request(.init(op: "list"))
    #expect(terms.first?.pid == terminal.pid)
    await host.quit(client: client, hello: hello)
}


@MainActor @Test(.timeLimit(.minutes(1))) func openCodeReattachesToSameShellAndRestoresItsGrid() async throws {
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let host = PtydHost(configuration: fixture.config)
    func open() -> TerminalSession {
        TerminalSession(pairKey: "fixture", cwd: fixture.directory.path, paired: true, configuration: fixture.config, shellPath: fixture.shell)
    }
    let first = open()
    let window = mountOffscreen(first)
    defer { window.contentView = nil; window.close() }
    await first.start()
    try await first.waitUntilReady()
    try await first.submit("cd bin && printf 'RESULT_%s\\n' 123")
    for _ in 0..<100 where await first.viewportText()?.contains("RESULT_123") != true {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(await first.viewportText()?.contains("RESULT_123") == true)
    #expect(first.shellDirectory?.hasSuffix("/\(fixture.directory.lastPathComponent)/bin") == true)
    first.disconnect()
    let next = open()
    let second = mountOffscreen(next)
    defer { second.contentView = nil; second.close() }
    await next.start()
    try await next.waitUntilReady()
    #expect(first.termID == next.termID && first.shellPID == next.shellPID)
    #expect(next.shellDirectory?.hasSuffix("/\(fixture.directory.lastPathComponent)/bin") == true)
    #expect(await next.viewportText()?.contains("RESULT_123") == true)
    next.disconnect()
    try await host.stopExisting()
}

@MainActor @Test(.timeLimit(.minutes(1))) func detachedShellRunsACommandWithNoView() async throws {
    let directory = URL(fileURLWithPath: "/tmp/th-pty-\(UUID().uuidString.prefix(12))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = PtydConfiguration(executable: TestPaths.checkout.appendingPathComponent("macos/.build/opencode/cascade-ptyd"),
                                   directory: directory, socketPath: directory.appendingPathComponent("pty.sock").path)
    let shell = DetachedShell(pairKey: "build:fixture", cwd: directory.path, shellPath: "/bin/sh", configurationProvider: { config })
    try await shell.waitUntilReady()
    let control = PtydClient(onEvent: { _ in })
    let hello = try await control.connect(path: config.socketPath)
    defer { control.close(); _ = kill(hello.pid, SIGTERM) }
    func settles(_ expected: Bool) async throws -> Bool {
        for _ in 0..<50 {
            if try await shell.atShell() == expected { return true }
            try await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
    #expect(try await settles(true))
    try await shell.submit("sleep 30")
    #expect(try await settles(false))
    try await shell.interrupt()
    #expect(try await settles(true))
    let created: [PtyInfo] = try await control.request(.init(op: "list"))
    let adopter = DetachedShell(pairKey: "build:fixture", cwd: directory.path, shellPath: "/bin/sh", configurationProvider: { config })
    try await adopter.waitUntilReady()
    let after: [PtyInfo] = try await control.request(.init(op: "list"))
    #expect(created.count == 1 && after.map(\.id) == created.map(\.id))
    #expect(try await adopter.atShell())
    // A shell ended from the log popover is replaced, not reused, on the next build.
    let _: Bool = try await control.request(.init(op: "kill", term: created[0].id))
    for _ in 0..<50 {
        let left: [PtyInfo] = try await control.request(.init(op: "list"))
        if left.isEmpty { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    try await shell.waitUntilReady()
    let replaced: [PtyInfo] = try await control.request(.init(op: "list"))
    #expect(replaced.count == 1 && replaced[0].id != created[0].id)
    #expect(try await settles(true))
    shell.close(); adopter.close()
}

@MainActor @Test func detachedShellGridFitsTheLogPopoverRatherThanAWideDefault() {
    let grid = DetachedShell.grid(fitting: BuildLog.size, font: CodeFont(size: 13))
    // 420 pt of a 13 pt monospaced face is some fifty columns, nowhere near the 120 default.
    #expect((40...70).contains(Int(grid.cols)) && (20...50).contains(Int(grid.rows)))
    let larger = DetachedShell.grid(fitting: BuildLog.size, font: CodeFont(size: 20))
    #expect(larger.cols < grid.cols && larger.rows < grid.rows)
    #expect(DetachedShell.grid(fitting: .zero, font: CodeFont(size: 13)) == (20, 5))
}

@Test func aRunWithItsOwnDataFolderGetsItsOwnDaemonSocket() throws {
    let env = ["TMPDIR": "/tmp/"]
    let installed = try PtydConfiguration.defaultSocket(environment: env)
    let dev = try PtydConfiguration.defaultSocket(environment: env, dataDirectory: "/work/macos/.build/dev-data")
    #expect(installed.hasSuffix("/cascade-oc-ptyd.sock"))
    #expect(dev != installed)
    #expect(dev == (try PtydConfiguration.defaultSocket(environment: env, dataDirectory: "/work/macos/.build/dev-data/")))
    #expect(dev != (try PtydConfiguration.defaultSocket(environment: env, dataDirectory: "/work/other")))
}

/// A development build run from one of the installed app's terminals inherits that daemon's
/// `CASCADE_PTYD_SOCK`. It still gets the daemon named for its own data folder.
@Test func aSocketInheritedFromATerminalIsNeverUsed() throws {
    let env = ["TMPDIR": "/tmp/", "CASCADE_PTYD_SOCK": "/tmp/installed/cascade-native-ptyd.sock"]
    let folder = "/work/macos/.build/dev-data"
    let dev = try PtydConfiguration.resolved(arguments: ["Cascade", "--data-dir", folder], environment: env, dataDirectory: folder)
    #expect(dev.socketPath == (try PtydConfiguration.defaultSocket(environment: env, dataDirectory: folder)))
    #expect(dev.directory.path == folder + "/ptyd-native-spike")
    let installed = try PtydConfiguration.resolved(arguments: ["Cascade"], environment: env, dataDirectory: nil)
    #expect(installed.socketPath == (try PtydConfiguration.defaultSocket(environment: env)))
    let chosen = try PtydConfiguration.resolved(arguments: ["Cascade", "--pty-socket", "/tmp/chosen.sock"], environment: env, dataDirectory: folder)
    #expect(chosen.socketPath == "/tmp/chosen.sock")
}

@Test func aLongTemporaryFolderNeverMakesAnOverlongSocketPath() throws {
    // The longest TMPDIR the installed app's socket name still uses: 69 bytes.
    let prefix = "/tmp/cascade-socket-test-"
    let tmp = prefix + String(repeating: "x", count: 68 - prefix.count) + "/"
    try? FileManager.default.removeItem(atPath: tmp)
    try FileManager.default.createDirectory(atPath: tmp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(atPath: tmp) }
    let env = ["TMPDIR": tmp]
    #expect(try PtydConfiguration.defaultSocket(environment: env).hasPrefix(tmp))
    for folder in ["/", "/work/macos/.build/dev-data", "/a/much/longer/data/folder/for/a/checkout/somewhere/else"] {
        let socket = try PtydConfiguration.defaultSocket(environment: env, dataDirectory: folder)
        #expect(socket.utf8.count < 104, "\(socket)")
    }
}
