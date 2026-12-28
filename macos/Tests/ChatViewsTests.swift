import AppKit
import Observation
import Testing
@testable import Cascade

// The chat's own views: New Task's pages, the message box, the model panel, and what is asked in the box's place.

@MainActor private final class Runtime: NewSessionCoordinating {
    let service = Service()
    func newSessionComposer(for projectID: String) -> ProjectComposerModel? {
        let model = ProjectComposerModel(project: Project(id: projectID, name: "Cascade", repo: "", color: nil, workspace: "/tmp"), agent: .claude, operations: nil)
        model.catalogSource = { _ in
            var catalog = AgentCatalog()
            catalog.models = ["Opus 5", "Sonnet 5", "Haiku 5"].map { .init(id: $0, alias: $0, name: $0, efforts: ["Low", "Medium", "High", "Max"].map { .init(id: $0, name: $0) }, defaultEffort: "High") }
            return catalog
        }
        return model
    }
    func newSessionNewProject(forChat: Bool) {}
    func newSessionChat(agent: String?) -> NewChatViewModel? { NativeChatFeatureFactory().newChat(agent: agent, service: service) }
    func newSessionChatCreated(_ shell: ChatThreadShell) {}

    final class Service: ChatServing, @unchecked Sendable {
        func rpc(_ method: String, params: JSONValue) async throws -> JSONValue {
            method == "chat.providerStatuses" ? [["provider": "claudeAgent", "available": true, "models": [["slug": "opus", "isDefault": true]]]] : .null
        }
    }
}

private extension NSView {
    func words(_ text: String) -> NSTextField? { first(NSTextField.self) { $0.stringValue == text && !$0.isHiddenOrHasHiddenAncestor } }
}
@MainActor private func popover<Content: NSView>(_ type: Content.Type) -> NSWindow? {
    NSApp.windows.first { $0.isVisible && $0.contentView?.first(type) != nil && $0.className.contains("Popover") }
}
@MainActor private func draw(_ view: NSView, _ name: String) throws {
    let drawn = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: drawn)
    try drawn.representation(using: .png, properties: [:])?.write(to: FileManager.default.temporaryDirectory.appendingPathComponent("cascade-\(name).png"))
}

@MainActor @Suite(.serialized) struct ChatViewsTests {
    @Test func newTaskShowsEachSideAndPicksWhatItStartsIn() async throws {
        let defaults = UserDefaults.standard, saved = [NewSessionViewModel.modeKey, "newSessionProject", "startAgentChoices"].map { ($0, defaults.object(forKey: $0)) }
        saved.forEach { defaults.removeObject(forKey: $0.0) }
        defer { for (key, value) in saved { defaults.set(value, forKey: key) } }
        let root = AppCoordinator(factory: NativeCreationFlowFactory(chooseFolder: { nil })), runtime = Runtime()
        let model = root.makeNewSession(factory: NativeNewSessionFeatureFactory(), runtime: runtime)
        root.navigate(to: .newSession)
        let page = NewSessionController(model), window = NSWindow.aside(page.view, width: 1000, height: 640)
        defer { window.close(); model.retire() }
        // No project yet.
        #expect(page.view.button("project-composer-create")?.isEnabled == false && page.view.button("project-composer-project") != nil)
        window.layoutIfNeeded()
        window.picture("task-none")

        model.update(projects: [Project(id: "a", name: "Cascade", repo: "", color: nil, workspace: "/tmp"), Project(id: "b", name: "Other", repo: "", color: nil, workspace: "/tmp")])
        try await settle { page.view.button("project-composer-agent") != nil && page.view.first(ComposerTextView.self) != nil }
        let field = try #require(page.view.first(ComposerTextView.self))
        try await settle { window.firstResponder === field }
        #expect(window.firstResponder === field, "the field has the keyboard")
        field.insertText("Fix the build", replacementRange: field.selectedRange())
        #expect(model.composer?.text == "Fix the build")
        try await Task.sleep(for: .milliseconds(400))
        let sheet = try #require(page.view.first(ComposerSheet.self))
        #expect(abs(sheet.frame.width - 810) < 1, "\(sheet.frame)")
        window.picture("task")

        // The project chip opens the projects, and a pick closes them.
        page.view.button("project-composer-project")?.performClick(nil)
        try await settle { popover(ProjectPicker.self) != nil }
        let picker = try #require(popover(ProjectPicker.self)?.contentView?.first(ProjectPicker.self))
        #expect(picker.frame.width == 300 && picker.button("project-composer-new-project") != nil)
        try draw(picker, "projects")
        let other = try #require(picker.first(PickRow.self) { $0.accessibilityLabel() == "Other" || $0.cell?.accessibilityLabel() == "Other" })
        other.performClick(nil)
        try await settle { model.project?.id == "b" && popover(ProjectPicker.self) == nil }
        #expect(model.project?.id == "b" && popover(ProjectPicker.self) == nil)

        // The agent's panel, over its button.
        try await settle { page.view.button("project-composer-title-project")?.title == "Other" }
        page.view.button("project-composer-agent")?.performClick(nil)
        func panel() -> AgentModelPanel? { NSApp.windows.lazy.filter(\.isVisible).compactMap { $0.contentView?.first(AgentModelPanel.self) }.first }
        try await settle { panel()?.button("agent-model-row") != nil }
        let shown = try #require(panel())
        #expect(shown.frame.width == 300 && shown.words("Opus 5") != nil)
        try await Task.sleep(for: .milliseconds(300))
        shown.window?.picture("models")
        let sonnet = try #require(shown.first(NSButton.self) { $0.accessibilityIdentifier() == "agent-model-row" && $0.accessibilityLabel() == "Sonnet 5" })
        sonnet.performClick(nil)
        #expect(model.composer?.model?.name == "Sonnet 5")
        // It stays for the effort.
        try await settle { shown.first(NSView.self) { $0.accessibilityRole() == .slider && !$0.isHiddenOrHasHiddenAncestor } != nil }
        let slider = try #require(shown.first(NSView.self) { $0.accessibilityRole() == .slider && !$0.isHiddenOrHasHiddenAncestor })
        #expect(slider.accessibilityPerformIncrement() && model.composer?.effort == "Max", "\(model.composer?.effort ?? "none")")
        try await Task.sleep(for: .milliseconds(400))
        shown.window?.picture("models-effort")
        page.view.button("project-composer-agent")?.performClick(nil)
        try await settle { panel() == nil }

        // The Chat side has the same switch, slid over.
        let slot = try #require(page.view.first(PillBar.self))
        page.view.button("new-task-mode-chat")?.performClick(nil)
        try await settle { page.view.button("new-task-chat-create") != nil && page.view.button("new-task-chat-agent") != nil }
        #expect(page.view.first(PillBar.self) === slot && model.mode == .chat && page.view.button("project-composer-create") == nil)
        try await Task.sleep(for: .milliseconds(600))
        window.picture("task-chat")
    }

    @Test func aPromptIsAnsweredWhereTheBoxStands() async throws {
        for dark in [false, true] {
            let asks = Asks()
            asks.permission = AgentPermissionPrompt(id: "a", details: .init(tool: "Bash", detail: "npm test -- --watch=false", reason: "Run the tests", prompt: .approval))
            let approval = AgentPromptPanel(try #require(asks.permission), session: asks), window = show(approval, dark: dark)
            defer { window.close() }
            #expect(approval.button("agent-prompt-allow") != nil && approval.frame.height < 200)
            try await Task.sleep(for: .milliseconds(200))
            window.picture("approval-\(dark ? "dark" : "light")")
            approval.button("agent-prompt-allow")?.performClick(nil)
            try await settle { asks.decided == ["accept"] }
            #expect(asks.decided == ["accept"])
        }

        let asks = Asks()
        let two = AgentPrompt(kind: "question", choices: [], questions: [
            .init(id: "q1", header: "Database", question: "Which one?", options: [.init(label: "SQLite", description: "A file"), .init(label: "Postgres", description: "A server")], multiSelect: false),
            .init(id: "q2", header: "", question: "Which tests?", options: [.init(label: "Unit", description: ""), .init(label: "UI", description: "")], multiSelect: true)])
        let asked = AgentPermissionPrompt(id: "c", details: .init(tool: "AskUserQuestion", detail: "", reason: "", prompt: two))
        let panel = AgentPromptPanel(asked, session: asks), window = show(panel, dark: false)
        defer { window.close() }
        func option(_ label: String) -> NSButton? { panel.first(NSButton.self) { ($0.accessibilityLabel() ?? "").hasPrefix(label) || ($0.cell?.accessibilityLabel() ?? "").hasPrefix(label) } }
        #expect(panel.button("agent-prompt-send")?.isEnabled == false)
        option("Postgres")?.performClick(nil)
        try await settle { panel.button("agent-prompt-send")?.isEnabled == true }
        window.picture("question")
        panel.button("agent-prompt-send")?.performClick(nil)
        try await settle { panel.words("Which tests?") != nil }
        option("Unit")?.performClick(nil)
        let own = try #require(panel.first(PlainTextBox.self))
        own.view.insertText("and lint", replacementRange: NSRange(location: 0, length: 0))
        try await settle { panel.button("agent-prompt-send")?.isEnabled == true }
        panel.button("agent-prompt-send")?.performClick(nil)
        try await settle { !asks.answered.isEmpty }
        #expect(asks.answered == [["q1": ["Postgres"], "q2": ["Unit", "and lint"]]])
    }

    @Test func aListIsWorkedWithTheKeysAndTheMouse() async throws {
        final class Screen { var rows = ["  Select a base branch", "  Current branch: work", "", "  Type to search branches", "", "› main", "  feature/a", "  work", "", "  enter select · esc back"]; var keys: [String] = [] }
        let screen = Screen()
        let menus = AgentMenuModel(read: CodexMenu.read, rows: { screen.rows }, write: { screen.keys.append($0) })
        await menus.look()
        let panel = AgentMenuPanel(menus: menus, agentName: "Codex") {}, window = show(panel, dark: false)
        defer { window.close() }
        let search = try #require(panel.first(LineField.self))
        try await settle { search.currentEditor() != nil }
        #expect(search.currentEditor() != nil && panel.words("feature/a") != nil)
        window.picture("agent-menu")
        #expect(search.keys(#selector(NSResponder.moveDown(_:))))
        try await settle { !screen.keys.isEmpty }
        #expect(!screen.keys.isEmpty)

        screen.rows = ["  Custom review instructions", "", "› Type instructions and press Enter", "", "  enter submit · esc back"]
        try await settle { !menus.acting }
        await menus.look()
        try await settle { panel.first(PlainTextBox.self) != nil }
        let box = try #require(panel.first(PlainTextBox.self))
        try await settle { window.firstResponder === box.view }
        #expect(window.firstResponder === box.view)
        window.picture("agent-menu-text")
    }

    private func show(_ panel: BoxPanel, dark: Bool) -> NSWindow {
        let page = NSView()
        panel.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(panel)
        NSLayoutConstraint.activate([panel.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: 20), panel.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -20),
                                     panel.bottomAnchor.constraint(equalTo: page.bottomAnchor, constant: -16)])
        let window = NSWindow.aside(page, width: 760, height: 420)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.layoutIfNeeded()
        return window
    }
}

@MainActor @Observable private final class Asks: ChatAsking {
    var agentName = "Claude"
    var permission: AgentPermissionPrompt?
    var hasTerminal = true
    var error: String?
    let promptDraft = AgentPromptDraft()
    var decided: [String] = []
    var answered: [[String: [String]]] = []
    func decide(_ prompt: AgentPermissionPrompt, _ decision: String) async throws { decided.append(decision) }
    func reply(to prompt: AgentPermissionPrompt, answers: [String: [String]]) async throws { answered.append(answers) }
    func dismissError() { error = nil }
}
