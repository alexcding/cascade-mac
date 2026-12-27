import AppKit
import SwiftUI
import GhosttyTerminal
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
    try "#!/bin/sh\nexec /bin/bash --noprofile --norc -i\n".write(to: shell, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
    let agent = directory.appendingPathComponent("claude")
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/cc")
    compiler.arguments = [root.appendingPathComponent("macos/scripts/agent-echo-fixture.c").path, "-o", agent.path]
    compiler.standardOutput = FileHandle.nullDevice; compiler.standardError = FileHandle.nullDevice
    try compiler.run(); compiler.waitUntilExit()
    try #require(compiler.terminationStatus == 0)
    let config = PtydConfiguration(executable: root.appendingPathComponent("crates/cascade-ptyd/target/debug/cascade-ptyd"),
        directory: directory, socketPath: directory.appendingPathComponent("daemon.sock").path)
    let host = PtydHost(configuration: config), log = EventLog()
    let control = PtydClient(onEvent: log.append)
    let hello = try await host.connect(client: control)
    defer { control.close(); _ = kill(hello.pid, SIGTERM) }
    let term: PtyInfo = try await control.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path,
        pairKey: "agent", stateResponseOwner: PtyHello.stateResponseOwnerVersion)))
    defer { _ = kill(Int32(term.pid), SIGTERM) }
    let session = TerminalSession(pairKey: "agent", cwd: directory.path, configuration: config)
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    view.delegate = session.surface; view.controller = session.surface.controller; view.configuration = session.surface.configuration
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
    try #require(foreground.pgid != nil)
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
    try await TranscriptChatModel.typing(into: { session })("one line", [], "\r", {})
    #expect(try await log.receives("\u{1b}[200~one line\u{1b}[201~\r"))
    // A paired phone's message, held for its agent: each file in a paste of its own, then the words, then one Return.
    let files = ["/tmp/a.jpg", "/tmp/b.pdf"].map { ChatAttachment(path: $0, name: $0) }
    try await TranscriptChatModel.typing(into: { session }, agentPgid: try #require(foreground.pgid))("with files", files, "\r", {})
    #expect(try await log.receives("\u{1b}[200~/tmp/a.jpg \u{1b}[201~\u{1b}[200~/tmp/b.pdf \u{1b}[201~\u{1b}[200~with files\u{1b}[201~\r"))
    // A command sent mid-turn goes by the key that queues it, and leaves the prompt free for the next.
    for text in ["/compact", "/review"] {
        try await TranscriptChatModel.typing(into: { session }, agentPgid: try #require(foreground.pgid))(text, [], "\t", {})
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
    #expect(try await log.receives("said to it"))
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
    _ = kill(try #require(foreground.pgid), SIGTERM)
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
    let config = PtydConfiguration(executable: root.appendingPathComponent("crates/cascade-ptyd/target/debug/cascade-ptyd"),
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
    for _ in 0..<100 {
        if log.text.contains("PTY_READY") { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.text.contains("PTY_READY"))
    let resources = try await NativeResourceUsageService(api: nil, pty: config).sample()
    #expect(resources.processes.contains { $0.pid == hello.pid && $0.group == .terminals })
    #expect(resources.processes.contains { $0.pid == Int32(terminal.pid) && $0.group == .terminals })
    #expect(Set(resources.processes.map(\.pid)).count == resources.processes.count)
    let _: String? = try await client.request(.init(op: "write", term: terminal.id, data: "UNICODE_é_日本語_🦀\n"))
    let _: String? = try await client.request(.init(op: "resize", term: terminal.id, cols: 101, rows: 31))
    for _ in 0..<100 {
        if log.text.contains("UNICODE_é_日本語_🦀") { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.text.contains("UNICODE_é_日本語_🦀"))
    // Every byte must survive both input and output. No decoder may replace
    // invalid UTF-8, interpret C1 bytes, or hold an incomplete codepoint back.
    let binaryStart = log.bytes.count
    let binary = Data((0...255).map(UInt8.init))
    let _: String? = try await client.request(.init(op: "write", term: terminal.id, bytes: binary))
    for _ in 0..<100 {
        if log.bytes.count >= binaryStart + binary.count { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.bytes.dropFirst(binaryStart) == binary)
    let splitStart = log.bytes.count
    let _: String? = try await client.request(.init(op: "write", term: terminal.id, bytes: Data([0xf0, 0x9f])))
    for _ in 0..<100 {
        if log.bytes.count >= splitStart + 2 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.bytes.dropFirst(splitStart) == Data([0xf0, 0x9f]))
    let splitSnapshot: PtyAttachment = try await client.request(.init(op: "attach", term: terminal.id))
    #expect(splitSnapshot.bytes.suffix(2) == Data([0xf0, 0x9f]))
    let _: String? = try await client.request(.init(op: "write", term: terminal.id, bytes: Data([0xa6, 0x80])))
    for _ in 0..<100 {
        if log.bytes.count >= splitStart + 4 { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.bytes.dropFirst(splitStart) == Data("🦀".utf8))
    let snapshot: PtyAttachment = try await client.request(.init(op: "attach", term: terminal.id))
    #expect(snapshot.live && snapshot.bytes == log.bytes)
    #expect(snapshot.truncated == false)
    let events = log.events
    let sequences = events.filter { $0.ev == "data" }.compactMap(\.seq)
    #expect(sequences == sequences.sorted())
    #expect(Set(sequences).count == sequences.count)
    let states = events.compactMap(\.stateSeq)
    #expect(states == Array(UInt64(1)...UInt64(states.count)))
    let resized = try #require(events.first { $0.ev == "resize" })
    #expect(resized.cols == 101 && resized.rows == 31)
    let _: String? = try await client.request(.init(op: "flow", term: terminal.id, pause: true))
    let secondLog = EventLog()
    let second = PtydClient(onEvent: { secondLog.append($0) })
    defer { second.close() }
    let secondHello = try await second.connect(path: config.socketPath)
    #expect(secondHello.pid == hello.pid)
    let terms: [PtyInfo] = try await second.request(.init(op: "list"))
    #expect(terms.first?.pid == terminal.pid)
    let restored: PtyAttachment = try await second.request(.init(op: "attach", term: terminal.id))
    #expect(restored.bytes == snapshot.bytes)
    // Another client attaching, resuming, or disconnecting must not release the
    // first client's pause. Allow the daemon's in-flight batch to finish first.
    let _: String? = try await second.request(.init(op: "flow", term: terminal.id, pause: false))
    let third = PtydClient(onEvent: { _ in })
    _ = try await third.connect(path: config.socketPath)
    third.close()
    try await Task.sleep(for: .milliseconds(100))
    let _: String? = try await second.request(.init(op: "write", term: terminal.id, data: "PAUSE_OWNERSHIP\n"))
    try await Task.sleep(for: .milliseconds(150))
    #expect(!secondLog.text.contains("PAUSE_OWNERSHIP"))

    let _: String? = try await second.request(.init(op: "flow", term: terminal.id, pause: true))
    client.close() // Release this client's pause, but preserve the second's.
    try await Task.sleep(for: .milliseconds(150))
    #expect(!secondLog.text.contains("PAUSE_OWNERSHIP"))
    let _: String? = try await second.request(.init(op: "flow", term: terminal.id, pause: false))
    let _: String? = try await second.request(.init(op: "write", term: terminal.id, data: "AFTER_RECONNECT\n"))
    for _ in 0..<100 {
        if secondLog.text.contains("AFTER_RECONNECT") { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(secondLog.text.contains("AFTER_RECONNECT"))
    #expect(secondLog.text.contains("PAUSE_OWNERSHIP"))
    // Exceed the output ring with real PTY output. A fresh renderer must reject
    // this tail, while the live shell and connected client continue progressing.
    let large = String(repeating: "history_line\n", count: 30_000) + "HISTORY_END\n"
    let _: String? = try await second.request(.init(op: "write", term: terminal.id, data: large))
    for _ in 0..<200 {
        if secondLog.text.contains("HISTORY_END") { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(secondLog.text.contains("HISTORY_END"))
    let truncated: PtyAttachment = try await second.request(.init(op: "attach", term: terminal.id))
    #expect(truncated.live && truncated.truncated == true)
    #expect(String(decoding: truncated.bytes, as: UTF8.self).contains("HISTORY_END"))
    #expect(truncated.bytes.count <= 256 * 1024)
    #expect(throws: PtyError.self) { try truncated.validateReplay() }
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
    let config = PtydConfiguration(executable: root.appendingPathComponent("crates/cascade-ptyd/target/debug/cascade-ptyd"),
                                   directory: directory, socketPath: directory.appendingPathComponent("pty.sock").path)
    let log = EventLog(), otherLog = EventLog()
    let client = PtydClient(onEvent: log.append), other = PtydClient(onEvent: otherLog.append)
    let hello = try await PtydHost(configuration: config).connect(client: client)
    defer { client.close(); other.close(); _ = kill(hello.pid, SIGTERM) }
    _ = try await other.connect(path: config.socketPath)
    let mine: PtyInfo = try await client.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path, pairKey: "mine")))
    let theirs: PtyInfo = try await other.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path, pairKey: "theirs")))
    #expect(try await log.receives("PTY_READY"))
    #expect(try await otherLog.receives("PTY_READY"))

    // Once the other terminal's output has reached its own connection, this connection's next
    // frames show whether it was sent any: it hears only its own.
    let _: String? = try await other.request(.init(op: "write", term: theirs.id, data: "THEIRS\n"))
    #expect(try await otherLog.receives("THEIRS"))
    let _: String? = try await client.request(.init(op: "write", term: mine.id, data: "MINE\n"))
    #expect(try await log.receives("MINE"))
    #expect(log.events.allSatisfy { $0.id == mine.id })

    // Attaching adds the other terminal from then on.
    let attached: PtyAttachment = try await client.request(.init(op: "attach", term: theirs.id))
    #expect(String(decoding: attached.bytes, as: UTF8.self).contains("THEIRS"))
    let _: String? = try await other.request(.init(op: "write", term: theirs.id, data: "AFTER_ATTACH\n"))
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
    let config = PtydConfiguration(executable: root.appendingPathComponent("crates/cascade-ptyd/target/debug/cascade-ptyd"),
                                   directory: directory, socketPath: directory.appendingPathComponent("pty.sock").path)
    let host = PtydHost(configuration: config), log = EventLog()
    let client = PtydClient(onEvent: log.append)
    let hello = try await host.connect(client: client)
    defer { client.close(); _ = kill(hello.pid, SIGTERM) }
    try hello.validateInputAcknowledgements()
    let terminal: PtyInfo = try await client.request(.init(op: "create", opts: .init(cwd: directory.path, shell: shell.path, pairKey: "blocked-input")))
    for _ in 0..<100 {
        if log.text.contains("INPUT_READY") { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(log.text.contains("INPUT_READY"))
    let _: Bool? = try await client.request(.init(op: "write", term: terminal.id, bytes: Data(repeating: 97, count: 1024 * 1024)))
    do {
        let _: Bool? = try await client.request(.init(op: "write", term: terminal.id, bytes: Data(repeating: 98, count: 64 * 1024)))
        Issue.record("Overflow was falsely acknowledged")
    } catch { #expect(error.localizedDescription.contains("queue is full")) }
    do {
        let _: Bool? = try await client.request(.init(op: "write", term: "missing-terminal", data: "never accepted"))
        Issue.record("Missing terminal write was falsely acknowledged")
    } catch { #expect(error.localizedDescription.contains("no longer exists")) }
    let terms: [PtyInfo] = try await client.request(.init(op: "list"))
    #expect(terms.first?.pid == terminal.pid)
    await host.quit(client: client, hello: hello)
}


@MainActor @Test(.timeLimit(.minutes(1))) func appSessionRestoresLargeHistoryAndParserStateIntoFreshNativeSurfaces() async throws {
    _ = NSApplication.shared
    let root = TestPaths.checkout
    let directory = URL(fileURLWithPath: "/tmp/th-state-\(UUID().uuidString.prefix(12))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let shell = directory.appendingPathComponent("fixture-shell")
    try "#!/bin/sh\n/bin/stty raw -echo || exit 1\nprintf '%s\\n' \"$TERM\" \"$TERM_PROGRAM\" \"$TERM_PROGRAM_VERSION\" \"$TERMINFO\" > environment\n/usr/bin/tput colors > colors\n/bin/cat '\(directory.path)/startup'\nexec /bin/cat\n".write(to: shell, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
    var text = ""
    // Well under the 8 MB of scrollback the daemon keeps (`cascade-vt` terminal.c): at some 8,000 lines of this width
    // the order of the resizes decides whether the oldest are dropped.
    for line in 0..<6000 { text += "history \(line) styled \u{1B}[32m日本語🦀\u{1B}[0m line\r\n" }
    let restoredDirectory = directory.appendingPathComponent("restored worktree")
    try FileManager.default.createDirectory(at: restoredDirectory, withIntermediateDirectories: true)
    var uri = URLComponents(url: restoredDirectory, resolvingAgainstBaseURL: false)!
    uri.host = "localhost"
    text += "\u{1B}]0;Restored fixture title\u{07}\u{1B}]7;\(uri.string!)\u{07}"
    text += "PRIMARY_MARKER\u{1B}[5;9H\u{1B}7\u{1B}[?1049hALT_MARKER\r\nSPLIT_"
    let startup = Data(text.utf8) + Data([0xf0, 0x9f])
    try startup.write(to: directory.appendingPathComponent("startup"))
    let config = PtydConfiguration(executable: root.appendingPathComponent("crates/cascade-ptyd/target/debug/cascade-ptyd"),
                                   directory: directory, socketPath: directory.appendingPathComponent("pty.sock").path)
    let host = PtydHost(configuration: config)
    let log = EventLog()
    let control = PtydClient(onEvent: log.append)
    let hello = try await host.connect(client: control)
    defer { control.close(); _ = kill(hello.pid, SIGTERM) }
    try hello.validateSnapshots()
    try hello.validateIdentityResponseOwner()
    try hello.validateGeometryResponseOwner()
    let _: PtyHello = try await control.request(.init(op: "hello", dataEncoding: "base64", snapshotRevision: PtySnapshot.revision))
    let originalProfile = try PtyTerminalProfile.current()
    let movedBundle = directory.appendingPathComponent("temporary-bundle-terminfo")
    try FileManager.default.copyItem(at: URL(fileURLWithPath: originalProfile.terminfoDirectory), to: movedBundle)
    let profile = PtyTerminalProfile(version: originalProfile.version, terminfoDirectory: movedBundle.path)
    let term: PtyInfo = try await control.request(.init(op: "create", opts: .init(
        cwd: directory.path, shell: shell.path, pairKey: "app-snapshot",
        stateResponseOwner: PtyHello.identityResponseOwnerVersion, terminalProfile: profile,
        geometryResponseOwner: PtyHello.geometryResponseOwnerVersion,
        geometry: PtyGeometry(.init(columns: 80, rows: 24, cellWidthPixels: 9, cellHeightPixels: 18)))))
    #expect(term.geometryResponseOwner == PtyHello.geometryResponseOwnerVersion)
    let durableProfile = try #require(term.terminalProfile)
    #expect(durableProfile.version == profile.version)
    #expect(durableProfile.terminfoDirectory != profile.terminfoDirectory)
    #expect(try Data(contentsOf: URL(fileURLWithPath: durableProfile.terminfoDirectory).appendingPathComponent("78/xterm-ghostty"))
        == Data(contentsOf: movedBundle.appendingPathComponent("78/xterm-ghostty")))
    try FileManager.default.removeItem(at: movedBundle)
    defer { _ = kill(Int32(term.pid), SIGTERM) }
    for _ in 0..<200 {
        if log.bytes.count >= startup.count { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(log.bytes == startup)
    #expect(try String(contentsOf: directory.appendingPathComponent("environment"), encoding: .utf8)
        == "xterm-ghostty\nghostty\n\(profile.version)\n\(durableProfile.terminfoDirectory)\n")
    #expect(try String(contentsOf: directory.appendingPathComponent("colors"), encoding: .utf8) == "256\n")
    let tail: PtyAttachment = try await control.request(.init(op: "attach", term: term.id))
    #expect(tail.truncated == true)

    func mount(_ session: TerminalSession, width: CGFloat) -> NSWindow {
        let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: width, height: 420))
        view.delegate = session.surface; view.controller = session.surface.controller
        view.configuration = session.surface.configuration
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        view.layoutSubtreeIfNeeded()
        view.setSurfaceVisible(false)
        return window
    }
    let first = TerminalSession(pairKey: "app-snapshot", cwd: directory.path, configuration: config)
    let firstWindow = mount(first, width: 800)
    defer { first.disconnect(); firstWindow.contentView = nil; firstWindow.close() }
    await first.start()
    try await first.waitUntilReady()
    #expect(first.shellPID == term.pid && first.termID == term.id)
    for _ in 0..<100 {
        if first.surface.title == "Restored fixture title" && first.surface.workingDirectory == restoredDirectory.path { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(first.surface.title == "Restored fixture title")
    #expect(first.surface.workingDirectory == restoredDirectory.path)
    #expect((firstWindow.contentView as? WorkspaceTerminalView)?.directory == restoredDirectory.path)
    #expect(await first.viewportText()?.contains("ALT_MARKER") == true)
    let _: Bool? = try await control.request(.init(op: "write", term: term.id, bytes: Data([0xa6, 0x80])))
    for _ in 0..<100 {
        if await first.viewportText()?.contains("SPLIT_🦀") == true { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await first.viewportText()?.contains("SPLIT_🦀") == true)
    let originalSurface = try #require(first.surface.surface)
    let originalGeneration = first.surfaceGeneration
    let beforeFont = try await currentGeometry()
    first.setStyle(TerminalStyle(font: CodeFont(family: "Menlo", size: 20)))
    var afterFont = try await currentGeometry()
    for _ in 0..<100 {
        if afterFont.cellHeightPixels != beforeFont.cellHeightPixels { break }
        try await Task.sleep(for: .milliseconds(10))
        afterFont = try await currentGeometry()
    }
    #expect(first.styleError == nil && first.surface.surface === originalSurface)
    #expect(first.surfaceGeneration == originalGeneration && first.shellPID == term.pid && first.termID == term.id)
    #expect(afterFont.cellHeightPixels != beforeFont.cellHeightPixels)
    #expect(await first.viewportText()?.contains("SPLIT_🦀") == true)
    first.setStyle(TerminalStyle())
    await first.stopConnecting()
    firstWindow.contentView = nil

    func currentGeometry() async throws -> PtyGeometry {
        let snapshot = try await PtySnapshotDownloader(client: control).fetch(term: term.id)
        return try #require(snapshot.header.geometry)
    }
    func sizeReply(_ geometry: PtyGeometry) -> String {
        "\u{1B}[4;\(UInt32(geometry.rows) * geometry.cellHeightPixels);\(UInt32(geometry.cols) * geometry.cellWidthPixels)t\u{1B}[6;\(geometry.cellHeightPixels);\(geometry.cellWidthPixels)t\u{1B}[8;\(geometry.rows);\(geometry.cols)t"
    }
    let identityQuery = "\u{1B}[c\u{1B}[>c\u{1B}[=c\u{1B}[>q\u{1B}P+q544e\u{1B}\\\u{1B}[14t\u{1B}[16t\u{1B}[18t"
    let identityReply = "\u{1B}[?62;22;52c\u{1B}[>1;10;0c\u{1B}P>|ghostty \(profile.version)\u{1B}\\\u{1B}P1+r544E=787465726D2D67686F73747479\u{1B}\\"
    let offlineReply = identityReply + sizeReply(try await currentGeometry())
    let offlineStart = log.bytes.count
    let _: Bool? = try await control.request(.init(op: "write", term: term.id, data: identityQuery))
    for _ in 0..<100 {
        if log.bytes.count >= offlineStart + identityQuery.utf8.count + offlineReply.utf8.count { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(String(decoding: log.bytes.dropFirst(offlineStart), as: UTF8.self) == identityQuery + offlineReply)

    let second = TerminalSession(pairKey: "app-snapshot", cwd: directory.path, configuration: config)
    let secondWindow = mount(second, width: 960)
    defer { second.disconnect(); secondWindow.contentView = nil; secondWindow.close() }
    await second.start()
    try await second.waitUntilReady()
    #expect(second.shellPID == term.pid && second.termID == term.id)
    for _ in 0..<100 {
        if second.surface.title == "Restored fixture title" && second.surface.workingDirectory == restoredDirectory.path { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(second.surface.title == "Restored fixture title")
    #expect(second.surface.workingDirectory == restoredDirectory.path)
    #expect((secondWindow.contentView as? WorkspaceTerminalView)?.directory == restoredDirectory.path)
    #expect(await second.viewportText()?.contains("SPLIT_🦀") == true)
    let _: Bool? = try await control.request(.init(op: "write", term: term.id,
        data: "\u{1B}[?1049l\u{1B}8AFTER_SAVED_CURSOR"))
    for _ in 0..<100 {
        if await second.viewportText()?.contains("AFTER_SAVED_CURSOR") == true { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await second.viewportText()?.contains("PRIMARY_MARKER") == true)
    #expect(await second.viewportText()?.contains("AFTER_SAVED_CURSOR") == true)
    #expect(second.surface.surface?.performBindingAction("scroll_to_top") == true)
    for _ in 0..<100 {
        if await second.viewportText()?.hasPrefix("history 0 ") == true { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await second.viewportText()?.hasPrefix("history 0 ") == true)
    let liveGrid = await second.liveGridText()
    #expect(liveGrid?.contains("AFTER_SAVED_CURSOR") == true)
    #expect(liveGrid?.contains("history 0 ") == false)
    #expect(await second.viewportText()?.hasPrefix("history 0 ") == true)
    // The view keeps its physical size while the daemon changes the logical
    // grid. Subsequent output and its cursor query must observe the ordered grid.
    let observer = TerminalSession(pairKey: "app-snapshot", cwd: directory.path, configuration: config)
    let observerWindow = mount(observer, width: 800)
    defer { observer.disconnect(); observerWindow.contentView = nil; observerWindow.close() }
    await observer.start()
    try await observer.waitUntilReady()
    #expect(observer.shellPID == term.pid)
    let observedGeometry = try await currentGeometry()
    let observedReply = identityReply + sizeReply(observedGeometry)
    let identityStart = log.bytes.count
    let _: Bool? = try await control.request(.init(op: "write", term: term.id, data: identityQuery))
    for _ in 0..<100 {
        if log.bytes.count >= identityStart + identityQuery.utf8.count + observedReply.utf8.count { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(200))
    #expect(String(decoding: log.bytes.dropFirst(identityStart), as: UTF8.self) == identityQuery + observedReply)
    let modeStart = log.bytes.count
    let modeQuery = "\u{1B}[?2048h"
    let modeReply = "\u{1B}[48;\(observedGeometry.rows);\(observedGeometry.cols);\(UInt32(observedGeometry.rows) * observedGeometry.cellHeightPixels);\(UInt32(observedGeometry.cols) * observedGeometry.cellWidthPixels)t"
    let _: Bool? = try await control.request(.init(op: "write", term: term.id, data: modeQuery))
    for _ in 0..<100 {
        if log.bytes.count >= modeStart + modeQuery.utf8.count + modeReply.utf8.count { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(100))
    #expect(String(decoding: log.bytes.dropFirst(modeStart), as: UTF8.self) == modeQuery + modeReply)
    let beforeResize = log.bytes.count
    let _: Bool? = try await control.request(.init(op: "resize", term: term.id, cols: 37, rows: 19,
        geometry: PtyGeometry(.init(columns: 37, rows: 19, cellWidthPixels: 9, cellHeightPixels: 18))))
    let _: Bool? = try await control.request(.init(op: "write", term: term.id,
        data: "\u{1B}[2J\u{1B}[H" + String(repeating: "x", count: 40) + "\u{1B}[6n"))
    for _ in 0..<100 {
        if String(decoding: log.bytes.dropFirst(beforeResize), as: UTF8.self).contains("\u{1B}[2;4R") { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(String(decoding: log.bytes.dropFirst(beforeResize), as: UTF8.self).contains("\u{1B}[2;4R"))
    // Let both renderers consume the query and its echoed response. Exactly
    // one response must reach the program even with two native surfaces.
    try await Task.sleep(for: .milliseconds(200))
    #expect(String(decoding: log.bytes.dropFirst(beforeResize), as: UTF8.self)
        .components(separatedBy: "\u{1B}[2;4R").count == 2)
    #expect(String(decoding: log.bytes.dropFirst(beforeResize), as: UTF8.self)
        .components(separatedBy: "\u{1B}[48;19;37;342;333t").count == 2)
    await observer.stopConnecting()
    observerWindow.contentView = nil
    let _: Bool? = try await control.request(.init(op: "write", term: term.id, data: "\u{1B}]7;\u{07}"))
    let restoredView = try #require(secondWindow.contentView as? WorkspaceTerminalView)
    for _ in 0..<100 {
        if restoredView.directory == nil { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(restoredView.directory == nil)
    await second.stopConnecting()
    try await host.stopExisting()
    #expect(!FileManager.default.fileExists(atPath: durableProfile.terminfoDirectory))
}

@MainActor @Test(.timeLimit(.minutes(1))) func nativeZshIntegrationPreservesStartupFilesAndRestoresChangedWorkingDirectory() async throws {
    _ = NSApplication.shared
    let root = TestPaths.checkout
    let directory = URL(fileURLWithPath: "/private/tmp/th-zsh-\(UUID().uuidString.prefix(12))")
    let home = directory.appendingPathComponent("home")
    let originalStartup = directory.appendingPathComponent("original config")
    let startup = directory.appendingPathComponent("relocated config")
    let workspace = directory.appendingPathComponent("workspace")
    let changed = workspace.appendingPathComponent("next folder 日本語")
    for path in [home, originalStartup, startup, changed] {
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    defer { try? FileManager.default.removeItem(at: directory) }
    let files: [URL: String] = [
        originalStartup.appendingPathComponent(".zshenv"): "print -r -- env >> \"$HOME/startup.log\"\nexport ZDOTDIR='\(startup.path)'\n",
        startup.appendingPathComponent(".zprofile"): "print -r -- profile >> \"$HOME/startup.log\"\n",
        startup.appendingPathComponent(".zshrc"): "print -r -- rc >> \"$HOME/startup.log\"\nPROMPT='USER_PROMPT> '\nprecmd() { print -r -- user-hook >> \"$HOME/hooks.log\"; }\n",
        startup.appendingPathComponent(".zlogin"): "print -r -- login >> \"$HOME/startup.log\"\n",
    ]
    for (path, text) in files { try text.write(to: path, atomically: true, encoding: .utf8) }
    let config = PtydConfiguration(executable: root.appendingPathComponent("crates/cascade-ptyd/target/debug/cascade-ptyd"),
                                   directory: directory, socketPath: directory.appendingPathComponent("pty.sock").path)
    // Isolate only this daemon's child environment; no user shell configuration
    // or history is read or modified by the integration test.
    let process = Process()
    process.executableURL = config.executable
    process.arguments = [directory.path]
    var environment = ProcessInfo.processInfo.environment
    environment["CASCADE_PTYD_SOCK"] = config.socketPath
    environment["HOME"] = home.path
    environment["ZDOTDIR"] = originalStartup.path
    environment["SHELL"] = "/bin/zsh"
    environment["HISTFILE"] = "/dev/null"
    process.environment = environment
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    try process.run()
    for _ in 0..<100 {
        if FileManager.default.fileExists(atPath: config.socketPath) { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    let log = EventLog()
    let control = PtydClient(onEvent: log.append)
    let hello = try await control.connect(path: config.socketPath)
    defer { control.close(); _ = kill(hello.pid, SIGTERM) }
    try hello.validateShellIntegration()
    // Watch the shell the pane creates, which this connection never attaches to.
    let _: PtyHello = try await control.request(.init(op: "hello", eventScope: "all"))
    func mount(_ session: TerminalSession) -> NSWindow {
        let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 420))
        view.delegate = session.surface; view.controller = session.surface.controller
        view.configuration = session.surface.configuration
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        view.layoutSubtreeIfNeeded(); view.setSurfaceVisible(false)
        return window
    }
    let first = TerminalSession(pairKey: "native-zsh", cwd: workspace.path, configuration: config)
    let firstWindow = mount(first)
    defer { first.disconnect(); firstWindow.contentView = nil; firstWindow.close() }
    await first.start()
    try await first.waitUntilReady()
    for _ in 0..<200 {
        if first.surface.workingDirectory == workspace.path { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    try #require(first.surface.workingDirectory == workspace.path)
    #expect(await first.viewportText()?.contains("USER_PROMPT>") == true)
    #expect(try String(contentsOf: home.appendingPathComponent("startup.log"), encoding: .utf8) == "env\nprofile\nrc\nlogin\n")
    let terms: [PtyInfo] = try await control.request(.init(op: "list"))
    let term = try #require(terms.first)
    #expect(term.geometryResponseOwner == PtyHello.geometryResponseOwnerVersion)
    let resources = try #require(term.terminalProfile?.resourcesDirectory)
    #expect(resources.hasPrefix(directory.path))
    #expect(FileManager.default.isReadableFile(atPath: resources + "/shell-integration/zsh/.zshenv"))
    try await first.submit("cd -- '\(changed.path)'; false")
    for _ in 0..<200 {
        if first.surface.workingDirectory == changed.path { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(first.surface.workingDirectory == changed.path)
    #expect((firstWindow.contentView as? WorkspaceTerminalView)?.directory == changed.path)
    #expect(log.text.contains("\u{1B}]133;A") && log.text.contains("\u{1B}]133;B") && log.text.contains("\u{1B}]133;C"))
    #expect(log.text.contains("\u{1B}]133;D;1"))
    await first.stopConnecting()
    firstWindow.contentView = nil
    let second = TerminalSession(pairKey: "native-zsh", cwd: workspace.path, configuration: config)
    let secondWindow = mount(second)
    defer { second.disconnect(); secondWindow.contentView = nil; secondWindow.close() }
    await second.start()
    try await second.waitUntilReady()
    #expect(second.shellPID == term.pid && second.termID == term.id)
    #expect(second.surface.workingDirectory == changed.path)
    #expect((secondWindow.contentView as? WorkspaceTerminalView)?.directory == changed.path)
    #expect(try String(contentsOf: home.appendingPathComponent("startup.log"), encoding: .utf8) == "env\nprofile\nrc\nlogin\n")
    #expect(try String(contentsOf: home.appendingPathComponent("hooks.log"), encoding: .utf8).components(separatedBy: "user-hook").count >= 3)
    for (path, text) in files { #expect(try String(contentsOf: path, encoding: .utf8) == text) }
    await second.stopConnecting()
    try await PtydHost(configuration: config).stopExisting()
    #expect(!FileManager.default.fileExists(atPath: resources))
}

/// The build's shell has no view, so nothing here mounts a surface: the daemon alone must
/// create the shell, take the command, report it running, and hand the same shell to a
/// second connection.
@MainActor @Test(.timeLimit(.minutes(1))) func detachedShellRunsACommandWithNoView() async throws {
    let directory = URL(fileURLWithPath: "/tmp/th-pty-\(UUID().uuidString.prefix(12))")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: directory) }
    let config = PtydConfiguration(executable: TestPaths.checkout.appendingPathComponent("crates/cascade-ptyd/target/debug/cascade-ptyd"),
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
    #expect(created.count == 1 && after.map(\.id) == created.map(\.id) && created[0].geometryResponseOwner == nil)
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
    #expect(installed.hasSuffix("/cascade-native-ptyd.sock"))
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
