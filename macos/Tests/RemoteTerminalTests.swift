import AppKit
import Foundation
import Testing

// A paired Mac's session terminal, opened here (`TerminalSession.remote`): it attaches to the
// terminal the other Mac's app made and types into it, and never creates one; its size is asked of that app.
// The relay between the Macs is the backend's (tested there); here the socket is the daemon's own.

@MainActor @Test(.timeLimit(.minutes(1))) func aRemoteTerminalAttachesToTheSessionsTerminalAtItsSizeAndTypesIntoIt() async throws {
    _ = NSApplication.shared
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let control = PtydClient(onEvent: { _ in })
    let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
    defer { control.close(); _ = kill(daemon, SIGTERM) }
    let _: PtyHello = try await control.request(.init(op: "hello", dataEncoding: "base64", snapshotRevision: PtySnapshot.revision))

    // The other Mac's own terminal for the session, as its app makes it.
    let local = TerminalSession(pairKey: "session-r", cwd: fixture.directory.path, paired: true,
                                configuration: fixture.config, shellPath: fixture.shell)
    let localWindow = mountOffscreen(local)
    defer { local.disconnect(); localWindow.contentView = nil; localWindow.close() }
    await local.start()
    try await local.waitUntilReady()
    let before = try await grid(of: try #require(local.termID))

    // Opened here, in a wider view than the other Mac's.
    let socket = fixture.config.socketPath
    let remote = TerminalSession(pairKey: "session-r", cwd: "/elsewhere", paired: true)
    remote.remote = RemoteTerminalSource(name: "Mac mini", socket: { socket })
    let view = WorkspaceTerminalView(frame: NSRect(x: 0, y: 0, width: 1400, height: 700))
    remote.surface.mount(view)
    let remoteWindow = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    remoteWindow.isReleasedWhenClosed = false; remoteWindow.contentView = view
    view.layoutSubtreeIfNeeded(); view.setSurfaceVisible(false)
    defer { remote.disconnect(); remoteWindow.contentView = nil; remoteWindow.close() }
    await remote.start()
    try await remote.waitUntilReady()

    #expect(remote.termID == local.termID && remote.shellPID == local.shellPID, "the same terminal, not a new one")
    let terminals: [PtyInfo] = try await control.request(.init(op: "list"))
    #expect(terminals.filter { $0.pairKey == "session-r" }.count == 1)
    // The wider view did not resize the terminal: it keeps the other Mac's size.
    try await Task.sleep(for: .milliseconds(300))
    #expect(try await grid(of: try #require(remote.termID)) == before)

    // Asked for, that Mac's app makes it as large as there is room for here, both screens drawing it so.
    let model = RemoteTerminalModel(peer: "ab", session: WorkspaceSession(id: "session-r", projectId: "p", workspace: "/w", worktree: "/elsewhere", title: "R",
                                                                          branch: "b", url: "", createdAt: nil), macName: "Mac mini", terminal: remote)
    let room = try #require(remote.roomFor)
    #expect([room.cols, room.rows] != before)
    var asked = [PtyGrid]()
    func settles(_ size: PtyGrid) async throws {
        for _ in 0..<300 where remote.sharedGrid != size || local.sharedGrid != size { try await Task.sleep(for: .milliseconds(10)) }
        #expect(remote.sharedGrid == size && local.sharedGrid == size)
        #expect(try await grid(of: try #require(remote.termID)) == [size.cols, size.rows])
    }
    model.askFit = { asked.append($0); local.fit($0) }
    remote.wantsFit()
    try await settles(room)
    // Used here again, it is that size already: nothing is asked.
    remote.wantsFit()
    try await Task.sleep(for: .milliseconds(400))
    #expect(asked == [room])
    // Someone at that Mac types in it, and has it at their window's size; a click here, and it is this one's.
    let there = PtyGrid(cols: before[0], rows: before[1])
    let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                            characters: "\u{F702}", charactersIgnoringModifiers: "\u{F702}", isARepeat: false, keyCode: 123))
    localWindow.contentView.map { ($0 as? WorkspaceTerminalView)?.keyDown(with: key) }
    try await settles(there)
    view.keyDown(with: key)
    try await settles(room)
    // A window made larger here.
    remoteWindow.setContentSize(NSSize(width: 1000, height: 900))
    view.layoutSubtreeIfNeeded()
    let taller = try #require(remote.roomFor)
    #expect(taller.rows > room.rows && taller.cols < room.cols)
    try await settles(taller)
    // An older Cascade there refuses, and is not asked at each key.
    asked = []
    model.askFit = { asked.append($0); throw BackendError.operation("no") }
    local.surface.fitted = nil
    for _ in 0..<3 { view.keyDown(with: key); try await Task.sleep(for: .milliseconds(300)) }
    #expect(asked.count == 1)

    // Typed here, run there.
    try await remote.writeAgentInput("echo REMOTE_$((40+2))\r")
    for _ in 0..<200 {
        if await local.viewportText()?.contains("REMOTE_42") == true { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await local.viewportText()?.contains("REMOTE_42") == true)
    #expect(await remote.viewportText()?.contains("REMOTE_42") == true)
    #expect(await remote.liveGridText()?.contains("REMOTE_42") == true)

    func grid(of term: String) async throws -> [UInt16] {
        let snapshot = try await PtySnapshotDownloader(client: control).fetch(term: term)
        let geometry = snapshot.header
        return [geometry.cols, geometry.rows]
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func aRemoteTerminalNeverStartsAShellWhenTheSessionHasNone() async throws {
    _ = NSApplication.shared
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let control = PtydClient(onEvent: { _ in })
    let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
    defer { control.close(); _ = kill(daemon, SIGTERM) }

    let socket = fixture.config.socketPath
    let remote = TerminalSession(pairKey: "not-running", cwd: "/elsewhere", paired: true)
    remote.remote = RemoteTerminalSource(name: "Mac mini", socket: { socket })
    let window = mountOffscreen(remote)
    defer { remote.disconnect(); window.contentView = nil; window.close() }
    await remote.start()

    #expect(remote.error?.contains("not running on Mac mini") == true, "\(remote.error ?? "no error")")
    // Over, so the app attaches afresh on the next look or Reconnect rather than keep this one.
    let session = WorkspaceSession(id: "not-running", projectId: "p", workspace: "/w", worktree: "/elsewhere",
                                   title: "Gone", branch: "b", url: "", createdAt: nil)
    let model = RemoteTerminalModel(peer: "ab", session: session, macName: "Mac mini", terminal: remote)
    #expect(model.isOver)
    var state = RemoteSessionStatus(live: true, cli: "old", runID: "before")
    var retries = 0
    model.agentState = { state }
    model.onReconnect = { _ in retries += 1 }
    model.reattachIfReady()
    state.cli = model.agent.rawValue
    state.runID = nil
    model.reattachIfReady()
    #expect(retries == 0)
    state.runID = "replacement"
    model.reattachIfReady()
    model.reattachIfReady()
    #expect(retries == 1)
    let terminals: [PtyInfo] = try await control.request(.init(op: "list"))
    #expect(terminals.isEmpty, "nothing was created")
}

// A session a paired Mac starts here (`AppViewModel.startUnseen`): started with no screen showing
// it, then shown here, the same shell.
@MainActor @Test(.timeLimit(.minutes(1))) func aSessionStartedForAPairedMacRunsUnseenUntilAScreenHereShowsIt() async throws {
    _ = NSApplication.shared
    let fixture = try DaemonFixture()
    defer { fixture.remove() }
    let control = PtydClient(onEvent: { _ in })
    let daemon = try await PtydHost(configuration: fixture.config).connect(client: control).pid
    defer { control.close(); _ = kill(daemon, SIGTERM) }

    let terminal = TerminalSession(pairKey: "session-u", cwd: fixture.directory.path, paired: true,
                                   configuration: fixture.config, shellPath: fixture.shell)
    defer { terminal.disconnect() }
    let unseen = UnseenTerminals()
    unseen.mount(terminal, key: "task:session-u", size: NSSize(width: 900, height: 500))
    await terminal.start()
    try await terminal.waitUntilReady()
    #expect(terminal.isLive && unseen.contains("task:session-u"))
    let shell = terminal.shellPID

    // A screen here shows it: the hidden window lets the view go, and the screen takes it.
    unseen.release("task:session-u")
    #expect(!unseen.contains("task:session-u"))
    let window = mountOffscreen(terminal)
    defer { window.contentView = nil; window.close() }
    try await terminal.writeAgentInput("echo UNSEEN_$((40+2))\r")
    for _ in 0..<200 {
        if await terminal.viewportText()?.contains("UNSEEN_42") == true { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await terminal.viewportText()?.contains("UNSEEN_42") == true)
    #expect(terminal.shellPID == shell, "the same shell")

    // A terminal replaced or gone under its key is let go.
    unseen.mount(terminal, key: "task:session-u", size: NSSize(width: 900, height: 500))
    unseen.keep([:])
    #expect(!unseen.contains("task:session-u"))
}
