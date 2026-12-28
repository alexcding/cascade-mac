import AppKit
import Testing

// The Dashboard, a project's page and Automation as they are drawn and pressed.

private struct ScreensDashboard: DashboardService, DashboardTicketService {
    func snapshot() async throws -> [DashboardProject] {
        try JSONDecoder().decode([DashboardProject].self, from: Data(#"""
        [{"id":"web","name":"Web","repo":"o/web","jiraProjectKey":"WEB","lastSynced":"2026-09-12T12:00:00Z","prs":[
          {"number":1,"title":"Fix the login","url":"https://github.com/o/web/pull/1","state":"OPEN","category":"mine","headRefName":"fix-login","jiraKeys":["WEB-1"],"ci":{"status":"completed","conclusion":"failure"}},
          {"number":2,"title":"Reviewed","url":"https://github.com/o/web/pull/2","state":"OPEN","category":"review","awaitingMyReview":true}]},
         {"id":"ops","name":"Ops","repo":"o/ops","lastSynced":"2026-09-12T12:00:00Z","prs":[]}]
        """#.utf8))
    }
    func myTickets() async throws -> [DashboardTicketRow] {
        [("WEB-1", "Login crashes on a second try", "In Progress", "indeterminate", "Highest"), ("WEB-2", "Sidebar forgets its width", "To Do", "new", "Medium"),
         ("WEB-3", "A long summary that runs past the end of its column so that it has to be cut somewhere before the status", "Done", "done", "Low")].map {
            DashboardTicketRow(ticket: Ticket(key: $0.0, summary: $0.1, status: $0.2, type: "Bug", priority: $0.4, assignee: "Alex", statusCategory: $0.3),
                               url: URL(string: "https://jira.example.test/browse/\($0.0)")!)
        }
    }
}

private actor ScreensBoard: BoardService {
    var moved: [String] = []
    func snapshot(projectID: String, force: Bool) async throws -> BoardSnapshot {
        func ticket(_ key: String, _ words: String, _ status: String, _ id: String) -> Ticket {
            Ticket(key: key, summary: words, status: status, type: "Bug", priority: "High", assignee: "Alex Chen", assigneeId: "a", statusId: id)
        }
        return BoardSnapshot(items: [ticket("WEB-1", "Login crashes on a second try, but only after the first has timed out", "Ready", "1"), ticket("WEB-2", "Sidebar width", "Doing", "3"),
                                     ticket("WEB-3", "Tray", "Doing", "3")],
                             sprint: BoardSprint(name: "Sprint 4"), query: "",
                             columns: [BoardColumn(name: "To Do", statusIds: ["1", "2"], statuses: [.init(id: "1", name: "Ready"), .init(id: "2", name: "Spec")]),
                                       BoardColumn(name: "In Progress", statusIds: ["3"], statuses: [.init(id: "3", name: "Doing")])])
    }
    func site() async throws -> JiraSite { JiraSite(baseUrl: "https://jira.example.test") }
    func saveQuery(_ value: String, projectID: String) async throws {}
    func transition(key: String, status: String) async throws { moved.append("\(key)→\(status)") }
    func assign(key: String, assignee: String) async throws {}
}

private actor ScreensAutomation: AutomationService {
    var automations: [Automation]
    private(set) var saved: [Automation] = []
    init(_ automations: [Automation]) { self.automations = automations }
    func list() async throws -> [Automation] { automations }
    func catalog() async throws -> AutomationCatalog {
        typealias Param = AutomationCatalog.Param
        func node(_ kind: String, _ type: String, _ group: String, _ label: String, _ params: [Param] = []) -> AutomationCatalog.Node {
            .init(kind: kind, type: type, group: group, label: label, summary: "What \(label) does", subject: "pr", params: params)
        }
        return AutomationCatalog(
            triggers: [node("trigger", "pr.opened", "Pull requests", "PR opened"), node("trigger", "pr.merged", "Pull requests", "PR merged"),
                       node("trigger", "jira.moved", "Jira", "Ticket moved", [Param(key: "jql", label: "JQL", kind: "jql", placeholder: "project = WEB")])],
            filters: [node("filter", "pr.author", "Pull requests", "Author is", [Param(key: "users", label: "Authors", kind: "list", help: "Separated by commas")])],
            actions: [node("action", "github.comment", "GitHub", "Comment", [Param(key: "body", label: "Comment", kind: "template", placeholder: "Thanks"),
                                                                            Param(key: "times", label: "Times", kind: "number"), Param(key: "quiet", label: "Quietly", kind: "bool"),
                                                                            Param(key: "how", label: "How", kind: "enum", options: [.init(value: "a", label: "As a review"), .init(value: "b", label: "As a comment")])])],
            templates: ["Auto approve", "Tell the team", "Move the ticket"].enumerated().map {
                .init(id: "tpl-\($0.offset)", name: $0.element, summary: "Approves the pull requests of the people you trust once their checks have passed and nobody objected.",
                      automation: Automation(name: $0.element, trigger: .init(types: ["pr.opened"])))
            }, variables: ["title", "url"])
    }
    func save(_ automation: Automation) async throws -> Automation {
        var stored = automation
        if stored.id.isEmpty { stored.id = "new" }
        saved.append(stored)
        automations.removeAll { $0.id == stored.id }
        automations.append(stored)
        return stored
    }
    func delete(id: String) async throws { automations.removeAll { $0.id == id } }
    func samples(kind: String, projects: [String], jql: String) async throws -> [AutomationSample] { [] }
    func dryRun(_ automation: Automation, sample: AutomationSample, event: String?) async throws -> AutomationTrace { trace("dry", "completed") }
    func runScheduled(id: String, timeout: TimeInterval) async throws -> AutomationTrace { trace("run", "completed") }
    func stopRun(id: String, key: String) async throws {}
    func run(id: String, sample: AutomationSample, event: String?) async throws -> AutomationTrace { trace("run", "completed") }
    func runs(id: String?) async throws -> [AutomationTrace] { [trace("1", "completed"), trace("2", "error")] }
    func settings() async throws -> AutomationSettings { AutomationSettings(paused: true, forwardWebhooks: false, forwarding: [], forwardable: []) }
    func fixForwarder(repo: String) async throws {}
    func updateSettings(paused: Bool?, forwardWebhooks: Bool?) async throws -> AutomationSettings { try await settings() }
    private nonisolated func trace(_ key: String, _ status: String) -> AutomationTrace {
        AutomationTrace(automationId: "event", automationName: "", eventKind: "pr", eventKey: key, subject: "#\(key) Fix the login", mode: "live", triggerMatched: true,
                        triggerDetail: "PR opened", status: status, steps: [], startedAt: key, finishedAt: "2026-09-12T12:00:00Z")
    }
}

private func screensProject(_ id: String) -> Project { Project(id: id, name: id.capitalized, repo: "o/\(id)", color: nil, workspace: "/tmp/\(id)", jiraProjectKey: id.uppercased()) }

private struct ScreensUsage: ShellDataServing {
    func reviews() async throws -> [TrayPR] { [] }
    func usage() async throws -> UsageSnapshot {
        let limits = UsageSnapshot.Limits(session: .init(usedPct: 32, resetsAt: nil, label: nil), weekly: .init(usedPct: 93, resetsAt: nil, label: nil), scoped: nil)
        return UsageSnapshot(agents: ["claude": .init(usage: .init(tokens: 1_200_000, cost: 3.25), limits: limits), "codex": .init(usage: .init(tokens: 4000, cost: 0.1), limits: limits)], asOf: "now")
    }
    func acknowledgeReview(repo: String, number: Int) async throws {}
}

private struct ScreensProjects: ProjectService {
    struct Unused: Error {}
    func load(_ id: String) async throws -> Project { throw Unused() }
    func save(_ draft: ProjectDraft, id: String?) async throws -> Project { throw Unused() }
    func delete(_ id: String) async throws {}
    func detectRepository(_ path: String) async throws -> String { "o/web" }
    func trackedFile(workspace: String, rel: String) async throws -> TrackedFile? { nil }
    func detect(_ path: String) async throws -> DetectedWorkspace { DetectedWorkspace(repo: "o/web", ide: "") }
}

@MainActor @Suite(.serialized) final class NativeScreensTests {
    /// A window holds only the view.
    private var kept: [NSViewController] = []

    /// `controller`'s view in a window of its own.
    private func window(_ controller: NSViewController, width: CGFloat = 1100, height: CGFloat = 820) -> NSWindow {
        kept.append(controller)
        let window = NSWindow.aside(controller.view, width: width, height: height)
        window.backgroundColor = .windowBackgroundColor
        return window
    }
    private func pictures(_ window: NSWindow, _ name: String) async throws {
        for (look, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            window.appearance = NSAppearance(named: appearance)
            window.contentView?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            window.picture("screens-\(name)-\(look)")
        }
    }
    private func says(_ window: NSWindow, _ text: String) -> Bool { window.contentView?.first(NSTextField.self) { $0.stringValue.contains(text) && !$0.isHiddenOrHasHiddenAncestor } != nil }

    @Test func theDashboardShowsItsTabsAndTheirContents() async throws {
        let model = ProjectsHomeViewModel(pageActions: ProjectPageActions()), shell = ShellStore(preferences: TestDefaults.store("CascadeScreens"))
        shell.connect(ScreensUsage())
        shell.refreshUsage()
        model.connect(ScreensDashboard())
        model.boardProjectIDs = ["web"]
        let board = ScreensBoard()
        model.connectBoards(board)
        try await settle { !model.prs.loading && !model.tickets.loading && !model.prs.projects.isEmpty && model.tickets.rows.count == 3 }
        model.onScreen = true
        model.sessions = [
            DashboardSession(id: "s1", projectID: "web", title: "Fix login", branch: "fix-login", ticket: "WEB-1", cli: "claude", state: .needsYou, call: .init(kind: "Bash", label: "cargo test", started: .now)),
            DashboardSession(id: "s2", projectID: "web", title: "Sidebar", branch: "sidebar", ticket: nil, cli: "codex", state: .working, call: .init(kind: "Edit", label: "Sidebar.swift", started: .now)),
            DashboardSession(id: "s3", projectID: "ops", title: "Tidy", branch: "tidy", ticket: nil, cli: "claude", state: .idle)]
        model.chats = [DashboardChat(id: "c1", projectID: "ops", title: "What is this?", cli: "codex", working: false, needsInput: false)]
        let window = self.window(ProjectsHomeController(model: model, shell: shell))
        defer { window.close(); model.retire() }
        try await settle { says(window, "Fix login") }
        #expect(says(window, "Fix login") && says(window, "Sidebar") && says(window, "Tidy") && says(window, "What is this?"))
        try await pictures(window, "overview")

        model.showTickets()
        try await settle { window.contentView?.first(NSTableView.self) != nil }
        let table = try #require(window.contentView?.first(NSTableView.self))
        #expect(table.numberOfRows == 3)
        try await pictures(window, "tickets")

        model.selectProject("web")
        model.selectTab(.board)
        try await settle { model.board?.groups.count == 2 && says(window, "In Progress") }
        #expect(says(window, "To Do") && says(window, "In Progress"))
        try await pictures(window, "board")
    }

    @Test func theAutomationTableOpensARowAndOffersTemplates() async throws {
        var event = Automation(name: "Greet", mode: .live, trigger: .init(types: ["pr.opened"])), nightly = Automation(name: "Nightly audit")
        event.id = "event"
        event.lastRun = .init(status: "error", mode: "live", finishedAt: "2026-09-12T12:00:00Z")
        nightly.id = "nightly"
        nightly.kind = .schedule
        let model = AutomationViewModel(), window = self.window(AutomationController(model: model))
        defer { window.close() }
        model.updateProjects([screensProject("web")])
        model.connect(ScreensAutomation([event, nightly]))
        try await settle { !model.loading && window.contentView?.button("automation-row-event") != nil }
        #expect(window.contentView?.button("automation-row-nightly") != nil && window.contentView?.button("automation-resume")?.isHiddenOrHasHiddenAncestor == false)
        try await pictures(window, "automation-table")
        model.query = "night"
        try await settle { window.contentView?.button("automation-row-event") == nil }
        #expect(window.contentView?.button("automation-row-nightly") != nil)
        model.query = ""
        try await settle { window.contentView?.button("automation-row-event") != nil }
        window.contentView?.button("automation-row-event")?.performClick(nil)
        try await settle { window.contentView?.button("automation-save") != nil }
        #expect(model.openKey == "event" && window.contentView?.button("automation-save")?.isEnabled == false)

        let bare = AutomationViewModel(), empty = self.window(AutomationController(model: bare))
        defer { empty.close() }
        bare.connect(ScreensAutomation([]))
        try await settle { empty.contentView?.button("automation-template-tpl-0") != nil }
        #expect(says(empty, "No automations yet"))
        try await pictures(empty, "automation-templates")
        empty.contentView?.button("automation-template-tpl-0")?.performClick(nil)
        try await settle { bare.draft != nil }
        #expect(bare.draft?.name == "Auto approve" && bare.isNew)
        await model.stop()
        await bare.stop()
    }

    @Test func aPipelineIsEditedInItsCardsAndSaved() async throws {
        var event = Automation(name: "Greet", mode: .live, trigger: .init(types: ["pr.opened"]),
                               steps: [.init(id: "f", kind: .filter, type: "pr.author", params: ["users": .text("alex")]), .init(id: "a", kind: .action, type: "github.comment")])
        event.id = "event"
        let model = AutomationViewModel(), service = ScreensAutomation([event]), window = self.window(AutomationController(model: model), height: 1300)
        defer { window.close() }
        model.updateProjects([screensProject("web"), screensProject("ops")])
        model.connect(service)
        try await settle { !model.loading }
        model.select("event")
        try await settle { says(window, "Author is") }
        let page = try #require(window.contentView)
        try await pictures(window, "automation-editor")

        let name = try #require(page.first(LineField.self) { $0.accessibilityIdentifier() == "automation-name" })
        let authors = try #require(page.first(LineField.self) { $0.text == "alex" })
        window.makeFirstResponder(authors)
        authors.currentEditor()?.insertText("alex, sam")
        #expect(model.draft?.steps.first?.params["users"] == .text("alex, sam"))
        try await settle { page.button("automation-save")?.isEnabled == true }
        #expect(page.first(LineField.self) { $0 === authors } != nil, "What is typed in stays: its card is not made again")
        name.typed("Hello")
        // Another trigger brings a row of its own.
        model.toggleTrigger("jira.moved")
        try await settle { says(window, "Ticket moved") }
        #expect(says(window, "Ticket moved"))
        model.moveStep("a", by: 1)
        page.button("automation-save")?.performClick(nil)
        try await settle { model.saved }
        #expect(await service.saved.last?.name == "Hello")
        model.panel = .runs
        try await settle { page.button("automation-run-\(model.runs.first?.id ?? "")") != nil }
        page.button("automation-run-\(model.runs.first?.id ?? "")")?.performClick(nil)
        #expect(says(window, "Trigger matches"))
        try await pictures(window, "automation-runs")
        await model.stop()
    }

    @Test func aScheduleShowsTheFieldsItsChoicesNeed() async throws {
        var nightly = Automation(name: "Nightly audit", mode: .live)
        nightly.id = "nightly"
        nightly.kind = .schedule
        nightly.schedule.project = "web"
        nightly.schedule.cli = "claude"
        nightly.schedule.prompt = "Audit the dependencies."
        let model = AutomationViewModel(), window = self.window(AutomationController(model: model))
        defer { window.close() }
        model.updateProjects([screensProject("web")])
        model.connect(ScreensAutomation([nightly]))
        try await settle { !model.loading }
        model.select("nightly")
        try await settle { window.contentView?.button("automation-repeat") != nil }
        let page = try #require(window.contentView)
        #expect(page.first(PlainTextBox.self) { $0.text == "Audit the dependencies." } != nil)
        #expect(page.button("automation-time") != nil && page.button("automation-run-now")?.isEnabled == true)
        try await pictures(window, "automation-schedule")
        model.draft?.schedule.repeat = .cron
        model.draft?.schedule.workspace = .worktree
        try await settle { page.button("automation-time") == nil }
        #expect(page.first(LineField.self) { $0.accessibilityIdentifier() == "automation-cron" } != nil)
        #expect(page.first(LineField.self) { $0.accessibilityIdentifier() == "automation-branch" } != nil)
        model.draft?.schedule.repeat = .weekly
        try await settle { page.button("automation-time") != nil }
        try await pictures(window, "automation-weekly")
        await model.stop()
    }

    @Test func theDryRunSheetIsDrawn() async throws {
        let model = AutomationViewModel()
        var event = Automation(name: "Greet", trigger: .init(types: ["pr.opened", "pr.merged"]))
        event.id = "event"
        model.setVisible(true)
        model.connect(ScreensAutomation([event]))
        try await settle { !model.loading && model.automations.count == 1 }
        model.select("event")
        let window = self.window(AutomationDryRunController(model: model) {}, width: 660, height: 580)
        defer { window.close() }
        try await settle { says(window, "Choose a sample and run.") }
        #expect(says(window, "As if"))
        #expect(window.contentView?.button("automation-dry-run-go")?.isEnabled == false)
        try await pictures(window, "automation-dry-run")
        await model.stop()
    }

    @Test func aProjectsPageAndTheNewProjectSheetAreDrawn() async throws {
        var project = Project(id: "web", name: "Web", repo: "o/web", color: nil, workspace: "/tmp/web", jiraProjectKey: "WEB")
        project.icon = "globe"
        let editor = ProjectEditorViewModel(project: project, service: ScreensProjects(), chooseFolder: { nil })
        let page = ProjectPageViewModel(project: project, editor: editor, composer: ProjectComposerModel(project: project, agent: .claude, operations: nil))
        let window = self.window(ProjectController(coordinator: ProjectCoordinator(model: page)))
        defer { window.close() }
        try await settle { window.contentView?.first(LineField.self) { $0.text == "o/web" } != nil }
        #expect(window.contentView?.first(LineField.self) { $0.text == "o/web" } != nil)
        try await pictures(window, "project")

        let new = ProjectEditorViewModel(project: nil, service: ScreensProjects(), chooseFolder: { nil }), controller = NewProjectController(model: new, cancel: {})
        controller.view.layoutSubtreeIfNeeded()
        let size = controller.view.fittingSize, sheet = self.window(controller, width: size.width, height: size.height)
        defer { sheet.close() }
        try await pictures(sheet, "new-project")
        #expect(size.width > 300 && size.height > 200)

        let picker = ProjectIconPicker(selection: "globe"), icons = self.window(picker, width: 760, height: 460)
        defer { icons.close() }
        try await settle { !picker.symbols.isEmpty }
        #expect(picker.symbols.contains("globe"))
        try await pictures(icons, "project-icons")

        let line = self.window(MessageController("Project is not available."), width: 500, height: 200)
        defer { line.close() }
        #expect(says(line, "Project is not available."))
    }
}
