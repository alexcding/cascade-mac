import AppKit
import Testing
@testable import Cascade

/// Words typed at a real shell's prompt as they are said, taken back and typed again as they are heard
/// better, sent only when asked, and left alone once the person types there.
@MainActor @Test(.timeLimit(.minutes(1))) func dictationTypesAndRevisesAtThePromptUntilThePersonTypes() async throws {
    _ = NSApplication.shared
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let control = PtydClient(onEvent: { _ in })
    let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
    defer { control.close(); _ = kill(daemon, SIGTERM) }
    let terminal = TerminalSession(pairKey: "dictated", cwd: fixture.directory.path, configuration: fixture.config, shellPath: fixture.shell)
    let window = mountOffscreen(terminal)
    defer { terminal.disconnect(); window.contentView = nil; window.close() }
    await terminal.start()
    try await terminal.waitUntilReady()
    func line() async -> String {
        let rows = await terminal.liveGridText()?.components(separatedBy: "\n") ?? []
        return rows.last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }?.trimmingCharacters(in: .whitespaces) ?? ""
    }
    func shows(_ text: String) async throws -> Bool {
        for _ in 0..<300 {
            if await line().hasSuffix(text.isEmpty ? "%" : "% " + text) { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("The prompt reads: \(await line())")
        return false
    }
    try #require(try await shows(""))

    let prompt = PromptDictation(session: terminal, target: try await terminal.draftDestination())
    var told = 0
    terminal.watchTyping { told += 1 }
    prompt.show("echo hollow")
    #expect(try await shows("echo hollow"))
    // Faster than the terminal takes them: the last is what counts.
    for words in ["echo hello", "echo hello word", "echo hello world"] { prompt.show(words) }
    #expect(try await shows("echo hello world"))
    // A letter of several marks is not typed until the end.
    prompt.show("echo hello 👩‍💻")
    try await prompt.settle("echo Hello, 世界")
    #expect(try await shows("echo Hello, 世界"))
    try await prompt.settle("")
    #expect(try await shows("") && prompt.typed.isEmpty)
    // Sent: the shell runs it, and nothing of it is left to take back.
    prompt.show("echo sent-$((40 + 2))")
    try await prompt.settle("echo sent-$((40 + 2))", send: true)
    for _ in 0..<300 {
        if await terminal.liveGridText()?.contains("sent-42") == true { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await terminal.liveGridText()?.contains("sent-42") == true)
    #expect(try await shows("") && prompt.typed.isEmpty)
    // Long words go in pieces, and come back out whole.
    let long = "echo " + String(repeating: "word ", count: 90) + "end"
    prompt.show(long.replacingOccurrences(of: "echo", with: "each"))
    try await prompt.settle(long)
    #expect(prompt.typed == long)
    try await prompt.settle("")
    #expect(try await shows(""))
    // Taken back while they are still being typed or sent: nothing is left, and nothing ran.
    let first = Task { try await prompt.settle("echo never-$((1 + 1)) " + long, send: true) }
    try await Task.sleep(for: .milliseconds(40))
    try await prompt.settle("")
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(try await shows("") && prompt.typed.isEmpty)
    #expect(await terminal.liveGridText()?.contains("never-2") == false)
    // Once reserved, the prompt is Return's: no one else's keys come between.
    let target = try await terminal.draftDestination()
    await #expect(throws: (any Error).self, "Nothing was reserved") { try await terminal.submitDraft(to: target) }
    try await terminal.typeDraft("true", to: target, reserving: true)
    await #expect(throws: (any Error).self) { try await terminal.typeDraft("x", to: target) }
    try await terminal.submitDraft(to: target)
    #expect(try await shows(""))
    terminal.watchTyping { told += 1 }
    try await prompt.settle("pwd")
    #expect(try await shows("pwd") && told == 0)

    // The person's own key: nothing of theirs is ever taken back.
    let view = try #require(window.contentView)
    window.makeFirstResponder(view)
    let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: "x", charactersIgnoringModifiers: "x",
                                            isARepeat: false, keyCode: 7))
    view.keyDown(with: key)
    await #expect(throws: CancellationError.self) { try await prompt.settle("") }
    await #expect(throws: CancellationError.self) { try await prompt.settle("pwd", send: true) }
    #expect(try await shows("pwdx"))
    #expect(told == 1 && prompt.typed == "pwd")
}

/// What the terminal answers a program is not the person typing; every key and paste is.
@Test func theTerminalsOwnAnswersAreNoTyping() {
    let answers = ["[I", "[O", "[<0;5;5M", "[M !!", "[12;40R", "[?1;2c", "[>1;10;0c", "[0n", "[?997;1n", "[8;50;140t", "[?2026;2$y",
                   "[?1u", "]11;rgb:0000/0000/0000\u{1b}\\", "P>|ghostty 1.2\u{1b}\\", "_Gi=1;OK\u{1b}\\"]
    for answer in answers { #expect(TerminalPipe.isReport(Data(("\u{1b}" + answer).utf8)), "\(answer)") }
    let keys = ["x", "\r", "\u{7f}", "\u{1b}", "\u{1b}[A", "\u{1b}OA", "\u{1b}[1;2A", "\u{1b}[3~", "\u{1b}[97;5u", "\u{1b}b", "\u{1b}]", "\u{1b}P",
                "\u{1b}[200~pasted\u{1b}[201~", "你好", "[I"]
    for key in keys { #expect(!TerminalPipe.isReport(Data(key.utf8)), "\(key)") }
}
