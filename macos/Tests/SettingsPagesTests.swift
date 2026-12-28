import AppKit
import Testing
@testable import Cascade

@MainActor func pagesApp() -> AppViewModel {
    _ = NSApplication.shared
    return AppViewModel(creationFactory: NativeCreationFlowFactory(chooseFolder: { nil }),
        shellFactory: NativeShellFeatureFactory(preferences: TestDefaults.store("settings-pages"), fileIcons: nil),
        platformFactory: NativeAppPlatformFactory(configuration: { throw BackendError.configuration("No test terminal") }),
        welcomeStore: TransientWelcomeStore(shown: true),
        selectionStore: TransientSidebarSelectionStore(.overview), orderStore: TransientSidebarOrderStore())
}

private struct PageSettings: SettingsService {
    func config() async throws -> [String: String] {
        ["poll_interval": "60", "jira_poll_interval": "120", "jira_base_url": "https://jira.test", "jira_api_token": "secret",
         "forward_webhooks": "true", "chat_acp_claude": "true", "chat_acp_codex": "false", "worktree_include": ".env\nconfig/*.local"]
    }
    func save(_ patch: [String: String]) async throws {}
    func sounds() async throws -> [ReviewSound] { [ReviewSound(name: "Ping", path: "/System/Library/Sounds/Ping.aiff")] }
    func agentCatalog(cli: String) async -> AgentCatalog? {
        AgentCatalog(models: [.init(id: "one", alias: "one", name: "Model One", efforts: [.init(id: "low", name: "Low"), .init(id: "high", name: "High")], defaultEffort: "high"),
                              .init(id: "two", alias: "two", name: "Model Two", efforts: [], defaultEffort: nil)])
    }
}
private struct PageDiagnostics: DiagnosticsService {
    func snapshot() async throws -> DiagnosticsSnapshot {
        let object: [String: Any] = [
            "counts": ["projects": 1, "links": 2, "events": 1000],
            "projects": [["id": "p", "name": "Cascade", "repo": "org/repo"]],
            "snapshots": ["p": ["open": 4, "lastSynced": "2026-09-12T12:00:00Z", "error": "Sync failed"]],
            "jiraSnapshots": ["board:p": ["tickets": 3, "lastSynced": NSNull(), "error": NSNull()]],
            "ghStats": ["calls": 10, "errors": 1, "avgMs": 42, "maxMs": 900, "inflight": 2, "coalesced": 7]]
        return try JSONDecoder().decode(DiagnosticsSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
private struct PageResources: ResourceUsageService {
    func sample() async throws -> ResourceUsageSample {
        ResourceUsageSample(processes: (1...4).map {
            ProcessResourceCounter(pid: Int32($0 * 100), startedSeconds: 1, startedMicroseconds: 1, name: "process-\($0)", group: .app,
                                   footprintBytes: UInt64($0) * 40_000_000, cpuTicks: 1, sampledTicks: 10)
        }, notes: ["A process could not be read."])
    }
}
private struct PageLogs: LogService {
    func categories() async throws -> [String] { ["event", "worktree"] }
    func entries(category: String, errorsOnly: Bool) async throws -> [LogEntry] {
        try JSONDecoder().decode([LogEntry].self, from: Data(#"""
        [{"seq":1,"category":"event","level":"info","type":"pr_opened","payload":"{\"pr\":{\"number\":42,\"title\":\"Native UI\",\"url\":\"https://github.com/o/r/pull/42\"}}","created_at":"2026-09-12T12:00:00Z"},
         {"seq":2,"category":"event","level":"error","type":"sync_failed","payload":"{\"message\":\"gh could not reach GitHub, and this line goes on for long enough that it has to wrap onto another line of the page\"}","created_at":"2026-09-12T12:01:00Z"}]
        """#.utf8))
    }
    func clear(category: String) async throws {}
}

@MainActor struct PagesFixture {
    let app = pagesApp(), worktrees = WorktreeManagerFixture(), remote = FakeRemote(), runtime = SettingsRuntimeFixture()
    let settings: SettingsWindowController
    let model: SettingsViewModel
    var window: NSWindow { settings.window! }

    init() {
        model = NativeSettingsFeatureFactory(desktop: ProjectPageActions(), copy: { _ in }).settings()
        worktrees.worktrees = [ExistingWorktree(path: "/w/app-1/feat", branch: "feat", projectID: "p", project: "App"),
                               ExistingWorktree(path: "/w/app-1/another-longer-branch", branch: "another-longer-branch", projectID: "p", project: "App"),
                               ExistingWorktree(path: "/w/gone-2/fix", branch: "", projectID: nil)]
        worktrees.sizes = ["/w/app-1/feat": 2_000_000, "/w/gone-2/fix": 500_000]
        model.connect(PageSettings()); model.clis.connect(CLIFixture()); model.diagnostics.connect(PageDiagnostics())
        model.resources.connect(PageResources()); model.worktrees.connect(worktrees); model.remote.connect(remote)
        model.claudeChat.connect(PageSettings()); model.codexChat.connect(PageSettings())
        remote.set(peers: [RemotePeer(id: "m", name: "Mac mini", addresses: [], reach: .online)])
        remote.set(invitations: [], clients: [RemoteClient(id: "c", label: "MacBook", createdAt: "2026-09-12T12:00:00Z")])
        app.shell.setGitClient("custom")
        app.coordinator.installSettings(model, shell: app.shell, runtime: runtime)
        let logs = app.coordinator.makeLogs(factory: NativeLogsFeatureFactory(), pageActions: ProjectPageActions(), copy: { _ in })
        logs.connect(PageLogs())
        settings = SettingsWindowController(model: app)
        settings.show()
        window.setFrameAutosaveName("")
        window.moveAside()
    }
    func close() { window.close() }
}

/// Every section, light and dark, as pictures to look at.
@MainActor @Test(.timeLimit(.minutes(2))) func settingsPagesDraw() async throws {
    let fixture = PagesFixture()
    defer { fixture.close() }
    fixture.window.setContentSize(NSSize(width: 820, height: 1000))
    for section in SettingsSection.allCases {
        fixture.model.section = section
        try await Task.sleep(for: .milliseconds(500))
        for (name, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            fixture.window.appearance = NSAppearance(named: look)
            try await Task.sleep(for: .milliseconds(150))
            fixture.window.picture("settings-\(section)-\(name)")
        }
        // The rest of a long page.
        guard let scroll = fixture.window.contentView?.longestScroll, let page = scroll.documentView, page.frame.height > scroll.contentView.bounds.height else { continue }
        for part in 1...2 {
            let room = scroll.contentView.bounds.height - 60, end = page.frame.height - scroll.contentView.bounds.height
            scroll.contentView.scroll(to: NSPoint(x: 0, y: min(CGFloat(part) * room, end)))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(200))
            fixture.window.picture("settings-\(section)-part\(part + 1)")
        }
    }
    // What only comes up when it is asked for.
    fixture.window.appearance = NSAppearance(named: .aqua)
    fixture.model.section = .remote
    await fixture.model.remote.openPairing()
    try await settle { fixture.window.contentView?.first(PressButton.self) { $0.title == String(localized: "Pair…") } != nil }
    fixture.window.contentView?.first(PressButton.self) { $0.title == String(localized: "Pair…") }?.performClick(nil)
    try await Task.sleep(for: .milliseconds(300))
    fixture.window.picture("settings-remote-pairing")
    fixture.model.section = .worktrees
    fixture.model.draft.worktreeLocation = .custom
    try await Task.sleep(for: .milliseconds(300))
    fixture.window.picture("settings-worktrees-custom")
    fixture.model.section = .activity
    try await settle { fixture.app.coordinator.logsCoordinator?.model.canRequestClear == true }
    fixture.app.coordinator.logsCoordinator?.model.requestClear()
    try await settle { fixture.window.attachedSheet != nil }
    let sheet = try #require(fixture.window.attachedSheet)
    try await Task.sleep(for: .milliseconds(500))
    sheet.picture("settings-clear-logs")
    sheet.contentView?.first(PressButton.self) { $0.title == String(localized: "Cancel") }?.performClick(nil)
    try await settle { fixture.window.attachedSheet == nil }
    #expect(fixture.window.attachedSheet == nil && fixture.app.coordinator.logsCoordinator?.confirmation == nil)
}

extension NSView {
    /// The scroll view with the most in it.
    var longestScroll: NSScrollView? {
        var found: [NSScrollView] = [], left = [self]
        while let view = left.popLast() { if let scroll = view as? NSScrollView { found.append(scroll) }; left += view.subviews }
        return found.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
    }
}

@MainActor @Test(.timeLimit(.minutes(1))) func welcomeAndHelpDraw() async throws {
    let model = makeWelcomeModel()
    model.connect(CLIFixture())
    try await Task.sleep(for: .milliseconds(300))
    let welcome = WelcomeController(model: model, cancel: {})
    let window = NSWindow.aside(welcome.view, width: 620, height: 580)
    window.backgroundColor = .windowBackgroundColor
    for page in WelcomeViewModel.Page.allCases {
        for (name, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: look)
            try await Task.sleep(for: .milliseconds(300))
            window.picture("welcome-\(page)-\(name)")
        }
        model.next()
    }
    window.close()
    let guide = HelpController()
    let help = NSWindow.aside(guide.view, width: 700, height: 650)
    help.backgroundColor = .windowBackgroundColor
    try await Task.sleep(for: .milliseconds(300))
    help.picture("help-light")
    let search = try #require(guide.view.first(LineField.self))
    search.typed("no article has these words")
    try await Task.sleep(for: .milliseconds(200))
    help.picture("help-none")
    #expect(guide.view.first(PaneNote.self)?.isHidden == false)
    search.typed("worktree")
    #expect(guide.view.first(PaneNote.self)?.isHidden == true)
    help.close()
}

/// Only the shown section's page is there: each goes as another is chosen, and the window's with it. Where the window was stays.
@MainActor @Test(.timeLimit(.minutes(1))) func settingsPagesAreLetGo() async throws {
    let fixture = PagesFixture()
    defer { fixture.close() }
    final class Gone { weak var page: NSView? }
    var pages: [(SettingsSection, Gone)] = []
    for section in SettingsSection.allCases {
        fixture.model.section = section
        try await settle { fixture.window.title == section.title }
        #expect(fixture.window.title == section.title)
        let page = Gone()
        autoreleasepool { page.page = section == .activity ? fixture.window.contentView?.first(NSTableView.self) { $0.accessibilityIdentifier() != "settings-sidebar" } : fixture.window.contentView?.first(GroupedForm.self) }
        #expect(page.page != nil, "\(section)")
        pages.append((section, page))
        try await Task.sleep(for: .milliseconds(100))
    }
    fixture.model.section = .general
    for (section, page) in pages {
        try await settle { page.page == nil }
        #expect(page.page == nil, "\(section) is kept")
    }
    let frame = NSRect(x: fixture.window.frame.minX + 40, y: fixture.window.frame.minY - 30, width: 900, height: 700)
    fixture.window.setFrameAutosaveName("CascadeSettingsTest")
    fixture.window.setFrame(frame, display: true)
    fixture.window.saveFrame(usingName: "CascadeSettingsTest")
    let place = fixture.window.frame
    fixture.window.layoutIfNeeded()
    #expect(fixture.window.frame == place, "its content asks for no other size")
    NSWindow.removeFrame(usingName: "CascadeSettingsTest")
}

/// The window comes back at the size it was left, whatever its content would ask for.
@MainActor @Test func theSettingsWindowComesBackWhereItWas() async throws {
    let kept = UserDefaults.standard.string(forKey: "NSWindow Frame CascadeSettings")
    defer { UserDefaults.standard.set(kept, forKey: "NSWindow Frame CascadeSettings") }
    let fixture = PagesFixture()
    fixture.window.setFrameAutosaveName("CascadeSettings")
    fixture.window.setFrame(NSRect(x: fixture.window.frame.minX, y: fixture.window.frame.minY, width: 930, height: 660), display: true)
    let left = fixture.window.frame
    fixture.settings.window?.saveFrame(usingName: "CascadeSettings")
    fixture.close()
    try await settle { fixture.settings.window == nil }
    fixture.settings.show()
    defer { fixture.close() }
    try await Task.sleep(for: .milliseconds(200))
    #expect(fixture.window.frame.size == left.size)
}

/// What a page's controls are turned to is the model's, and a model's change is theirs.
@MainActor @Test(.timeLimit(.minutes(1))) func settingsControlsWorkTheirModels() async throws {
    let fixture = PagesFixture()
    defer { fixture.close() }
    func find<Found: NSView>(_ type: Found.Type, _ identifier: String) -> Found? {
        fixture.window.contentView?.first(type) { $0.accessibilityIdentifier() == identifier }
    }
    fixture.model.section = .worktrees
    try await settle { fixture.model.loaded && find(SwitchButton.self, "settings-worktree-fetch")?.isEnabled == true }
    let fetch = try #require(find(SwitchButton.self, "settings-worktree-fetch"))
    let save = try #require(fixture.window.contentView?.button("settings-save"))
    #expect(!save.isEnabled)
    fetch.performClick(nil)
    #expect(fixture.model.draft.worktreeFetch)
    try await settle { save.isEnabled }
    #expect(save.isEnabled)
    fixture.window.contentView?.button("settings-revert")?.performClick(nil)
    try await settle { !fetch.isOn }
    #expect(!fetch.isOn && !fixture.model.draft.worktreeFetch)

    // A field keeps the keyboard and what is typed while the page follows the model.
    fixture.model.section = .clis
    try await settle { find(LineField.self, "settings-poll-interval")?.text == "60" }
    let poll = try #require(find(LineField.self, "settings-poll-interval"))
    fixture.window.makeFirstResponder(poll)
    let editor = try #require(poll.currentEditor() as? NSTextView)
    editor.insertText("5", replacementRange: NSRange(location: 0, length: 2))
    #expect(fixture.model.draft.pollInterval == "5")
    try await Task.sleep(for: .milliseconds(100))
    #expect(poll.currentEditor() === editor)
    #expect(fixture.model.draft.validationError != nil && poll.text == "5")

    // Pairing by address opens a line to type in, and typing leaves it there.
    fixture.model.section = .remote
    try await settle { fixture.window.contentView?.first(PressButton.self) { $0.title == String(localized: "Pair…") } != nil }
    try #require(fixture.window.contentView?.first(PressButton.self) { $0.title == String(localized: "Pair…") }).performClick(nil)
    try await settle { find(LineField.self, "settings-remote-code-entry") != nil }
    let code = try #require(find(LineField.self, "settings-remote-code-entry"))
    code.text = "123456"
    code.typed("123456")
    try await Task.sleep(for: .milliseconds(100))
    #expect(code.window != nil && code.text == "123456")
}

@MainActor private func press(_ code: UInt16, _ character: String, _ flags: NSEvent.ModifierFlags = .command) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                     characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)!
}

/// A recording takes one combination, refuses one in use, and never outlives its window.
@MainActor @Test func aShortcutIsRecorded() throws {
    var heard: [KeyShortcut?] = [], refusals: [String?] = []
    var taken: String?
    let recorder = ShortcutRecorder(conflict: { _ in taken }, rejected: { refusals.append($0) }) { heard.append($0) }
    let window = NSWindow.aside(NSView(), width: 200, height: 60)
    window.contentView?.addSubview(recorder)
    let button = try #require(recorder.first(PressButton.self))
    button.performClick(nil)
    #expect(ShortcutRecorder.recording)
    recorder.take(press(40, "k"))
    #expect(!ShortcutRecorder.recording && heard.count == 1 && recorder.shortcut == heard[0] && recorder.shortcut != nil)

    taken = "in use"
    button.performClick(nil)
    recorder.take(press(38, "j"))
    #expect(heard.count == 1 && refusals.last == "in use" && !ShortcutRecorder.recording)
    button.performClick(nil)
    recorder.take(press(53, "\u{1b}", []))
    #expect(heard.count == 1 && !ShortcutRecorder.recording)
    button.performClick(nil)
    recorder.take(press(51, "\u{7f}", []))
    #expect(heard.count == 2 && recorder.shortcut == nil)

    button.performClick(nil)
    recorder.removeFromSuperview()
    #expect(!ShortcutRecorder.recording, "it left its window")
    window.contentView?.addSubview(recorder)
    button.performClick(nil)
    window.close()
    #expect(!ShortcutRecorder.recording, "its window closed")
}

/// The presets are changed by their rows, each row staying while its preset does.
@MainActor @Test func presetsAreEdited() throws {
    let catalog = AgentCatalog(models: [.init(id: "one", alias: "one", name: "Model One", efforts: [.init(id: "low", name: "Low"), .init(id: "high", name: "High")], defaultEffort: "high"),
                                        .init(id: "two", alias: "two", name: "Model Two", efforts: [], defaultEffort: nil)])
    var told: [AgentPreset] = []
    let editor = AgentPresetEditor(catalog: catalog, presets: [AgentPreset(id: "a", selection: AgentSelection(model: "one", effort: "low"))]) { told = $0 }
    let window = NSWindow.aside(NSView(), width: 460, height: 300)
    defer { window.close() }
    window.contentView?.addSubview(editor)
    window.layoutIfNeeded()
    #expect(editor.frame.width == 440)
    let model = try #require(editor.first(ChoiceButton<String>.self)), short = editor.fittingSize.height
    model.chosen("two")
    #expect(told.map(\.selection.model) == ["two"] && told[0].selection.effort == nil)
    #expect(editor.first(ChoiceButton<String>.self) === model)
    let add = try #require(editor.first(PressButton.self) { $0.title == String(localized: "Add Preset") })
    add.performClick(nil)
    #expect(told.map(\.selection.model) == ["two", "one"] && told[1].selection.effort == "high")
    #expect(editor.fittingSize.height > short)
    window.picture("presets")
    let remove = try #require(editor.first(GlyphButton.self))
    remove.performClick(nil)
    #expect(told.map(\.selection.model) == ["one"])
    #expect(editor.first(GlyphButton.self)?.isEnabled == false, "the last preset stays")
}
